# 公网 quant-web 只读响应缓存改动方案（提案）

> 状态：**提案（RFC）**。本文件只描述方案，不改变任何模板、脚本或线上配置。
> 实施前必须先完成 §6 的路由审计，并回填 §5.4 的白名单表。
> 起草日期：2026-12-30（基于当日对公网主机与本地仓库的实测）。
> 修订：v2 —— 按 PR #4 首轮自动评审意见：cache key 去掉 `$host`、部署改原子顺序、
> 115 回滚壳补挂载、补充 `proxy_cache_bypass` 取舍说明。
> v3 —— 按 PR #4 二轮自动评审意见：部署改停 cron 并给脚本加配置指纹重建（`flock` 自锁问题）、
> cache key 按接口参数白名单（query 泛洪）、`use_stale` 默认只留 `updating`、白名单改精确匹配 `location =`、
> `inactive` 提到 12h、文档脱敏为占位符。
> v4 —— 按 PR #4 自动评审意见：白名单首版只收无参数或有限枚举参数接口、参数 key 用 `map` 归一化并绕过非法值、
> 写明"只缓存 200、禁写非 2xx / `any`"硬约束、补匿名先行写缓存的验收用例、说明 304/HEAD 口径。
>
> 地址约定：本仓库为公开仓库，文档中不写真实公网 IP / tailnet IP / 后端地址，
> 统一用 `<public-host>`、`<tailnet-node-ip>`、`<backend-host>` 占位（与 `scripts/update_public_web_254.sh`
> 里的 `203.0.113.11` / `100.64.0.66` 约定一致）；真实值只留在私有运维笔记与主机 `/root/quant-web/update.env`。

## 1. 背景与现状（2026-12-30 实测）

公网入口与本地数据面分离：

| 层 | 位置 | 现状 |
|---|---|---|
| 公网入口 | `<public-host>`（VOLC，tailnet 节点 `quant-web-build` = `<tailnet-node-ip>`） | 只跑一个 standalone `quant-web` 容器（`quant-dashboard:sha-<short-sha>`，nginx 反代 + 静态前端） |
| 反代上游 | `BACKEND_URL=http://<backend-host>:3001` | 走 tailnet 回本地 WSL 的 `quant-api` |
| 数据面 | 本地 WSL compose（21 个服务） | `quant-api`、Mongo、MCP、scheduler 全在本地；Mongo 是唯一写源 |
| 本地前端 | 本地 WSL compose 的 `quant-web` | `BACKEND_URL=http://quant-api:3001`（docker 内网），**不用** hardened 模板 |

- 公网容器的 nginx 模板由主机文件覆盖镜像内置模板：
  - 主机：`/root/quant-web-backup/quant-web-115-hardened.conf.template`，同时挂到
    `/etc/nginx/templates/default.conf.template` 和 `http.conf.template`；
  - 仓库：`apps/nginx/quant-web-115-hardened.conf.template`（只被 `scripts/update_public_web_254.sh`
    和 `apps/docker-compose.115.yml` 引用；后者是 115 回滚壳，`ALLOWED_SERVICES_ON_115` 已空）。
- 容器 `HostConfig.Memory=134217728`（128m），实测占用 **8.84MiB / 128MiB**。
- 主机：总内存 3912MiB（available ≈ 3.0G），swapfile 4G，磁盘 23G 可用。
- **当前没有任何响应缓存**：容器内 `/etc/nginx/conf.d/default.conf` 全文只有一处
  `proxy_cache off`（`location = /api/assistant/chat/stream` 的 SSE 保护）；
  `/etc/nginx/` 下没有 `proxy_cache_path` / cache zone；`location /api/` 与 `/records/`
  每次请求都 `proxy_pass $backend_url$request_uri` 回源。
  客户端侧只有静态资源的 `Cache-Control` 和 `/m/` 的 Service Worker（只碰 `/m/` 静态）。

## 2. 目标与非目标

**目标**

1. 让公网主机的 `quant-web` 承担"公开只读接口的 HTTP 响应缓存"：命中时不回源、不走 tailnet，
   减少回本地 `quant-api` 的重复读和家宽上行压力；未命中仍走原链路。
2. 缓存只加在公网主机；**不把 `quant-api` / Mongo / Redis 搬到公网**，不扩散 secrets。
3. 改动可回滚、可观测、可验证命中率。

**非目标**

- 不做按用户 / 按 token 的缓存（个人化接口一律不缓存，见 §4）。
- 首版不做主动 purge（写后失效）；只靠 TTL。
- 不缓存 POST/PUT/DELETE/SSE/WebSocket、`/api/auth/*`、`/api/mcp*`、`/api/assistant/*`。
- 不改 `quantFinance` 业务代码（若审计发现给公共接口补 `Cache-Control` 才必要，另开 PR）。
- 不涉及 Cloudflare / CDN / 数据同步到公网。

## 3. 方案总览

在公网主机的 `quant-web` nginx 层增加一个 `proxy_cache` 区域，只对**白名单 location** 启用：

```
浏览器 → <public-host> quant-web nginx ──命中──→ 直接返回缓存（不回源）
                                      └─未命中→ proxy_pass → <backend-host>:3001（tailnet，原链路）
```

影响面：

| 对象 | 是否受影响 | 说明 |
|---|---|---|
| 公网主机 `quant-web` | 是 | 模板 + 更新脚本 + 新增 conf.d 片段与缓存卷 |
| 本地 WSL `quant-web` | **否** | 用镜像内置模板（只挂 cert 与 articles 内容），不挂 hardened 模板 |
| 115 回滚壳（`docker-compose.115.yml`） | 同仓模板 | 已被停用。**注意**：该文件只挂模板、没有 cache conf 挂载；模板一旦引用 `api_cache`，启用它会直接启动失败 ⇒ 必须同步补挂载（见 §5.5），否则等于废掉这条回滚路径 |
| 本地 `quant-api` / Mongo | 否 | 命中缓存的请求不再到达；未命中行为不变 |
| `quantFinance` 业务代码 | 否 | 见 §2 非目标 |

## 4. 约束与安全边界（必须先看）

1. **不能整段缓存 `/api/`**。nginx 默认 cache key 是 `$scheme$proxy_host$request_uri`，
   **不含 `Authorization` / `Cookie`**；命中缓存时**不转发上游**，等于跳过 `quant-api` 的 JWT、
   `require_module`、限流等校验。缓存响应会落到公网主机磁盘上。
   ⇒ 只有满足下列**四条**的接口才进白名单：
   - 响应与请求者身份无关：**带 token 与不带 token 响应体逐字节一致**（后端不按 token 追加字段）；
   - 幂等只读 GET（HEAD 可）；
   - **可公开**：即"未登录用户拿到这份数据也能接受"（因为缓存命中时鉴权被绕过）；
   - 数据陈旧度可接受：陈旧窗口 = TTL，且业务上不要求写后立即可见。
2. **nginx 默认缓存行为**：不缓存带 `Set-Cookie` 或 `Cache-Control: private / no-store / no-cache`
   的响应；上游不给缓存头且没有 `proxy_cache_valid` 则不缓存；默认只缓存 GET/HEAD。
   **禁止** `proxy_ignore_headers` 绕过上游缓存头。
   **硬约束**：白名单 location 的 `proxy_cache_valid` 只允许写 `200 <ttl>`；**禁止对非 2xx 状态码写
   `proxy_cache_valid`（4xx/5xx/304 一律不缓存），`proxy_cache_valid any` 一律禁止**——否则匿名或
   带 token 的 401/403/429/错误页会被缓存 6h 发给所有人。同理禁止用 `proxy_cache_valid 200 4xx`
   之类把匿名错误响应写进缓存。
3. **失效只有 TTL**。本地 `quant-api` 写库后无法通知公网缓存（首版不做 purge）。
   如果将来需要写后失效，另加一个仅 tailnet 可达、带内部 key 的 purge location（本次不做）。
4. **公网刷量风险**：缓存命中接口可被未登录请求打，虽然不打到本地，但会消耗公网主机带宽/CPU；
   白名单 location **默认加 `limit_req`**（见 §5.2；参考现有 `auth_limit` / `feedback_limit` 写法），
   不能只写"视接口加"。
5. **cache key 不能由客户端任意扩张**（两条泛洪面都要堵）：
   - **`$host` 不能进 key**：本模板 `server_name _;` 不校验 Host，任何 `Host: xxx` 都会被接收；
     用 `$host` 做 key 可被随机 Host 刷出无限 key，撑爆 `keys_zone` / `max_size`。
   - **`$request_uri` / `$args` 不能直接进 key**：FastAPI 默认忽略未声明的 query 参数，匿名请求给
     白名单接口追加 `?_=<rand>` 或调换参数顺序就会生成新 key，同样能刷满缓存。无参数接口的 key 用
     `$uri`（不含 args）；有参数的接口只把**后端 handler 实际读取的参数**显式拼进 key（见 §5.2），
     参数集合必须来自 §6 审计，不能图省事用 `$args`。
   - 两者共同前提：cache key 只由「常量前缀 + 已审计的 URI/参数」构成，与请求头、未声明参数无关。
   - **参数取值必须白名单归一化，不得把原始 `$arg_*` 直接拼进 key**：`$arg_code` 是未转义的客户端原始值，
     nginx 层没有格式约束，直接进 key 与 §4.5 要堵的 `$args` 泛洪是同一个面。**首版白名单只收
     "无参数接口"或"参数取值是有限枚举的接口"**；带自由字符串/分页/任意数值等参数空间无界的接口
     一律不改 location，直接走原 `/api/` 回源。确需按参数缓存时，先在 `00-cache.conf`（http 级）用
     `map` 枚举合法值归一化，key 只用归一化后的变量，非法值通过 `proxy_cache_bypass` 绕过缓存
     （见 §5.2 模板片段）。
6. **`proxy_cache_use_stale` 会让"陈旧窗口"突破 TTL**：`error timeout` 下 nginx 没有原生的最大 stale
   时长，上游（tailnet 或 quant-api）持续故障期间会一直返回过期缓存，TTL 6h 的条目可能陈旧一整天，
   且响应仍是 200、前端无感知。所以默认**只开 `updating`**（并发更新期间返回旧值，窗口受上游超时约束），
   不开 `error timeout`；上游故障时宁可返回 502/504（可见、可告警）。若主人坚持要"上游挂了也出旧数据"，
   再单独开启并把"无上限陈旧"写进风险接受（见 §11-8）。日志里 `STALE` 与 `HIT` 可区分。
7. **`proxy_cache_bypass $http_authorization` 是个取舍，默认不做**：加了它确实能兜底"白名单误收
   带身份响应"——带凭据请求永远不回缓存、不写缓存；但本站是登录墙内应用，正常浏览器请求几乎都带
   `Authorization`（token 在 localStorage），一加就等于**已登录用户 0 命中**，缓存对主要流量失效。
   所以默认选择是「带不带 token 共用同一份缓存 + 靠 §6 审计与 §8 验收保证数据可公开」；
   这条作为开放问题交主人拍板（§11），并给出不牺牲命中率的加固替代：**Phase 1 上游显式 opt-in**
   （让 quant-api 对白名单接口返回 `Cache-Control: public, s-maxage=N`，nginx 去掉 `proxy_cache_valid`，
   只信上游的公共缓存声明——审计漏收时私人响应默认带 `private`/无头 ⇒ 不落缓存，fail-safe）。

## 5. 改动清单（预计 5 处，实施时一个 PR）

### 5.1 新增 `apps/nginx/quant-web-115-hardened-cache.conf`（http 级片段）

挂载到容器 `/etc/nginx/conf.d/00-cache.conf`（镜像 `nginx.conf` 有 `include /etc/nginx/conf.d/*.conf`；
官方 entrypoint 只重写 `/etc/nginx/templates/`，不会覆盖该文件）。示意：

```nginx
# 只给白名单 location 引用。cache key 不含 Authorization —— 因此只允许可公开数据。
proxy_cache_path /var/cache/nginx/api levels=1:2 keys_zone=api_cache:10m
                 max_size=200m inactive=12h use_temp_path=off;

log_format cache_status '$remote_addr [$time_local] "$request" $status $body_bytes_sent '
                        'cache=$upstream_cache_status upstream=$upstream_addr rt=$request_time';

# 白名单接口默认限流（rate 按接口再定；这里给一个保守的共享桶）
limit_req_zone $binary_remote_addr zone=api_cache_limit:10m rate=20r/s;
```

- **`inactive` 不能设 5m**：`inactive` 按"最近访问时间"淘汰条目，不是 TTL；5m 会让 30min–6h TTL 的
  低频条目（基础资料、成分股、日历）在有效期内就被清掉，命中率极低。取 `inactive=12h`（≥ 最长 TTL 6h
  的两倍）；容量仍由 `max_size=200m` 兜底，内存仍只占 `keys_zone=10m`。
- cache key 在每个白名单 location 内**显式**写，规则见 §5.2；不能用默认值（`proxy_pass` 用变量时
  `$proxy_host` 不确定），**不能用 `$host`**，**也不能直接用 `$request_uri` / `$args`**（见 §4.5）；
- `/var/cache/nginx/api` 用 **docker named volume**（如 `quant-web-cache`），
  避免主机目录 uid 权限问题，也让缓存跨容器重建保留；
- 如确认只需要日志、不想对外暴露内部状态，响应头 `X-Cache-Status` 验收后去掉，日志格式保留。

### 5.2 修改 `apps/nginx/quant-web-115-hardened.conf.template`

在 HTTPS server 内、`location /api/` 之前新增白名单 location。**逐条精确匹配 `location =`**
（exact 优先级最高；不能用 `^~ /api/<prefix>/` 这种前缀写法——前缀会覆盖该路径下所有子路径和未来新增路由，
把未审计的接口一起纳入匿名共享缓存；也不要写尾斜杠，实际请求不带尾斜杠会匹配不到）。带路径参数的接口
才用**锚定正则** `location ~ ^/api/<res>/[0-9]{6}$`（现有 `location /api/` 是普通前缀，正则优先于它；
模板里已有的静态资源正则只匹配扩展名，不冲突）：

```nginx
# ── 可缓存白名单：可公开只读 GET（逐条 = 精确匹配；URI 见 §5.4；未审计前不要启用）────
location = /api/<exact-path> {
    limit_req zone=api_cache_limit burst=40 nodelay;

    proxy_pass $backend_url$request_uri;
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    # 不设 Upgrade / Connection upgrade（非 WS）

    proxy_cache api_cache;
    # 无 query 参数接口用 $uri（不含 args）：随机 ?_=<rand> 不会生成新 key
    proxy_cache_key "quant-web:$uri";
    # 有参数的接口只能用 map 归一化后的变量，见下方片段；禁止直接拼 $arg_*
    proxy_cache_methods GET HEAD;
    proxy_cache_valid 200 30s;          # 只缓存 200；4xx/5xx/304 不缓存（§4.2 硬约束）
    proxy_cache_lock on;                # 合并并发回源
    proxy_cache_use_stale updating;     # 只开 updating；不开 error timeout（陈旧无上限，见 §4.6）
    add_header X-Cache-Status $upstream_cache_status always;

    # add_header 不继承：安全头必须重复（同 /m/sw.js 的历史做法）
    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "DENY" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;

    access_log /var/log/nginx/access.log cache_status;
}
```

注意：

- **cache key 规则**：无参数接口 `proxy_cache_key "quant-web:$uri";`；有参数接口把 §6 审计中后端
  handler 实际声明的 query 参数逐个拼进 key（顺序固定、不含未声明参数），不直接拼 `$args` /
  `$request_uri`，也**不直接拼原始 `$arg_*`**。首版白名单**只收无参数或参数取值是有限枚举的接口**；
  带自由字符串、分页等无界参数的接口一律不改 location，直接走原 `/api/` 回源（§4.5）。
- **按参数缓存的模板片段**（`map` 必须放 http 级，即 `00-cache.conf`，且枚举值来自 §6 审计）：
  ```nginx
  # 00-cache.conf（http 级）：枚举每个参数的合法取值；未列出的值归一化为空串
  map $arg_code $cache_code {
      default    "";
      "600000"   "600000";
      "000001"   "000001";
  }
  map $arg_period $cache_period {
      default    "";
      "1d"       "1d";
      "1w"       "1w";
  }
  # 任一参数非法 ⇒ bypass 缓存（不读也不写），直接回源
  map $cache_code $cache_param_bypass {
      ""       1;
      default  0;
  }
  map $cache_period $cache_period_bypass {
      ""       1;
      default  0;
  }
  ```
  ```nginx
  location = /api/<param-path> {
      # ……安全头、limit_req、proxy_pass 同无参数模板……
      proxy_cache api_cache;
      proxy_cache_key "quant-web:$uri?code=$cache_code&period=$cache_period";
      proxy_cache_bypass $cache_param_bypass $cache_period_bypass;
      proxy_no_cache $cache_param_bypass $cache_period_bypass;
      proxy_cache_valid 200 30s;
  }
  ```
  非法参数值不计入 key（key 里是空串）且被 `proxy_cache_bypass` 强制绕过缓存，不会用任意值扩张 key。
- **304 / HEAD 口径**：
  - `proxy_cache_valid 200 <ttl>` 只缓存 200；4xx/5xx/304 一律不缓存（§4.2 硬约束）。带
    `If-None-Match` / `If-Modified-Since` 的条件请求在命中缓存时由 nginx 基于缓存响应回 304；
    MISS 时若上游直接回 304，该响应不落缓存。因此 §8 验收「第 1 次 MISS、第 2 次 HIT」一律用
    **不带条件头**的 `curl`，带条件头时 `$upstream_cache_status` 统计口径以不含条件的请求为准。
  - `proxy_cache_methods GET HEAD` 允许缓存 HEAD（nginx 默认 `proxy_cache_convert_head on`，HEAD
    回源按 GET 取完整响应、命中时只回头不带 body）；验收同样以 GET 为准，HEAD 只用于确认状态码/头一致。
- **不要碰** `location = /api/assistant/chat/stream`（SSE，已有 `proxy_cache off`，精确匹配优先）；
- `location /api/` 里带 `Upgrade`/`Connection $connection_upgrade`，白名单块不要复制；
- `proxy_cache_valid` 的 TTL 按数据类别定，建议区间见 §5.4；
- `limit_req` 用共享桶 `api_cache_limit`，burst/rate 可按接口单独覆写；注意 `limit_req_status 429` 已有；
- **不要默认加** `proxy_cache_bypass` / `proxy_no_cache $http_authorization`：会让已登录用户完全绕过缓存
  （取舍见 §4.7）。若主人拍板要"宁可 0 命中也不冒污染风险"，再按 §4.7 的变量写法加上，并把预期命中率
  口径从"全部用户"改成"匿名请求"。

### 5.3 修改 `scripts/update_public_web_254.sh`（并同步主机 `/root/quant-web/update-quant-web.sh`）

1. `--memory 128m` → `--memory 512m`（docker 的 memory 是上限不是预留，平时仍 ~10–30m）。
2. 新增变量 `CACHE_CONF=/root/quant-web-backup/quant-web-115-hardened-cache.conf`、
   `CACHE_VOL=quant-web-cache`；启动前 `docker volume create`（幂等）。
3. `docker run` 增加 `-v "${CACHE_CONF}:/etc/nginx/conf.d/00-cache.conf:ro"`、
   `-v "${CACHE_VOL}:/var/cache/nginx/api"`。
4. 部署前校验：`CACHE_CONF` 必须存在（照 `TEMPLATE` 的 `-f` 检查方式）。
5. **模板与 cache conf 必须成对存在**：模板引用 `api_cache` 而 conf 缺失会让 nginx 启动失败；
   且失败后的"回滚旧镜像"仍用同一套挂载与同一份模板，一样起不来。上线顺序与加锁见 §9。
6. **加配置指纹触发重建**：脚本现在的早退条件是「镜像 sha 相同且 healthy」就直接 `exit 0`
   （`scripts/update_public_web_254.sh:79-82`），所以只改模板 / 挂载 / 内存**不会**触发重建，本次上线会
   静默不生效，以后任何模板改动也一样漂移。做法：把 `TEMPLATE` 与 `CACHE_CONF` 的 sha256 加上启动参数
   （memory、挂载、volume）合成 `config_sha`，`docker run` 加 `--label quant-web.config-sha=${config_sha}`；
   早退条件改为「镜像相同 && healthy && 容器 label 的 config_sha 相同」。另外支持 `FORCE_REBUILD=1`
   环境变量跳过早退（维护窗口手动触发用）。

### 5.4 白名单表（待 §6 审计回填，本 PR 留空）

| URI（完整 path） | 方法 | 需登录 | 随 token 变 | 后端读取的 query 参数 | TTL | 备注 |
|---|---|---|---|---|---|---|
| （Phase 0 审计后填写） | GET | 否 | 否 | 无（key 用 `$uri`） | 30s / 5min / 1h | — |

- URI 一栏**填完整 path**，不填 router 前缀；带路径参数的写正则模板。
- query 参数一栏决定 `proxy_cache_key` 怎么拼：只有这里列出的参数才进 key，未列出的参数一律不进 key
  （所以必须确认后端确实不读它们）。
- **首版白名单只收"无参数"或"参数取值是有限枚举"的接口**；带自由字符串/分页等参数空间无界的接口
  不列入白名单、不改 location，直接走原 `/api/` 回源。需要按枚举参数缓存时，必须同时给出
  `00-cache.conf` 的 `map` 枚举表（非法值绕过缓存不读写，见 §5.2）。
- TTL 粗分：盘中行情 10–30s；榜单/评分/热榜 1–5min；基础资料/成分股/日历 30min–6h。

### 5.5 修改 `apps/docker-compose.115.yml`

模板引用 `api_cache` 后，115 回滚壳若仍只挂模板会直接启动失败。须同步：

- 加 `- ./nginx/quant-web-115-hardened-cache.conf:/etc/nginx/conf.d/00-cache.conf:ro`；
- 加 named volume `quant-web-cache:/var/cache/nginx/api`（compose 顶层声明）；
- `limits.memory: 128m` 同口径调到 512m（可选，回滚壳可保持 128m，但不要低于实际需要）。

若已决定废弃 115 回滚路径，则改为删除该 compose override 并在这里注明——二选一，别留着半残。

## 6. Phase 0：路由审计（实施前前置，本 PR 不做）

**产出**：上表——逐 URI 的"可公开只读"白名单，以及每个 URI 的 TTL 建议。

- 粗扫（2026-12-30，仅 grep `routers/*.py` 函数签名，**未逐条核实，不能当结论**）：
  GET 路由中约 240 处显式依赖 `get_current_active_user`，23 处叠加 `require_module`，
  76 处签名里未出现用户依赖（其中含 `admin.py`、router 级依赖、内部服务密钥端点等）。
- 审计方法：
  1. 每个候选 router 先看 `APIRouter(dependencies=[...])` 级依赖；
  2. 逐路由看 handler 是否只依赖 path/query、不读当前用户；
  3. **实测**：无 token `curl` 与带 token `curl` 同一 URL，响应体必须一致（排除仅状态码 401 的）；
  4. 确认响应里没有随 token 变化的字段（自选标记、权限/模块可见性、个性化排序等）。
- 明确排除：`/api/auth/*`、`/api/user/*`、`/api/admin/*`、`/api/assistant/*`、`/api/mcp*`、
  `/api/permissions/*`、`/api/entitlements-matrix`、模块闸门接口（如 `/api/etf/national-team/*`）、
  全部非 GET、`/docs` `/openapi.json` `/redoc`。

## 7. 资源预算

| 项 | 当前 | 改动后 | 说明 |
|---|---|---|---|
| 容器内存上限 | 128m | **512m** | 上限非预留；实测当前 8.84MiB |
| `keys_zone` | — | 10m | 约 8 万个 key，够用 |
| `max_size` | — | 200m | 磁盘 23G 可用，无压力 |
| `inactive` | — | 12h | 必须 ≥ 最长 TTL（6h），否则长 TTL 条目提前被淘汰 |
| `api_cache_limit` 限流桶 | — | 10m | 新增 `limit_req_zone`，白名单接口默认限流 |
| 主机内存 | available ≈ 3.0G | 可用 ≈ 2.8G+ | 机器上只有这一个容器 |
| 更新重建 | — | named volume 保留缓存 + config-sha label 触发配置变更重建 | 否则每次发布冷缓存、模板改动不生效 |

## 8. 观测与验收

- 日志：`cache=$upstream_cache_status` 写入 access.log；`docker logs quant-web | grep 'cache=HIT'` 计数。
- 验收：同一 URI 连发两次（不带条件头）→ 第 1 次 `MISS`、第 2 次 `HIT`；
  **写入口校验（顺序不能反）**：先清缓存，用**匿名（不带 token）**请求一个白名单接口使其 MISS 写入缓存，
  再带有效 token 请求同一 URL → 响应必须与匿名响应**逐字节一致**（`cmp`/`diff` 比对 body 与状态码）；
  随后再反向测一次（带 token 先写、匿名再读）也须逐字节一致；且缓存 `HIT` 后匿名请求拿到的内容
  必须本身可公开（不能在实测中看到任何个人化字段）；
  非 2xx 不缓存：匿名或带 token 触发 401/403/429/5xx 时响应无缓存写入（再次正常请求仍回源）。
  随机伪造 `Host` 连发 → 不会产生新的缓存条目（对同一 URI 仍 `HIT`）；
  同一 URI 追加随机 `?_=<rand>` 或调换 query 参数顺序 → 仍命中同一 key，缓存条目数不增长
  （`/var/cache/nginx/api` 文件数 / `keys_zone` 占用不变）；有参数接口只按白名单参数区分 key，
  非法参数值走 `proxy_cache_bypass`（响应无 `X-Cache-Status: HIT`、不新增缓存条目）；
  未列入白名单的子路径（如 `/api/<endpoint>/extra`）→ 走 `/api/` 回源，不带缓存（响应无 `X-Cache-Status`）；
  上游故障演练（**必须在临时容器或副本上做，不改生产 `BACKEND_URL`、不停生产 `quant-api`**）：
  临时把 `BACKEND_URL` 指向黑洞端口 → 白名单接口返回 502/504（不是无限期 `STALE` 旧数据），
  日志 `cache=` 字段可见 `STALE`/`EXPIRED` 区分；
  `/docs` `/api/mcp` `/assistant` `/ws` 仍 404；安全头 4 条齐全；容器 healthy、内存 < 100m；
  SSE 的 `/api/assistant/chat/stream` 不受影响（仍是 `proxy_buffering off`）。
- 观察 1–2 个交易日；命中率过低（如 < 20%）或出现 TTL 陈旧投诉 → 回滚。

## 9. 部署与回滚（实施时）

**部署（顺序不能变：主机模板被 cron 每 5 分钟检查，中间窗口若触发重建会因缺 conf 起不来）**：

1. Phase 0 审计回填 §5.4，完成 §5.1–§5.5 的仓库改动。
2. **先**把 `quant-web-115-hardened-cache.conf` 上传到 `/root/quant-web-backup/`。旧模板不引用
   `api_cache`，这份 conf 只是多一个未被引用的 zone + log_format，对旧容器无影响。
3. 在临时目录用新模板 + 新 conf 渲染 `nginx -t`（envsubst 同 entrypoint 的变量列表，沿用 2026-12-25 的做法）。
4. **暂停 cron，不要用脚本自己的锁文件做外层锁**：脚本开头就是 `exec 9>"$LOCK"; flock -n 9`
   （`scripts/update_public_web_254.sh:63-67`）。外层若再 `flock /tmp/quant-web-update.lock -c '...'`，
   窗口内调用更新脚本会自己撞锁，记 `another update is running; skip` 后 `exit 0`，等于什么都没做。
   改为：`crontab -l > /root/quant-web/crontab.bak`，编辑去掉 `update-quant-web.sh` 那行
   （或 `crontab -r` 后只保留备份），验收完再 `crontab /root/quant-web/crontab.bak` 恢复。
5. 同一受控窗口内：备份 host 模板、`/root/quant-web/update-quant-web.sh`、`crontab` →
   替换为新模板 / 新脚本（`--memory 512m`、conf 挂载、`docker volume create quant-web-cache`、
   `config-sha` label）→ 触发重建。**注意镜像 sha 未变时脚本会早退**（`current == image && healthy`），
   所以用 `FORCE_REBUILD=1 /root/quant-web/update-quant-web.sh` 触发（见 §5.3-6）；若不走 `FORCE_REBUILD`，
   需先 `docker rm -f quant-web` 再跑脚本，此时 `old_image` 为空、失败不会自动回滚，要手工用备份镜像
   `docker run` 拉起（不推荐）。
6. 按 §8 验收 → 恢复 crontab（`crontab /root/quant-web/crontab.bak`）→ 确认下一周期 cron 日志
   `already on ...; skip` 正常。最后同步仓库文件并提交。

**回滚**：还原 `.bak` 的 host 模板与 `update-quant-web.sh` → 重建/重启容器；conf 与 named volume
可留着（旧模板不引用 zone，无害）。

注意：模板引用 `api_cache` 而 conf 不在时 nginx 起不来——回滚必须是"模板 + 挂载"一起回，
不能只删其中一个。上面第 2 步"先传 conf"正是为了让"模板与 conf 不同步"这个失败态不可能出现。

## 10. 风险清单

| 风险 | 缓解 |
|---|---|
| 白名单误收需鉴权/个人化接口 → 缓存命中即绕过鉴权 | §6 四条准入 + 无 token 实测比对；先只放最保守的一组 |
| 数据陈旧（TTL 窗口） | TTL 按数据类别定；先观察再放大范围 |
| 模板 / cache conf / 挂载不同步导致 nginx 起不来（回滚也会失败） | 成对校验 + 临时容器 nginx -t + 一起回滚 |
| 新增 location 漏写安全头（`add_header` 不继承） | 模板里显式重复 4 条安全头 |
| 重建丢缓存 → 冷启动 | named volume 保留 |
| 内存 OOM / 影响主机 | 512m 上限 + zone 10m + max_size 200m |
| 白名单接口被匿名刷 | 每个白名单 location 默认 `limit_req zone=api_cache_limit`（§5.2） |
| 随机 Host / 随机 query 泛洪 cache key | key 只用「常量前缀 + `$uri` / 已审计参数」；无参数接口不含 args；有参数接口只列 handler 实际读取的参数（§4.5、§5.2） |
| 前缀匹配覆盖未审计子路径 → 鉴权被绕过 | 逐条精确匹配 `location =`；带路径参数的用锚定正则 `^...$`；白名单表只填完整 path（§5.2、§5.4） |
| `use_stale error timeout` 让过期数据无限期返回 | 默认只开 `proxy_cache_use_stale updating`；上游故障宁可 502/504（§4.6） |
| 上游持续故障时是否要旧数据兜底 | 开放问题 §11-8；开启需接受无上限陈旧并在前端展示数据时间 |
| `inactive` 过短 → 长 TTL 条目提前淘汰 | `inactive=12h`（≥ 最长 TTL 6h 的两倍） |
| 模板/挂载/内存改动不触发重建 → 静默不生效 | 加 `config-sha` label 进早退条件 + `FORCE_REBUILD=1`（§5.3-6） |
| cron 在"换了模板还没换脚本"的窗口内重建 → nginx 起不来且回滚同死 | 先传 conf；窗口内暂停 cron（不要用脚本锁文件做外层锁）；同一窗口内一次性换模板+脚本；临时容器 `nginx -t` 预检 |
| 公开仓库泄露真实地址/拓扑 | 文档统一占位符；真实值只留私有运维笔记与主机 `update.env`（§12） |
| 115 回滚壳缺 conf 挂载 → 启用即失败 | 同步改 `docker-compose.115.yml`（§5.5）或明确删除该路径 |

## 11. 开放问题（待拍板）

1. 白名单范围与 TTL 取值（行情 30s？榜单 5min？）；
2. 是否需要写后主动 purge（首版建议不做）；
3. `X-Cache-Status` 响应头长期保留还是仅验收期 / 只留日志（建议只留日志）；
4. 本地 WSL `quant-web` 是否同步开缓存（默认不需要，docker 内网即可）；
5. 验收阈值与观察周期；
6. 是否默认加 `proxy_cache_bypass` / `proxy_no_cache $http_authorization`（默认**否**：会让登录用户
   0 命中；见 §4.7）；
7. 是否做 Phase 1"上游 `Cache-Control` opt-in"加固（审计漏收时 fail-safe，但需改 quantFinance 少量代码）；
8. 上游（tailnet/quant-api）持续故障时，是否允许返回过期缓存兜底（即开 `proxy_cache_use_stale error timeout`）。
   默认**否**：nginx 无法限制最长 stale 时长，开了就可能无限期返回旧行情/旧评分且状态仍是 200；
   若要开，需同时在响应里给出数据时间戳并在前端提示。

## 12. 参考

- 私有运维笔记（llm-wiki `projects/trading/ops/` 下公网 quant-web 部署、tailnet 接入、funnel 暴露面风险三篇；
  真实地址只记在那里）
- llm-wiki `projects/trading/repos/quantFinance-dashboard/mobile-pwa-20261225.md`（外层模板踩坑与改法）
- 仓库：`apps/nginx/quant-web-115-hardened.conf.template`、`scripts/update_public_web_254.sh`
- 脱敏约定：`scripts/update_public_web_254.sh:22-27`（部署特定值留在主机 `/root/quant-web/update.env`，
  公开仓库用占位地址）
