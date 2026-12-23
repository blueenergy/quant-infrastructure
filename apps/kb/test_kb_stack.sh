#!/usr/bin/env bash
# ============================================================================
# test_kb_stack.sh — offline guards for the standalone WeKnora KB stack.
#
# Verifies:
#   - images are pinned by digest and no :latest is used;
#   - only the app API and admin-only UI have published ports, loopback only;
#   - compose config renders with the example env;
#   - the stack is not wired into 115 / the main deploy profile;
#   - backup script syntax is valid (never executed here).
# ============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FAILS=0

fail() { echo "FAIL: $*" >&2; FAILS=$((FAILS + 1)); }
pass() { echo "ok: $*"; }

COMPOSE="$ROOT/docker-compose.yml"
VERSIONS="$ROOT/versions.env"
ENV_EXAMPLE="$ROOT/../env/weknora.env.example"

echo "== digest pinning"
if grep -Eq 'image:.*:latest([[:space:]]|$)' "$COMPOSE"; then
  fail "compose uses a :latest image"
else
  pass "no :latest image in compose"
fi
if grep -Eq 'image:.*@sha256:[0-9a-f]{64}' "$COMPOSE"; then
  pass "compose images pinned by digest"
else
  fail "compose images not pinned by digest"
fi
if grep -Eq '@sha256:[0-9a-f]{64}' "$VERSIONS"; then
  pass "versions.env records image digests"
else
  fail "versions.env missing digests"
fi

echo "== network exposure"
if ! CONFIG_JSON="$(docker compose --env-file "$ENV_EXAMPLE" -f "$COMPOSE" config --format json)"; then
  fail "compose config failed"
  CONFIG_JSON="{}"
fi
if ! python3 - "$CONFIG_JSON" <<'PY'
import json, sys

cfg = json.loads(sys.argv[1])
services = cfg["services"]
fails = []
for name, svc in services.items():
    ports = svc.get("ports") or []
    expected = {"app": "18081", "ui": "18083"}
    if name in expected:
        if len(ports) != 1:
            fails.append(f"{name} should publish exactly one port, got {ports}")
        else:
            p = ports[0]
            if str(p.get("host_ip")) != "127.0.0.1":
                fails.append(f"{name} port must bind 127.0.0.1, got {p}")
            if str(p.get("published")) != expected[name]:
                fails.append(f"{name} published port expected {expected[name]}, got {p}")
    elif ports:
        fails.append(f"{name} must not publish host ports: {ports}")
if fails:
    for f in fails:
        print("FAIL: " + f, file=sys.stderr)
    sys.exit(1)
print("ok: only app (127.0.0.1:18081) and ui (127.0.0.1:18083) publish; postgres/redis/docreader are private")
PY
then
  FAILS=$((FAILS + 1))
fi

echo "== 115 isolation"
if grep -Rqs 'quant-kb\|apps/kb\|weknora' "$ROOT/../docker-compose.115.yml" 2>/dev/null; then
  fail "115 compose references the KB stack"
else
  pass "115 compose does not reference the KB stack"
fi
if grep -qs 'weknora\|quant-kb' "$ROOT/../deploy.sh"; then
  fail "main deploy.sh enables the KB stack (WSL-only, standalone)"
else
  pass "main deploy.sh does not control the KB stack"
fi

echo "== scripts"
if bash -n "$ROOT/scripts/backup_weknora.sh"; then
  pass "backup_weknora.sh syntax ok"
else
  fail "backup_weknora.sh syntax error"
fi

if [ "$FAILS" -ne 0 ]; then
  echo "$FAILS check(s) failed" >&2
  exit 1
fi
echo "all KB stack checks passed"
