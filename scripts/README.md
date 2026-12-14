# scripts/

运维与 CI 辅助脚本。除特别说明外均可直接执行，不依赖仓库内其他目录。

| 脚本 | 用途 | 运行环境 |
|---|---|---|
| [`llm-status.py`](./llm-status.py) | 一条命令查 Ark / MiniMax / 百炼 / 七牛四家的剩余额度 | WSL 开发机 |
| [`bump-versions-env.sh`](./bump-versions-env.sh) | 由 app 仓库 CI 调用，bump `apps/versions.env` + 写 CHANGELOG | GitHub Actions |
| [`wait-for-acr-tag.sh`](./wait-for-acr-tag.sh) | 阻塞等待镜像 tag 在阿里云 ACR 可读，避免空部署 | GitHub Actions |
| [`notify_ci_dingtalk.py`](./notify_ci_dingtalk.py) | CI 失败时发钉钉 markdown 告警 | GitHub Actions |
| [`test_notify_ci_dingtalk.py`](./test_notify_ci_dingtalk.py) | 上面那个的 stdlib unittest | GitHub Actions |

## llm-status.py

一条命令查四个 Claude Code 后端的剩余额度：

- **Ark key 池**（`ccp`）：读本机 `ark-proxy` 的 `/status`，把 `cooldown_until`
  的 unix 时间戳转成 `11-27 23:59`，并给出剩余时间
- **MiniMax Token Plan**（`ccm`）：调 `https://api.minimax.io/v1/token_plan/remains`，
  显示本期窗口（5 小时）和本周池的**剩余百分比**
- **百炼 Token Plan**（`ccb/ccq`）：跑 `bl usage token-plan --output json`；正常时
  显示各窗口剩余百分比，控制台没返回数据时打「套餐异常」提示
- **七牛云 AI 推理**（`ccn2`）：七牛**没有** usage/quota 接口（`/v1/usage`、`/v1/quota`
  都 404），只能实际发请求试探。脚本打 3 个请求：同一段约 450 token 前缀连发两次，
  第一次探账号可用性、第二次看 `cache_read_input_tokens` 有没有命中 →
  **判定配置模型的 prompt cache 是否生效**（不生效 = 每轮按整个上下文全价）；
  第三次查旧账号 `ccn` 有没有解封。错误码能区分七牛的两种 429：
  `UID rate limit reached for TPD`（日额度，见底等北京时间 00:00 重置）
  和 `rate limit reached for RPM`（约 5~6 请求/分钟）

```bash
./scripts/llm-status.py            # 四家都查
./scripts/llm-status.py --ark      # 只看 Ark
./scripts/llm-status.py --minimax  # 只看 MiniMax
./scripts/llm-status.py --bailian  # 只看百炼
./scripts/llm-status.py --ccn2     # 只看七牛（等价 --qnaigc）
./scripts/llm-status.py --raw      # 原始 JSON
```

```
== Ark key 池 (ark-proxy 127.0.0.1:8787) ==  now: 2026-11-17 12:06:27
sticky: openai=ark7  anthropic=ark7

KEY   STATE     KIND   解冻时间     剩余
----  --------  -----  -----------  ------
ark7  cooldown  quota  11-17 14:26  2h20m
...
⚠️  没有可用 key：7 个都在冷却，ccp 会直接返回 503

== MiniMax Token Plan (ccm) ==  api.minimax.io/v1/token_plan/remains

MODEL           本期剩余  本期结束     本期倒计时  本周剩余  本周结束     本周倒计时
--------------  --------  -----------  ----------  --------  -----------  ----------
general         45%       11-17 13:00  53m         83%       11-23 08:00  5d19h
video (未启用)  100%      11-18 08:00  19h53m      100%      11-23 08:00  5d19h

== 百炼 Token Plan (ccb/ccq) ==  bl usage token-plan

⚠️  套餐异常：控制台没有返回额度数据（hasQuotaData=false）
    ccb/ccq 当前不可用，常见原因：
    - 套餐已过期或未续费
    - Console 登录的阿里云账号 ≠ 购买套餐的账号
    - key 已失效（模型端点会直接 403 AccessDenied.Unpurchased）
    排查: bl auth status / 百炼控制台 Token Plan 页面

== 七牛云 AI 推理 (ccn2) ==  api.qnaigc.com  now: 2026-12-14 19:25:43

项      值                                 状态
------  ---------------------------------  -------------------------
账号    新账号 ccn2 (qnaigc2.json)         可用（1.03s）
模型    deepseek/deepseek-v4.1-flash-1017  -
缓存    cache_read=256 / 新增=81           生效 ✓
旧账号  ccn (qnaigc.json)                  账号封禁 (account_banned)
```

- `--raw`：输出 `{"ark": {...}, "minimax": {...}, "bailian": {...}, "ccn2": {...}}`，时间戳保持原始单位（Ark 为秒，MiniMax 为毫秒）
- 四个数据源互不影响：一个挂了其余照常显示，失败信息走 stderr
- `STATE=cooldown` 但 `剩余=已到期`：代理的标记还没刷新，下次被选中时会自动转 `ok`
- MiniMax 百分比字段是**剩余**不是已用（接口字段名叫 `usage_count`，历史坑）
- 百炼 `hasQuotaData=false` 表示控制台查不到订阅数据，脚本只打「套餐异常」提示，
  **不算查询失败**（退出码仍为 `0`）；真正的登录/网络错误才记 `1`
- 七牛账号被封或 TPD 见底同样只提示、不算查询失败（能查到状态就算查到）
- 七牛检查**会发 3 个请求**（2 次缓存探针 + 1 次旧账号），占 RPM 配额（约 5~6 请求/分钟）
- 七牛缓存**按模型**生效：`deepseek-v4-flash` / `v4-pro` 没有前缀缓存（每轮全价），
  `v4.1-flash-1017` / `minimax-m3.1-flash` / `qwen3.8-max` 有 —— 换模型前先看这行
- 退出码：`0` 查询都成功 / `1` 至少一块查询失败（配置文件缺失也走 `1`）

前置条件（都是本机个人环境，不进仓库）：

- `~/.config/ark-proxy/config.json`，其中 `local_token` 用于 Ark 代理鉴权；
  `systemctl --user status ark-proxy` 为 running
- `~/.claude/profiles/minimax.json` 里的 `ANTHROPIC_AUTH_TOKEN`（`sk-cp-…`）；
  注意 `sk-api-…` 的按量计费 key 调不通这个接口
- 百炼：`bl` CLI（`npm i -g bailian-cli`）+ 控制台登录态 `bl auth login --console`；
  Token Plan 的 `sk-sp-…` key 本身**无权**查额度
- 七牛：`~/.claude/profiles/qnaigc2.json`（新账号 ccn2）和 `~/.claude/profiles/qnaigc.json`
  （旧账号 ccn，已封禁）里的 `ANTHROPIC_AUTH_TOKEN`；脚本用 profile 里的
  `ANTHROPIC_MODEL` 做探测，所以改模型后能直接看出缓存还有没有生效
- 脚本调用 `bl` 时按 bailian 协议带 `BAILIAN_CALLER_TYPE=script` 归因

已知边界：Ark 脚本读的是代理**内存里的**状态，重启服务会清空 cooldown（但不代表
上游额度恢复，下一次请求仍会 429 并重新标记）；`kind` 只记录**最后一次**失败的
类型——例如周额度到点解冻后，月额度可能仍然超限，要等真正发请求才会暴露。
