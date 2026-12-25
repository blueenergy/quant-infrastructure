# Quant Infrastructure

完整的量化交易基础设施部署方案，包含 MongoDB、监控系统。

> **Redis 已于 2026-11-12 停用**（全仓无业务调用，长期 0 key / 0 命中），
> 默认不启动；仅在显式 `--profile redis` 时拉起。

> 本目录为基础设施栈，与 `../apps/`（业务应用栈）并列。所有 `docker compose`
> 命令均在**本目录（`infra/`）下执行**。Compose 项目名通过 `docker-compose.yml`
> 里的 `name: quant-infrastructure` 显式钉死，命名卷为 `quant-infrastructure_*`。

## 📋 组件

- **MongoDB 7.0**: 主数据库，存储历史数据、交易信号、持仓等
- **Redis 7** (已停用 2026-11-12): 原用于实时 tick 数据缓存和 Pub/Sub，现无业务调用，归于 `redis` profile（默认不启动）
- **Prometheus** (草稿，未真正启用): 监控系统，归于 `monitoring` profile
- **Grafana** (草稿，未真正启用): 可视化面板，归于 `monitoring` profile
- **Portainer** (可选): 单机 Docker 容器管理面板
- **mongo-express** (可选): MongoDB Web 管理，归于 `mongo-express` profile（默认不启动）

### Kubernetes / K3s（应用栈）

业务服务（API、Analyzer、前端等）的 Kustomize 清单见 **[../k8s/quant-finance-stack/README.md](../k8s/quant-finance-stack/README.md)**（⚠️ **草稿，尚未真正启用**）。生产目前使用本 `infra/` + `../apps/` 两套 Docker Compose；k8s 清单仅供后续迁移参考。

## 🚀 快速开始

### 0. 新服务器初始化 (首次部署)

如果是在全新服务器上部署，首先运行初始化脚本：

```bash
# 下载初始化脚本
curl -O https://raw.githubusercontent.com/.../setup-server.sh
# 或者如果已克隆仓库
cd quant-infrastructure

# 以 root 权限运行
sudo bash scripts/setup-server.sh
```

**该脚本会自动：**
- ✅ 创建 `shuyolin` 用户和组
- ✅ 配置 sudo 权限
- ✅ 创建项目目录结构 (`~/trading/...`)
- ✅ 设置文件权限
- ✅ 安装基础依赖 (Python3, Git, GCC 等)
- ✅ 配置防火墙端口 (27017, 6379, 5000, 3001, 5173)
- ✅ 安装 Docker (可选)
- ✅ 创建快速启动脚本

**运行后切换用户：**
```bash
su - shuyolin
```

### 1. 克隆仓库

```bash
cd ~/trading
git clone <repository-url> quant-infrastructure
cd quant-infrastructure
```

### 2. 配置环境变量

```bash
# 复制环境变量模板
cp .env.example .env

# 编辑并修改密码
vim .env
```

### 3. 部署服务

```bash
# 运行部署脚本
./scripts/deploy.sh

# 或者手动启动
docker compose up -d
```

**MongoDB 两种模式（不要混用）** — 详见 [`mongodb/README.md`](mongodb/README.md)：

| 环境 | 命令 |
|------|------|
| **WSL 主库 + Mac 灾备**（`rs0` + `keyfile`） | `docker compose up -d mongodb` |
| **本机 Linux 单机 standalone**（无复制集） | `docker compose -f docker-compose.yml -f docker-compose.standalone.yml up -d mongodb` |

**115 灾备 / 复制集 Secondary**（**历史，已下线（2026-12）**：云主机灾备部署已废弃，以下仅作归档参考，勿在全新开发机上使用）：

```bash
# 需先从 Primary 复制 keyfile 到 mongodb/keyfile，见 docs/MONGODB_REPLICA_SETUP.md（历史文档）
docker compose -f docker-compose.yml -f docker-compose.115.yml up -d mongodb
```

### 4. 验证部署

```bash
# 测试 MongoDB
mongosh mongodb://admin:password@localhost:27017/finance?authSource=admin

# 测试 Redis（已停用；仅启用 --profile redis 后需要）
# redis-cli -h localhost -p 6379 ping
```

## 📡 服务访问

| 服务 | 地址 | 默认端口 |
|-----|------|---------|
| MongoDB | `mongodb://localhost:27017` | 27017 |
| Redis | `redis://localhost:6379`（已停用，需 `--profile redis`） | 6379 |
| Prometheus | `http://localhost:9090` | 9090 |
| Grafana | `http://localhost:3000` | 3000 |
| Portainer | `http://localhost:9000` | 9000 |
| mongo-express | `http://<host>:8081`（Basic Auth） | 8081 |

## 🔐 默认凭据

**MongoDB**:
- 用户名: `admin` (root)
- 密码: 在 `.env` 中设置
- 连接串: `mongodb://admin:<password>@localhost:27017/?authSource=admin`

**Redis** (已停用，仅在 `--profile redis` 时适用):
- 密码: 在 `.env` 中设置

**Grafana** (可选):
- 用户名: `admin`
- 密码: 在 `.env` 中设置

**Portainer** (可选):
- 首次访问 `http://localhost:9000` 时创建管理员账号
- 使用本机 Docker socket 管理当前服务器上的容器

**mongo-express** (可选):
- Web 登录：`MONGO_EXPRESS_USER` / `MONGO_EXPRESS_PASSWORD`（`infra/.env`）
- 使用 Mongo root：`MONGO_USERNAME` / `MONGO_PASSWORD`（只读/写取决于该账号权限）
- 默认绑定 `0.0.0.0:8081`；公网或未信任网络请防火墙限制来源 IP

⚠️ **生产环境请务必设置强密码！**

## 📊 资源限制

服务器要求: **4核4GB内存**

| 服务 | 最大内存 | 预留内存 | CPU限制 |
|-----|---------|---------|--------|
| MongoDB | 1.5GB | 800MB | 2核 |
| Redis（已停用） | 512MB | 100MB | 0.5核 |
| Prometheus | 200MB | - | 0.5核 |
| Grafana | 200MB | - | 0.5核 |
| Portainer | 200MB | - | 0.5核 |

## 🛠️ 常用命令

### 启动/停止

```bash
# 启动所有服务
docker compose up -d

# 只启动数据库（不启动监控）
docker compose up -d mongodb

# 启用已停用的 Redis（显式 profile）
docker compose --profile redis up -d redis

# 启动监控（需要 --profile）
docker compose --profile monitoring up -d

# 启动 Portainer 管理面板（需要 --profile）
docker compose --profile management up -d portainer

# 启动 mongo-express（需要 MongoDB 已 healthy）
docker compose --profile mongo-express up -d mongo-express

# 停止服务
docker compose stop

# 重启服务
docker compose restart

# 停止并删除容器（保留数据）
docker compose down

# 停止并删除所有（包括数据卷）
docker compose down -v
```

### 查看日志

```bash
# 查看所有日志
docker compose logs -f

# 查看 MongoDB 日志
docker compose logs -f mongodb

# 最近 100 行
docker compose logs --tail=100 mongodb
```

### 监控

```bash
# 查看容器状态
docker compose ps

# 查看资源使用
docker stats

# 运行监控脚本
./scripts/monitor.sh

# 持续监控
watch -n 5 ./scripts/monitor.sh
```

### 数据库操作

```bash
# 进入 MongoDB
docker exec -it quant-mongodb mongosh -u admin -p password --authenticationDatabase admin

# 进入 Redis（已停用；仅启用 --profile redis 后需要）
# docker exec -it quant-redis redis-cli

# 查看 MongoDB 数据库
docker exec quant-mongodb mongosh -u admin -p password --authenticationDatabase admin --eval "show dbs"

# 查看集合
docker exec quant-mongodb mongosh finance -u admin -p password --authenticationDatabase admin --eval "show collections"

# Redis 信息（已停用；仅启用 --profile redis 后需要）
# docker exec quant-redis redis-cli INFO
```

## 📂 目录结构

```
infra/                          # 本目录（基础设施栈）
├── docker-compose.yml          # 编排文件（name: quant-infrastructure）
├── .env.example                # 环境变量模板
├── .env                        # 环境变量（需自己创建，已 gitignore）
├── mongodb/
│   ├── mongod.conf             # MongoDB 配置
│   └── mongo-init.js           # 初始化脚本
├── redis/                      # 已停用（redis profile），仅保留配置供恢复
│   └── redis.conf
├── prometheus/                 # ⚠️ 草稿，未真正启用（monitoring profile）
│   └── prometheus.yml
├── grafana/                    # ⚠️ 草稿，未真正启用（monitoring profile）
│   ├── dashboards/
│   └── datasources/
├── hermes-data/                # Hermes 运行时数据（容器创建，已 gitignore）
└── scripts/
    ├── deploy.sh               # 部署脚本
    ├── monitor.sh              # 监控脚本
    └── setup-server.sh         # 新服务器初始化脚本
```

## 🔗 业务系统集成

> ⚠️ 下列 `REDIS_*` 环境变量已无任何消费者（Redis 于 2026-11-12 停用），不要再新配。

### quantFinance (后端API)

```bash
# quantFinance/.env
MONGO_URL=mongodb://admin:password@host.docker.internal:27017/?authSource=admin
MONGO_DB=finance
REDIS_URL=redis://:password@host.docker.internal:6379
```

### quant_data_engine (数据引擎)

```bash
# quant_data_engine/.env
MONGO_URL=mongodb://admin:password@host.docker.internal:27017/?authSource=admin
MONGO_DB=finance
REDIS_HOST=host.docker.internal
REDIS_PORT=6379
REDIS_PASSWORD=password
```

### stock-execution-system (策略系统)

```bash
# stock-execution-system/.env
MONGO_URL=mongodb://admin:password@host.docker.internal:27017/?authSource=admin
MONGO_DB=finance
REDIS_URL=redis://:password@host.docker.internal:6379
```

## 🔧 故障排查

### MongoDB 无法启动

```bash
# 查看日志
docker compose logs mongodb

# 检查配置文件
cat mongodb/mongod.conf

# 检查数据卷权限
docker volume inspect quant-infrastructure_mongodb7_data
```

### Redis 无法连接（仅 `--profile redis` 启用时）

```bash
# 检查端口
docker compose ps
netstat -an | grep 6379

# 测试连接
docker exec quant-redis redis-cli ping
```

### 内存不足

```bash
# 查看内存使用
free -h
docker stats

# 调整内存限制（编辑本目录的 docker-compose.yml）
vim docker-compose.yml
docker compose up -d
```

## 📈 性能优化

### MongoDB

- WiredTiger 缓存限制到 800MB
- 启用 zstd 压缩
- 索引前缀压缩
- 90天数据自动清理

### Redis（已停用，仅作恢复参考）

- LRU 淘汰策略
- AOF 持久化（每秒同步）
- 禁用 RDB 快照
- 数据结构优化（ziplist）

## 🔒 安全建议

1. **修改默认密码**: 编辑 `.env` 文件
2. **防火墙配置**: 限制端口访问
3. **SSL/TLS**: 生产环境启用加密连接
4. **定期备份**: 使用 `./scripts/backup.sh`
5. **监控告警**: 启用 Prometheus + Grafana
6. **Portainer 访问控制**: `9000` 端口不要直接暴露公网，建议仅允许内网、VPN 或白名单 IP 访问

## 📝 维护

### 备份

```bash
# MongoDB 备份
./scripts/backup.sh

# 手动备份
docker exec quant-mongodb mongodump \
  -u admin -p password \
  --authenticationDatabase admin \
  --out /backup
```

### 恢复

```bash
# MongoDB 恢复
./scripts/restore.sh <backup_file>
```

### 清理

```bash
# 清理未使用的镜像
docker image prune -a

# 清理未使用的卷
docker volume prune

# 清理所有未使用资源
docker system prune -a --volumes
```

## 📞 支持

如有问题，请查看日志：
```bash
docker compose logs -f
```

## 📄 许可证

[Your License]
