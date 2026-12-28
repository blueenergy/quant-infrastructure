#!/usr/bin/env python3
"""QMT 策略自动运行守护（host cron，每 10 分钟）。

背景：startupAutorun 是策略条目（<item>）的属性，条目一旦重建（改名/编辑器保存/
客户端迁移）就静默回到 0，然后每次客户端定时重启都只留下一行
`automatic run fail, m_bStartupAutorun:false`，桥静默断开。
见 llm-wiki/projects/trading/repos/quantTrader/bigqmt-strategy-auto-stop-root-cause.md

检查两项：
  1. config/indexUserConfig.xml 里必需策略条目的 startupAutorun 是否为 1；
  2. 今天的主日志里，这些策略最近 1 小时内是否出现 `automatic run fail`
     且此后没有再被 `[TradeStrategy]try run` 接管（覆盖「配置是 1 但登录失败没拉起来」）。
     注意：每次客户端重启（定时重启/手动重开）tryAutoRunStrategy 都会先打一条
     fail（m_isRuning:false），约 10 秒后重试成功写 `try run`（2026-12-27 实测
     08:51/15:07/20:51 三次重启均如此），所以 fail 后紧跟 try run 属正常启动过程，
     不是异常。

条目按「别名组」匹配（CLIENTS[].required 里每个列表是一组别名，任一命中即通过）：
QMT 编辑器里重命名策略会新建条目、删掉旧条目，所以改名后旧名会失配——
把新名追加进同一组即可，不要直接替换（旧的留着能覆盖改名回退的情况）。

只在异常集合变化、或同一异常持续 12 小时时发钉钉，避免刷屏。

用法: qmt_autorun_monitor.py [--dry-run]
"""
import json
import os
import re
import subprocess
import sys
import time
from datetime import datetime

# 每个 required 是「别名组」：组内任一名字在 config 里存在即算通过。
# QMT 编辑器里重命名策略会新建条目并删掉旧条目（2026-12-28 国金/国信
# QMT_QUOTE_SHM_GATEWAY_GJ->行情网关、QMT_EVENT_GATEWAY_GJ->交易网关、
# QMT_PROBE_STRATEGY->交易网关、QMT_QUOTE_SHM_GATEWAY_GS->行情网关），
# 所以这里同时保留旧名和新名；改名后再把新名加进来即可，不必立刻改脚本。
CLIENTS = [
    {
        "name": "E 模拟端 62129066",
        "config": "/mnt/e/国金QMT交易端模拟/config/indexUserConfig.xml",
        "logdir": "/mnt/e/国金QMT交易端模拟/userdata/log",
        # 2026-12-26 起国金模拟转 Windows shm 事件网关；旧 BIGQMT_TRADE_FILE 条目已随 file bridge 下线
        "required": [["QMT_EVENT_GATEWAY_GJ_SIM"]],
    },
    {
        "name": "D 实盘端 8885156549",
        "config": "/mnt/d/国金证券QMT交易端/config/indexUserConfig.xml",
        "logdir": "/mnt/d/国金证券QMT交易端/userdata/log",
        # 行情网关（QMTQ_GJ_）+ 交易事件网关（QMTEV_GJ_）
        "required": [
            ["QMT_QUOTE_SHM_GATEWAY_GJ", "行情网关"],
            ["QMT_EVENT_GATEWAY_GJ", "交易网关"],
        ],
    },
    {
        "name": "D 国信 iQuant 330030210437",
        "config": "/mnt/d/国信iQuant策略交易平台/config/indexUserConfig.xml",
        "logdir": "/mnt/d/国信iQuant策略交易平台/userdata/log",
        "required": [
            ["QMT_PROBE_STRATEGY", "交易网关"],
            ["QMT_QUOTE_SHM_GATEWAY_GS", "行情网关"],
        ],
    },
    {
        "name": "D 财通南方 75569019/975569019",
        "config": "/mnt/d/迅投QMT交易终端财通证券南方版/config/indexUserConfig.xml",
        "logdir": "/mnt/d/迅投QMT交易终端财通证券南方版/userdata/log",
        "required": [["普通账户"], ["融资账户"]],
    },
]

STATE = "/tmp/qmt_autorun_monitor.state"
NOTIFY = "/home/shuyolin/notify_dingtalk.sh"
REALERT_SECONDS = 12 * 3600
LOG_FAIL_WINDOW = 3600  # 只把最近 1 小时内的 automatic run fail 算作当前异常

ITEM_RE = re.compile(r"<item\s([^>]*)/>")
ATTR_RE = re.compile(r'(\w+)="([^"]*)"')
TS_RE = re.compile(rb"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})")


def parse_items(path):
    with open(path, "rb") as fh:
        text = fh.read().decode("utf-8", "replace")
    out = {}
    for raw in ITEM_RE.findall(text):
        attrs = dict(ATTR_RE.findall(raw))
        if attrs.get("name"):
            out[attrs["name"]] = attrs
    return out


def _line_ts(data, pos):
    """取 pos 所在行行首时间戳（epoch 秒），解析失败返回 None。"""
    line_start = data.rfind(b"\n", 0, pos) + 1
    ts = TS_RE.match(data[line_start : line_start + 19])
    if not ts:
        return None
    try:
        return datetime.strptime(ts.group(1).decode(), "%Y-%m-%d %H:%M:%S").timestamp()
    except ValueError:
        return None


def recent_run_failures(logdir, names):
    """返回最近 LOG_FAIL_WINDOW 秒内出现 automatic run fail 且之后未被 try run 接管的策略名。"""
    today = datetime.now().strftime("%Y%m%d")
    path = os.path.join(logdir, f"XtClient_{today}.log")
    if not os.path.exists(path):
        return []
    try:
        with open(path, "rb") as fh:
            data = fh.read()
    except OSError:
        return []
    now = time.time()
    hits = []
    for name in names:
        nb = name.encode()
        fail_pat = re.compile(re.escape(nb) + rb"[^\r\n]{0,160}?automatic run fail")
        run_pat = re.compile(rb"\[TradeStrategy\]try run[^\r\n]{0,240}?" + re.escape(nb))
        last_fail = None
        for m in fail_pat.finditer(data):
            when = _line_ts(data, m.start())
            if when is not None and (last_fail is None or when > last_fail):
                last_fail = when
        if last_fail is None or now - last_fail > LOG_FAIL_WINDOW:
            continue
        # fail 之后是否有成功的 try run 接管（QMT 重启后约 10s 重试成功）
        last_run = None
        for m in run_pat.finditer(data):
            when = _line_ts(data, m.start())
            if when is not None and (last_run is None or when > last_run):
                last_run = when
        if last_run is not None and last_run >= last_fail:
            continue
        hits.append(name)
    return hits


def check():
    problems = []
    for client in CLIENTS:
        try:
            items = parse_items(client["config"])
        except FileNotFoundError:
            problems.append(f"{client['name']}: 配置文件不存在（客户端未装/盘未挂载）")
            continue
        except OSError as exc:
            problems.append(f"{client['name']}: 读配置失败 {exc}")
            continue
        live = []
        for group in client["required"]:
            actual = next((alias for alias in group if alias in items), None)
            if actual is None:
                problems.append(
                    f"{client['name']}: 策略条目 {' / '.join(group)} 均不存在"
                    "（被删除、被改名为其它名字或正在重建）"
                )
                continue
            live.append(actual)
            item = items[actual]
            if item.get("startupAutorun") != "1":
                problems.append(
                    f"{client['name']}: {actual} startupAutorun={item.get('startupAutorun')}（应为 1）"
                )
        for name in recent_run_failures(client["logdir"], live):
            problems.append(f"{client['name']}: {name} 重启未自动拉起（日志 automatic run fail）")
    return problems


def load_state():
    try:
        with open(STATE) as fh:
            return json.load(fh)
    except Exception:
        return {}


def main():
    dry_run = "--dry-run" in sys.argv
    problems = check()
    cond = " | ".join(problems)
    now = time.time()
    stamp = f"{datetime.now():%F %T}"
    state = load_state()

    if not problems:
        if state.get("cond"):
            print(f"[{stamp}] RECOVERED (was: {state['cond'][:200]})")
        if not dry_run:
            with open(STATE, "w") as fh:
                json.dump({"cond": "", "ts": now}, fh)
        return 0

    print(f"[{stamp}] PROBLEM {cond}")
    same = state.get("cond") == cond
    fresh = now - float(state.get("ts", 0)) >= REALERT_SECONDS
    if same and not fresh:
        return 1
    if dry_run:
        print("dry-run: 不发送钉钉")
        return 1

    body = "；".join(problems) + (
        "\n处置：① QMT 客户端里确认网关条目的名字——本监控按条目名匹配，"
        "在 QMT 编辑器里改名会删旧建新导致失配（改名后把新名加进本脚本 CLIENTS[].required 别名组）；"
        "② 模型交易面板勾选「自动运行」（条目重建/改名会重置为 0）。"
    )
    try:
        subprocess.run([NOTIFY, "QMT 策略自动运行异常", body], check=False, timeout=30)
    except Exception as exc:  # noqa: BLE001 - 通知失败不能拖垮 cron
        print(f"notify failed: {exc}")
    with open(STATE, "w") as fh:
        json.dump({"cond": cond, "ts": now}, fh)
    return 1


if __name__ == "__main__":
    sys.exit(main())
