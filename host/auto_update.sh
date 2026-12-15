#!/bin/bash
# Auto-deploy for quant-infrastructure (cron every 5 min).
# infra/ 与 apps/ 独立容错：一方 pull 卡住/失败不影响另一方部署。
#
# 2026-11-20: only the subtree that changed is deployed.  Before this, every
# app bump ran `docker compose pull` over the whole infra stack too, so a
# republished `mongo:7.0` tag recreated the database during an unrelated app
# release (11 times since 2026-08-21).  See
# llm-wiki projects/trading/ops/mongo-floating-tag-recreate-20261120.md.
#
# 2026-12-15: what decides an app roll is no longer "did versions.env change
# since the last run" but "is the running container still carrying the image
# the tag points at".  The diff-based question missed the case that matters:
# the image was pulled but the deploy failed, so the service kept running the
# old tag while versions.env already had the new one -- every later run saw no
# diff and nothing ever rolled it again (2026-12-15: quant-scorer sat on the
# old image for 10 hours, and the drift was invisible in the log).
#
# The drift check is also what makes it safe to stop exiting early when git
# has nothing new: "no git change" no longer means "nothing to do".
REPO=/home/shuyolin/trading/quant-infrastructure
LOG=$REPO/auto_update.log
LOCK=/tmp/auto_update.lock
PULL_TIMEOUT=300   # 单个 compose pull 的最长等待秒数

log() { echo "[$(date)] $*" >> "$LOG"; }

if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOCK"
  if ! flock -n 9; then
    log "Another auto_update run is active; skipping."
    exit 0
  fi
fi

cd "$REPO" || { log "ERROR: repo $REPO missing"; exit 1; }
git fetch origin 2>>"$LOG"
LOCAL=$(git rev-parse HEAD 2>/dev/null)
REMOTE=$(git rev-parse "origin/$(git branch --show-current)" 2>/dev/null)

CHANGED=""
RUN_INFRA=0
RUN_APPS=0
if [ -n "$REMOTE" ] && [ "$LOCAL" != "$REMOTE" ]; then
  BEFORE=$(git rev-parse HEAD 2>/dev/null)
  log "New commit, pulling..."
  # Redirect order matters: `>> "$LOG" 2>&1` sends BOTH streams to the log.
  # Written the other way round (`2>&1 >> "$LOG"`), stderr binds to the original
  # stdout first and the real git error never reaches the log -- cron has no
  # redirection either, so a failed pull left no trace of why (2026-10-07).
  #
  # A failed pull does not stop the run: the drift check below still runs, and
  # it is the only thing that can unstick a service whose deploy failed.
  if ! git pull >>"$LOG" 2>&1; then
    log "ERROR: git pull failed — continuing with the local versions.env"
  else
    AFTER=$(git rev-parse HEAD 2>/dev/null)
    CHANGED=$(git diff --name-only "$BEFORE" "$AFTER" 2>/dev/null || true)
    log "Changed paths: $(printf '%s\n' "$CHANGED" | sed '/^$/d' | tr '\n' ' ')"
    if printf '%s\n' "$CHANGED" | grep -q '^infra/'; then RUN_INFRA=1; fi
    if printf '%s\n' "$CHANGED" | grep -q '^apps/'; then RUN_APPS=1; fi
  fi
fi

# Services whose running container does not carry the image its tag points at.
#
# This asks about the actual state instead of the git history.  A service that
# was pulled but not rolled -- a failed deploy, an interrupted pull, a killed
# container -- shows up here even though versions.env has not changed since
# the last run, which is exactly the case the diff-based check could never see
# (2026-12-15: quant-scorer sat on the old image for 10 hours).
#
# Only services that are running are considered: a service that is down is not
# this cron's business (a crash is compose's restart policy's job).  A service
# with several containers -- quant-api has four replicas -- drifts if any one
# of them is off the target tag.
drifted_services() {
  local svc key want running got
  [ -d "$REPO/apps" ] || return 0
  cd "$REPO/apps" || return 0
  running=$(docker compose --env-file versions.env -f docker-compose.yml ps \
    --format '{{.Service}}|{{.Image}}' 2>/dev/null)
  [ -z "$running" ] && return 0
  while read -r svc key; do
    [ -z "$svc" ] && continue
    want=$(grep -E "^${key}=" versions.env 2>/dev/null | head -1 | cut -d= -f2)
    [ -z "$want" ] && continue
    got=$(printf '%s\n' "$running" \
      | awk -F'|' -v s="$svc" '$1==s {print $2}' \
      | sed 's/.*://' | sort -u | tr '\n' ' ' | sed 's/[[:space:]]*$//')
    [ -z "$got" ] && continue
    if [ "$got" != "$want" ]; then
      printf '%s\n' "$svc"
    fi
  done < <(awk '
    /^  [a-z0-9-]+:[[:space:]]*$/ { svc=$1; sub(":", "", svc); next }
    /^    image:.*\$\{[A-Z0-9_]+_IMAGE_TAG/ {
      match($0, /\$\{[A-Z0-9_]+_IMAGE_TAG/)
      print svc, substr($0, RSTART+2, RLENGTH-2)
    }
  ' docker-compose.yml)
}

APP_SERVICES=$(drifted_services)
if [ -n "$APP_SERVICES" ]; then
  RUN_APPS=1
  log "Image drift: running container != tag for: $APP_SERVICES"
fi

# ---- infra（hermes/mongo 等；Docker Hub 镜像可能卡住）----
if [ "$RUN_INFRA" -eq 1 ]; then
  if [ -d "$REPO/infra" ]; then
    cd "$REPO/infra" || exit 1
    log "Updating infra..."
    # NOTE: 不给 infra compose 传 --env-file：infra/.env 提供
    # HERMES_API_SERVER_KEY，传入 versions.env 会覆盖它导致 hermes 401。
    # pull 失败不阻断 up：本地已有镜像（如 hermes digest）时 up 无需联网。
    timeout "$PULL_TIMEOUT" docker compose pull >>"$LOG" 2>&1 \
      || log "WARN: infra compose pull timed out/failed — falling back to local images"
    if docker compose up -d --remove-orphans >>"$LOG" 2>&1; then
      log "infra deployed"
    else
      log "ERROR: infra compose up failed"
    fi
  else
    log "ERROR: infra dir missing — infra skipped"
  fi
else
  log "infra unchanged — skipped"
fi

# ---- apps（ACR 镜像；走 deploy.sh 与火山云 CD 一致：带 pre/post hooks、
#      profiles 过滤、--wait 健康检查；不因 infra 失败受影响）----
if [ "$RUN_APPS" -eq 1 ]; then
  if [ -d "$REPO/apps" ]; then
    cd "$REPO/apps" || exit 1
    if [ -n "$APP_SERVICES" ]; then
      log "Updating apps (targeted: $APP_SERVICES)..."
      # deploy.sh 内部已含 pull（含超时控制的 hook 内 pull），这里只做整体兜底超时。
      if timeout 900 ./deploy.sh $APP_SERVICES >>"$LOG" 2>&1; then
        log "apps deployed"
      else
        log "WARN: targeted apps deploy failed — retrying full apps deploy"
        if timeout 900 ./deploy.sh >>"$LOG" 2>&1; then
          log "apps deployed (full fallback)"
        else
          log "ERROR: apps deploy failed (deploy.sh exit != 0)"
        fi
      fi
    else
      log "Updating apps (full: no image-tag change detected)..."
      if timeout 900 ./deploy.sh >>"$LOG" 2>&1; then
        log "apps deployed"
      else
        log "ERROR: apps deploy failed (deploy.sh exit != 0)"
      fi
    fi
    # 部署完再比一次：漂移还在 = 这次没滚成功。这行以前不存在，于是"拉到了但
    # 部署失败"整个过程在日志里是安静的（2026-12-15: quant-scorer 卡了 10 小时，
    # 日志里只有一行 No changes）。现在它会留痕，下一轮 cron 会自动重试。
    REMAIN=$(drifted_services)
    if [ -n "$REMAIN" ]; then
      log "ERROR: image drift persists after deploy: $REMAIN"
    else
      log "apps deployed (no drift left)"
    fi
  else
    log "ERROR: apps dir missing — apps skipped"
  fi
else
  log "apps unchanged — skipped"
fi

log "Done"
