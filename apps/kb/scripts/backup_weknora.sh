#!/usr/bin/env bash
# ============================================================================
# backup_weknora.sh — back up the P1 KB WeKnora stack (WSL host).
#
# Produces a timestamped directory containing:
#   - weknora.dump      pg_dump custom-format dump (all KB metadata/chunks)
#   - data-files.tar.gz named volume kb-data-files (uploaded originals)
#   - redis.tar.gz      named volume kb-redis-data (queues/cache)
#
# Usage:
#   ./scripts/backup_weknora.sh [OUTPUT_DIR]
# Default OUTPUT_DIR: /home/shuyolin/trading/backups/weknora/<timestamp>
#
# Restore sketch (manual, review before running):
#   docker compose --env-file ../env/weknora.env stop app docreader
#   cat weknora.dump | docker compose exec -T postgres \
#     pg_restore -U "$DB_USER" -d "$DB_NAME" --clean --if-exists
#   docker run --rm -v quant-kb-data-files:/data -v "$PWD":/backup alpine \
#     sh -c 'cd /data && tar xzf /backup/data-files.tar.gz'
#   docker compose --env-file ../env/weknora.env up -d
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_FILE="${KB_ENV_FILE:-$KB_DIR/../env/weknora.env}"

if [ ! -f "$ENV_FILE" ]; then
  echo "missing env file: $ENV_FILE" >&2
  exit 1
fi

# Read only the values needed here; do not source the whole secret file.
_env_get() {
  local key="$1"
  grep -E "^${key}=" "$ENV_FILE" | tail -1 | cut -d= -f2- | tr -d '"' | tr -d "'" || true
}

DB_USER="$(_env_get DB_USER)"
DB_NAME="$(_env_get DB_NAME)"
if [ -z "$DB_USER" ] || [ -z "$DB_NAME" ]; then
  echo "DB_USER / DB_NAME missing in $ENV_FILE" >&2
  exit 1
fi

STAMP="$(date '+%Y%m%d-%H%M%S')"
OUT_DIR="${1:-/home/shuyolin/trading/backups/weknora/$STAMP}"
mkdir -p "$OUT_DIR"

echo "[backup] postgres -> $OUT_DIR/weknora.dump"
docker compose --env-file "$ENV_FILE" -f "$KB_DIR/docker-compose.yml" \
  exec -T postgres pg_dump -U "$DB_USER" -d "$DB_NAME" --format=custom \
  > "$OUT_DIR/weknora.dump"

echo "[backup] volume kb-data-files -> $OUT_DIR/data-files.tar.gz"
docker run --rm \
  -v quant-kb-data-files:/data:ro \
  -v "$OUT_DIR":/backup \
  alpine:3.20 tar czf /backup/data-files.tar.gz -C /data .

echo "[backup] volume kb-redis-data -> $OUT_DIR/redis.tar.gz"
docker run --rm \
  -v quant-kb-redis-data:/data:ro \
  -v "$OUT_DIR":/backup \
  alpine:3.20 tar czf /backup/redis.tar.gz -C /data .

echo "[backup] done: $OUT_DIR"
ls -lh "$OUT_DIR"
