# quant-kb — P1 investment research knowledge base stack (WSL only)

Standalone WeKnora v0.9.1 document engine for the P1 investment research KB.
This stack is **WSL-only** (GPU host for embedding / OCR / rerank), bound to
loopback, and intentionally **not** part of the 115/main `deploy.sh` profiles.
The `ui` service at `127.0.0.1:${WEKNORA_UI_PORT:-18083}` is an admin-only
native WeKnora reference UI; normal users use the dashboard KB tab.

## Services

| Service | Image (pinned in `docker-compose.yml` + `versions.env`) | Exposure |
|---|---|---|
| `app` | `wechatopenai/weknora-app@sha256:09e370…` | `127.0.0.1:18081` only |
| `ui` | `wechatopenai/weknora-ui@sha256:f8da2f…` | `127.0.0.1:18083` only (admin-only native UI) |
| `docreader` | `wechatopenai/weknora-docreader@sha256:809d02…` | private network, gRPC 50051 |
| `postgres` | `paradedb/paradedb@sha256:78d657…` | private network |
| `redis` | `redis@sha256:c9d92d…` | private network |

Embedding (`bge-large-zh-v1.5`, 1024d) is served by the local GPU embedding
service on the WSL host at `host.docker.internal:18765/v1`; the stack reaches
it through `extra_hosts: host.docker.internal:host-gateway`.

## Bring-up

```bash
cd apps/kb
cp ../env/weknora.env.example ../env/weknora.env   # fill secrets, chmod 600
./test_kb_stack.sh
docker compose --env-file ../env/weknora.env up -d
curl -fsS http://127.0.0.1:18081/health
```

After first start, create the admin user / public knowledge base in WeKnora,
then put `WEKNORA_KB_ID_PUBLIC`, `WEKNORA_ADMIN_EMAIL`,
`WEKNORA_ADMIN_PASSWORD` into `apps/env/quant-api.env` (never commit).

## Constraints

- 8 GB VRAM (RTX A4000 Laptop): embedding ~1.3 GB resident. Run OCR (MinerU)
  and reranker jobs serially via `quant-kb-ingest` (`KB_GPU_MAX_CONCURRENT=1`).
- Only low-level `POST /knowledge-bases/{id}/hybrid-search` is used by the
  quant-api adapter; `/knowledge-search` and `/knowledge-chat` are forbidden.
- No public ports, no 115 deployment; images pinned by digest (no `:latest`).

## Backup / restore

```bash
./scripts/backup_weknora.sh [OUTPUT_DIR]
```

Writes `weknora.dump` (pg_dump custom format) + `data-files.tar.gz` +
`redis.tar.gz`. Restore sketch is in the script header; review before running.
