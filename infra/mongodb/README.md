# MongoDB 配置：两套环境不要混用

> **注意：已迁移提示（2026-12）**：下表中「115 等灾备 Secondary」一行对应的云主机灾备部署（`mongod-replica.conf` / `docker-compose.115.yml`）**已下线、不再使用**，仅作历史参考。
> 当前拓扑：MongoDB 只运行在家庭网络 WSL 的 `quant-mongodb` 容器，仅经 tailnet 供后端访问；公网唯一入口是运行 `quant-web` 的那台机器。

仓库里 Mongo 有 **两种部署意图**，对应不同配置文件和 Compose override。

| 场景 | 机器 | 拓扑 | 配置文件 | Compose 启动 |
|------|------|------|----------|----------------|
| **WSL 主库 + Mac 灾备** | Windows WSL2 上的开发/写库机 | 复制集 `rs0`（PRIMARY + SECONDARY） | `mongod.conf` + 宿主机 `keyfile` 文件 | `docker compose up -d mongodb`（默认 `docker-compose.yml`） |
| **本机 Linux 等单机开发** | 无 Mac 复制、不做灾备同步 | **standalone**，仅 `authorization` | `mongod-standalone.conf` | `docker compose -f docker-compose.yml -f docker-compose.standalone.yml up -d mongodb` |
| **115 等灾备 Secondary**（已下线，历史） | 专用灾备机 | Secondary | `mongod-replica.conf` | `docker compose -f docker-compose.yml -f docker-compose.115.yml up -d mongodb` |

WSL + Mac 复制集操作细节见 monorepo 内 `llm-wiki/projects/devops/mongodb-replica-wsl-mac-secondary.md`。

## WSL：默认 `mongod.conf`（复制集 PRIMARY）

- `security.keyFile` + `replication.replSetName: rs0`
- 必须把 **文件**（不是目录）放到 `infra/mongodb/keyfile`，权限 `chmod 400`、`chown 999:999`（或 `docker run ... mongo:7.0 chown 999:999 /k`）
- 若挂载源不存在，Docker 可能创建 **空目录** `keyfile/`，mongod 会报 `permissions on /etc/mongodb-keyfile are too open` 并反复重启
- 业务连接：`directConnection=true`（见 wiki）

```bash
cd quant-infrastructure/infra
# 确认 keyfile 是文件且权限正确后
docker compose up -d mongodb
```

## 本机 Linux：standalone override

- **不要**挂 `keyfile`，**不要**使用带 `replication` 的 conf
- 若之前误建了目录，先删掉：`sudo rm -rf mongodb/keyfile`（仅 standalone 环境；WSL 上应是文件，勿删真 key）

```bash
cd quant-infrastructure/infra
docker compose -f docker-compose.yml -f docker-compose.standalone.yml up -d mongodb
```

验证：

```bash
mongosh "mongodb://admin:<password>@127.0.0.1:27017/?authSource=admin" --eval 'db.hello()'
# standalone 期望：isWritablePrimary: true，且无 replSetConfig（或 setName 为空）
```

`MONGO_PASSWORD` 与业务 `.env` 里 `MONGO_URI` 密码一致（如 `apps/.env` 的 `DOCKER_MONGO_URI`）。

## Web 管理（mongo-express，可选）

宿主机或防火墙封了 **27017** 时，Compass 往往连不上；可在 **跑 Mongo 的那台机** 上起 mongo-express，经 **HTTP + SSH 隧道** 浏览库（容器内走 Docker 网络连 `mongodb:27017`，不依赖对外暴露 27017）。

```bash
cd quant-infrastructure/infra
# 在 infra/.env 配置 MONGO_EXPRESS_PASSWORD（Web 登录，与 Mongo 账号无关）
# ⚠️ 与启动 mongodb 时相同的 -f；本机 standalone 务必带上 docker-compose.standalone.yml
docker compose -f docker-compose.yml -f docker-compose.standalone.yml --profile mongo-express up -d mongo-express
```

浏览器：`http://<mongo-host>:8081`（默认 `MONGO_EXPRESS_PORT=8081`），用 `MONGO_EXPRESS_USER` / `MONGO_EXPRESS_PASSWORD` 登录。未信任网络请限制防火墙来源 IP。

停止：`docker compose --profile mongo-express stop mongo-express`

## 数据卷说明

两种模式默认共用 Compose 卷 `mongodb7_data`。若某卷曾在 **rs0** 下初始化，再切 standalone 有时需单独评估（多数开发机可直接沿用；起不来再考虑备份后换卷）。**不要在生产卷上随意 `rs.initiate` / 删 keyfile 试错的混用。**

## 文件一览

| 文件 | 用途 |
|------|------|
| `mongod.conf` | WSL PRIMARY：auth + keyFile + rs0 |
| `mongod-standalone.conf` | 本机单机：仅 auth |
| `mongod-replica.conf` | 115 Secondary |
| `mongod-replica-primary.conf` | 115 扶正后 Primary |
| `keyfile` | **gitignore**；仅复制集需要 |
