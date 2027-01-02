#!/usr/bin/env python3
"""Run isolated Mac, relay and paired simulator checks. Never target a physical device."""
import datetime
import fcntl
import json
import os
from pathlib import Path
import re
import signal
import socket
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
os.chdir(ROOT)
os.umask(0o077)
BASE = ROOT / "target/daily"
BASE.mkdir(parents=True, exist_ok=True)
lock = (BASE / "run.lock").open("w")
try:
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit("Another daily test is running.")
out = Path(tempfile.mkdtemp(prefix=datetime.datetime.now().strftime("%Y%m%d-%H%M%S-"), dir=BASE))
print("Report:", out / "report.md", flush=True)
env = {k: v for k, v in os.environ.items() if not k.startswith(
    ("AISTATE_", "APNS_", "SIMCTL_CHILD_", "TEST_RUNNER_", "PYTHONOPTIMIZE"))}
env["AISTATE_TEST_LANGUAGE"] = "en" if os.environ.get("AISTATE_TEST_LANGUAGE") == "en" else "zh"
env["HOST"] = "127.0.0.1"
env["AISTATE_DAILY"] = "1"
tools = ROOT / ".toolchain"
if (tools / "cargo/bin/cargo").exists():
    env.update(RUSTUP_HOME=str(tools / "rustup"), CARGO_HOME=str(tools / "cargo"),
               PATH=str(tools / "cargo/bin") + ":" + env["PATH"])
with socket.socket() as sock:
    sock.bind(("127.0.0.1", 0))
    env["AISTATE_TEST_PORT"] = str(sock.getsockname()[1])
results = []
booted = []
devices = {}
phases = ["running", "awaiting_approval", "waiting_reply", "running", "completed"]


def check(name, fn):
    started = time.monotonic()
    print("Running", name, flush=True)
    try:
        detail = fn() or ""
        passed = True
    except Exception as error:
        detail, passed = str(error), False
    results.append(dict(name=name, passed=passed, detail=detail, seconds=round(time.monotonic()-started, 1)))
    print("PASS" if passed else "FAIL", name, detail, flush=True)
    return passed


def run(log, args, timeout=400):
    path = out / (log + ".log")
    with path.open("w") as stream:
        proc = subprocess.Popen(args, env=env, stdout=stream, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            code = proc.wait(timeout=timeout)
        except BaseException:
            os.killpg(proc.pid, signal.SIGTERM)
            proc.wait(timeout=15)
            raise
    if code:
        raise RuntimeError(f"exit {code} · [{path.name}]({path.name})")
    return f"[{path.name}]({path.name})"


def sim(*args):
    return subprocess.check_output(["xcrun", "simctl", *args], env=env, text=True, timeout=180).strip()


def prepare():
    pairs = json.loads(sim("list", "pairs", "-j"))["pairs"]
    available = json.loads(sim("list", "devices", "available", "-j"))["devices"]
    platforms = {d["udid"]: runtime.split(".")[-1] for runtime, items in available.items() for d in items}
    # Only operate on dedicated AIState pairs. Prefer the previously verified 26.2 pair.
    names = [("AIState WC 26 Phone", "AIState WC 26 Watch"), ("AIState QA iPhone", "AIState QA Watch")]
    for phone, watch in names:
        for pair in pairs.values():
            if pair["phone"]["name"] != phone or pair["watch"]["name"] != watch:
                continue
            if not all(pair[k]["udid"] in platforms for k in ("phone", "watch")):
                continue
            for k in ("phone", "watch"):
                d = pair[k]
                devices[k] = d["udid"]
                if d["state"] == "Shutdown":
                    sim("boot", d["udid"])
                    booted.append(d["udid"])
            for udid in devices.values():
                sim("bootstatus", udid)
            return " / ".join(platforms[udid] for udid in devices.values())
    raise RuntimeError("未找到可用的 AIState 专用模拟器对，请按 README 创建并配对")


def require(condition, detail):
    if not condition:
        raise RuntimeError(detail)


def read(name):
    return (out / (name + ".log")).read_text(errors="replace")


def watch_check():
    phone, watch = read(devices["phone"]), read(devices["watch"])
    require("SimulatorWatchLink" not in phone + watch, "检测到模拟器直连")
    receipts = set(re.findall(r"Watch acknowledged snapshot (\d+)", phone))
    multi = set(re.findall(r"WC test applied (\d+) running count=2", watch))
    require(multi & receipts, "缺少手表双任务回执")
    expected = phases + ["running", "interrupted", "stale", "running", "empty", "running", "empty"]
    matched = []
    for seq, state in re.findall(r"WC test applied (\d+) (\w+)", watch):
        if expected and state == expected[0] and seq in receipts:
            matched.append(expected.pop(0))
    require(not expected, "缺少原生回执 " + str(expected))
    return " → ".join(matched)


def card_check():
    states = re.findall(r"QA state cards=([^ ]*) notices=", read(devices["phone"]))
    cards = [card.split(":") for card in states if card]
    require(cards and all(len(c) == 2 and c[0] == cards[0][0] for c in cards), "卡片缺失、重复或被替换")
    actual = []
    for _, phase in cards:
        if not actual or actual[-1] != phase:
            actual.append(phase)
    require(actual == phases + ["running"] and states[-1] == "", "实际卡片状态 " + str(actual))
    return "同一卡片 · " + " → ".join(actual) + " → 中断撤卡"


def notification_check():
    relay = read("relay")
    sent = re.findall(r"simctl push (waiting_reply|reply_resolved|completed) (\S+)", relay)
    require(sent == [(kind, "0") for kind in ("waiting_reply", "reply_resolved", "completed")],
            "模拟推送异常 " + str(sent))
    states = re.findall(r"QA state cards=\S* notices=([^\r\n]*)", read(devices["phone"]))
    events = []
    for value in states:
        if not events or value != events[-1]:
            events.append(value)
    require(re.search(r"QA state cards=\S+:running notices=$", read(devices["phone"]).split("notices=waiting_reply")[-1], re.M),
            "恢复运行后未观察到空通知中心")
    require(events == ["", "waiting_reply", "", "completed"], "通知中心实际记录 " + str(events))
    return "等待回复 → 自动清除 → 仅剩完成提醒"


def multi_check():
    query = "Check multitasking layout" if env["AISTATE_TEST_LANGUAGE"] == "en" else "检查多任务布局"
    messages = [json.loads(line) for line in read("relay").splitlines() if line.startswith('{"event":"snapshot.accepted"')]
    require(messages and messages[0]["running"] == 2, "缺少双任务快照")
    require(query not in (out / "relay.json").read_text(), "中继保存了明文请求")
    require(query in read("ui") and "testPairedSessionOpensAndClearsApproval]' passed" in read("ui"),
            "双任务界面断言或后续配对流程失败")
    require(not any(query in read(name) for name in ("relay", "simulator")), "预览出现在中继日志")
    return "Codex + WorkBuddy · 加密预览"


def usage_check():
    days = json.loads((out / "relay.json.usage").read_text())["days"].values()
    launched = {uid for row in days for uid, mask in row.get("launches", {}).items() if mask & 2}
    paired = {uid for row in days for uid in row.get("paired", {})}
    active = {uid for row in days for uid in row["users"]}
    require(len(launched) == 1 and launched == paired == active, "手机启动、配对和日活身份未合并")
    totals = [sum(row["ms"][platform] for row in days) for platform in ("iphone", "watch")]
    require(min(totals) > 0, "缺少手机或手表前台时长")
    require(sum(sum(row["time"].values()) for row in days) == sum(totals), "配对用户时长与分端合计不符")
    return f"1 位配对用户 · iPhone {totals[0]/1000:.1f} 秒 · Watch {totals[1]/1000:.1f} 秒"


def screenshots():
    for n in range(1, 8):
        for device in ("phone", "watch"):
            file = out / f"{n}-{device}.png"
            require(file.read_bytes()[:8] == b"\x89PNG\r\n\x1a\n", file.name)
    return "14 张 PNG"


def report():
    ok = bool(results) and all(item["passed"] for item in results)
    (out / "results.json").write_text(json.dumps(dict(passed=ok, language=env["AISTATE_TEST_LANGUAGE"], devices=devices, checks=results),
                                                 ensure_ascii=False, indent=2))
    lines = ["# AIState 模拟器回归 · " + env["AISTATE_TEST_LANGUAGE"], "", f"{sum(x['passed'] for x in results)} / {len(results)} 项通过",
             "", "| 检查 | 结果 | 秒 | 证据 |", "|---|---|---:|---|"]
    for item in results:
        status = "通过" if item["passed"] else "失败"
        lines.append(f"| {item['name']} | {status} | {item['seconds']} | {item['detail']} |")
    lines += ["", "工具事件使用隔离样例。通知由本地中继通过 simctl 注入。真实 APNs、锁屏调度和手表佩戴分发留给真机验收。",
              "", "[XCTest 结果](Results.xcresult) · [界面日志](ui.log) · [本地中继](relay.log)", ""]
    for n, phase in enumerate(phases + ["running + interrupted", "interrupted"], 1):
        lines.append(f"### {n} · {phase}\n")
        for name in ("phone", "watch"):
            if (out / f"{n}-{name}.png").exists():
                lines.append(f'<img src="{n}-{name}.png" width="245" alt="{name} {phase}">')
        lines.append("")
    (out / "report.md").write_text("\n".join(lines))
    (BASE / "latest.txt").write_text(out.name + "\n")
    return ok


try:
    check("Rust", lambda: run("rust", ["cargo", "test", "--locked", "--workspace"]))
    check("Mac 构建", lambda: run("mac", ["bash", "scripts/build-macos.sh", "--build-only"]))
    check("Hook 接入与恢复", lambda: run("hooks", ["bash", "scripts/e2e.sh"]))
    check("三工具采集与隐私", lambda: run("desktop", [sys.executable, "scripts/test-desktop.py"]))
    check("中继、加密同步与通知策略", lambda: run("sync", ["bash", "scripts/test-sync.sh"]))
    if check("模拟器配对", prepare):
        # Bash reads scripts incrementally. Freeze the runner so edits during development
        # cannot change an in-flight simulator session.
        runner = Path("scripts/daily-ui.sh")
        check("iPhone 与 Watch 构建及 XCTest", lambda: run("simulator",
              ["bash", "-c", runner.read_text(), str(runner), devices["phone"], devices["watch"], str(out)], 600))
        check("并行任务", multi_check)
        check("原生 WatchConnectivity", watch_check)
        check("ActivityKit 复用", card_check)
        check("通知中心", notification_check)
        check("匿名身份与前台时长", usage_check)
        check("两端截图", screenshots)
finally:
    if (out / "prefix").exists():
        prefix = (out / "prefix").read_text().strip()
        if re.fullmatch(r"com\.aistate\.dailyqa\.run[A-F0-9]{32}", prefix):
            for role, suffix in (("watch", ".phone.watchkitapp"), ("phone", ".phone")):
                try:
                    sim("uninstall", devices[role], prefix + suffix)
                except subprocess.CalledProcessError:
                    print("QA app already removed or unavailable:", role)
    for udid in reversed(booted):
        check("关闭 " + udid[:8], lambda u=udid: sim("shutdown", u))
    success = report()
sys.exit(0 if success else 1)
