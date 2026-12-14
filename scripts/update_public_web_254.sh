#!/usr/bin/env bash
# Pull-based updater for the public quant-web container on 115.190.254.11.
#
# Why this exists: the centralized deploy.yml still targets the old 115
# (172.95) compose stack, while www.wukongquant.top now points at 254.11 and
# runs quant-web as a standalone `docker run` container. This script lets the
# public host converge to the latest quantFinance-dashboard main SHA without
# inbound SSH from CI.
#
# Install on 254.11:
#   scp scripts/update_public_web_254.sh root@115.190.254.11:/root/quant-web/update-quant-web.sh
#   ssh root@115.190.254.11 'chmod +x /root/quant-web/update-quant-web.sh && /root/quant-web/update-quant-web.sh'
#   ssh root@115.190.254.11 '(crontab -l 2>/dev/null | grep -v update-quant-web.sh; \
#     echo "*/5 * * * * /root/quant-web/update-quant-web.sh >> /root/quant-web/cron.log 2>&1") | crontab -'
#
# Verify:
#   ssh root@115.190.254.11 'docker inspect quant-web --format "{{.Config.Image}} {{.State.Health.Status}}"; crontab -l | grep update-quant-web'
#
# Background: llm-wiki projects/trading/ops/quant-web-25411-prep-20261205.md
set -euo pipefail

REPO="${REPO:-blueenergy/quantFinance-dashboard}"
BRANCH="${BRANCH:-main}"
IMAGE_REPO="${IMAGE_REPO:-crpi-gv3f6mfcrw75qane.cn-hangzhou.personal.cr.aliyuncs.com/wukongquant/quant-dashboard}"
CONTAINER="${CONTAINER:-quant-web}"
LOG="${LOG:-/root/quant-web/update.log}"
LOCK="${LOCK:-/tmp/quant-web-update.lock}"
TEMPLATE="${TEMPLATE:-/root/quant-web-backup/quant-web-115-hardened.conf.template}"
CERT_DIR="${CERT_DIR:-/etc/nginx/cert}"
ACME_DIR="${ACME_DIR:-/root/quant-web/acme}"
CONTENT_DIR="${CONTENT_DIR:-/root/quant-web/content}"
LIVE_DIR="${LIVE_DIR:-$CONTENT_DIR/live}"

log() { printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG"; }

exec 9>"$LOCK"
if ! flock -n 9; then
  log "another update is running; skip"
  exit 0
fi

# Latest main SHA from the public GitHub API (no token; ~12 requests/hour).
# Write the response to a file: `grep -m1` closes the pipe early, which makes
# curl report "Failure writing output to destination" (exit 23).
api_tmp="$(mktemp)"
trap 'rm -f "$api_tmp"' EXIT
if ! curl -fsSL -m 15 -H 'Accept: application/vnd.github+json' \
  "https://api.github.com/repos/${REPO}/commits/${BRANCH}" -o "$api_tmp"; then
  log "failed to fetch ${REPO}@${BRANCH}; skip"
  exit 1
fi
sha="$(grep -m1 '"sha"' "$api_tmp" | cut -d'"' -f4 || true)"
if ! printf '%s' "$sha" | grep -Eq '^[0-9a-f]{40}$'; then
  log "failed to read latest sha from ${REPO}@${BRANCH}; skip"
  exit 1
fi

tag="sha-${sha:0:7}"
image="${IMAGE_REPO}:${tag}"
current="$(docker inspect --format '{{.Config.Image}}' "$CONTAINER" 2>/dev/null || true)"
health="$(docker inspect --format '{{.State.Health.Status}}' "$CONTAINER" 2>/dev/null || echo missing)"

if [ "$current" = "$image" ] && [ "$health" = "healthy" ]; then
  log "already on ${tag} (healthy); skip"
  exit 0
fi

# Refuse to touch a container that is not the dashboard image we expect.
if [ -n "$current" ]; then
  case "$current" in
    *"/quant-dashboard:sha-"*) ;;
    *)
      log "refusing to replace ${CONTAINER}: current image is '${current}'"
      exit 1
      ;;
  esac
fi

if [ ! -f "$TEMPLATE" ]; then
  log "refusing to deploy: missing nginx template ${TEMPLATE}"
  exit 1
fi
mkdir -p "$LIVE_DIR"
if [ ! -f "${LIVE_DIR}/index.html" ]; then
  log "warning: ${LIVE_DIR}/index.html missing; run pull-content.sh before the content lane can serve articles"
fi
if [ ! -d "$ACME_DIR" ]; then
  log "refusing to deploy: missing ACME webroot ${ACME_DIR}"
  exit 1
fi

log "current=${current} target=${tag}; pulling"
if ! docker pull "$image" >>"$LOG" 2>&1; then
  log "pull failed: ${tag}; keeping ${current}"
  exit 1
fi

old_image="$current"

run_container() {
  local img="$1"
  docker run -d --name "$CONTAINER" --restart unless-stopped --memory 128m \
    -p 80:80 -p 443:443 \
    -v "${CERT_DIR}:/etc/nginx/cert:ro" \
    -v "${ACME_DIR}:/var/www/acme:ro" \
    -v "${LIVE_DIR}:/usr/share/nginx/html/articles:ro" \
    -v "${TEMPLATE}:/etc/nginx/templates/default.conf.template:ro" \
    -v "${TEMPLATE}:/etc/nginx/templates/http.conf.template:ro" \
    -e BACKEND_URL=http://100.118.54.66:3001 \
    -e SSL_CERT=/etc/nginx/cert/wukongquant.top.pem \
    -e SSL_KEY=/etc/nginx/cert/wukongquant.top.key \
    -e MCP_URL=http://localhost:3002 -e MCP_READ_URL=http://localhost:3002 \
    -e MCP_ACTIONS_URL=http://localhost:3003 \
    -e ASSISTANT_URL=http://localhost:8002 -e WS_WORKER_HOST=127.0.0.1 \
    --health-cmd "wget -q -O - http://127.0.0.1/health >/dev/null || exit 1" \
    --health-interval 30s --health-timeout 10s --health-retries 5 --health-start-period 30s \
    "$img" >>"$LOG" 2>&1
}

wait_healthy() {
  local status
  for _ in $(seq 1 60); do
    status="$(docker inspect --format '{{.State.Health.Status}}' "$CONTAINER" 2>/dev/null || echo unknown)"
    [ "$status" = "healthy" ] && return 0
    sleep 2
  done
  return 1
}

docker rm -f "$CONTAINER" >>"$LOG" 2>&1 || true

if run_container "$image" && wait_healthy; then
  log "updated to ${tag}; healthy"
  exit 0
fi

log "new container failed or unhealthy; rolling back to ${old_image}"
docker rm -f "$CONTAINER" >>"$LOG" 2>&1 || true
if run_container "$old_image" && wait_healthy; then
  log "rolled back to ${old_image}"
else
  log "ROLLBACK FAILED; ${CONTAINER} is not healthy"
fi
exit 1
