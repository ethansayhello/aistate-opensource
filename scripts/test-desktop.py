"""Exercise the menu-bar app's Rust bridge with disposable tool configurations."""

import json
import os
from pathlib import Path
import queue
import subprocess
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parent.parent
CLI = ROOT / "target" / "release" / "aistate"


def exercise(root):
    home = root / "工具配置"
    home.mkdir()
    default = home / ".codex"
    default.mkdir()
    (default / "config.toml").touch()
    settings = default / "hooks.json"
    original = {"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "existing-hook"}]}]}}
    settings.write_text(json.dumps(original))
    state = root / "state"
    env = dict(os.environ, AISTATE_HOME=str(state), HOME=str(home), CODEX_HOME=str(default))

    def cli(*args, success=True, language="zh"):
        result = subprocess.run([CLI, *args], env={**env, "AISTATE_UI_LANGUAGE": language}, text=True, capture_output=True, check=False)
        assert (result.returncode == 0) == success, (args, result)
        return result.stdout if success else result.stderr

    def snapshot():
        return json.loads(cli("desktop", "snapshot"))

    def instance():
        return snapshot()["instances"][0]

    def emit(event, **fields):
        data = {"hook_event_name": event, "session_id": "test", "cwd": "/test/project", **fields}
        result = subprocess.run(
            [state / "bin" / "aistate-hook", "codex", event, "--instance", instance_id],
            env=env, input=json.dumps(data), text=True, capture_output=True, check=True,
        )
        assert not result.stdout, result.stdout

    assert snapshot()["instances"] == []
    for tool in ("codex", "codebuddy", "workbuddy"):
        diagnosis = json.loads(cli("desktop", "diagnose", tool))
        assert diagnosis == {"hook": True, "queued": True, "aggregated": True}, (tool, diagnosis)
    assert not (state / "spool").exists(), "Diagnostic must not affect real verification"
    assert snapshot()["stale_after_minutes"] == 30
    cli("desktop", "set-stale-after", "0", success=False)
    assert next(tool for tool in snapshot()["tools"] if tool["id"] == "codex")["has_signature"]
    assert "不存在" in cli("desktop", "validate", "codex", f"--dir={root / 'missing'}", success=False)
    empty = root / "no-signature"
    empty.mkdir()
    assert json.loads(cli("desktop", "validate", "codex", f"--dir={empty}"))["requires_confirmation"]
    assert "确认目录" in cli("add", "codex", f"--dir={empty}", success=False)

    instance_id = json.loads(cli("add", "codex", "--json"))["id"]
    assert instance()["status"] == "awaiting_confirm"
    assert instance()["restore_backup"]
    alias = root / "link"
    alias.symlink_to(default, target_is_directory=True)
    assert "已经添加过" in cli("desktop", "validate", "codex", f"--dir={alias}", success=False)
    # Keep user paths intact while translating every diagnostic around them.
    def validate_en(folder):
        return cli("desktop", "validate", "codex", f"--dir={folder}", language="en", success=False)

    duplicate = validate_en(alias)
    assert "already in use" in duplicate and instance_id in duplicate and str(default.resolve()) in duplicate, duplicate
    assert "Folder not found" in validate_en(root / "missing")
    assert "Not a folder" in validate_en(settings)
    assert "absolute path" in validate_en("relative")
    for tool in ("codex", "codebuddy", "workbuddy"):
        report = json.loads(cli("desktop", "validate", tool, f"--dir={empty}", language="en"))
        assert report["requires_confirmation"] and "Expected files" in report["warnings"][0]
        assert all(w.isascii() for w in report["warnings"]), report
    cli("rename", instance_id, "--", "- 工作")
    assert instance()["name"] == "- 工作"

    monitor = subprocess.Popen(
        [CLI, "desktop", "monitor", "--parent-stdin"], env=env, text=True,
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    messages = queue.Queue()

    def read_updates():
        for line in monitor.stdout:
            messages.put(json.loads(line))

    def wait_until(predicate):
        import time
        deadline = time.monotonic() + 5
        while True:
            data = messages.get(timeout=max(0, deadline - time.monotonic()))
            if predicate(data):
                return data

    threading.Thread(target=read_updates, daemon=True).start()
    try:
        wait_until(lambda d: d["instances"][0]["status"] == "awaiting_confirm")
        cli("desktop", "set-stale-after", "5")
        wait_until(lambda d: d["stale_after_minutes"] == 5)
        emit("UserPromptSubmit", prompt="private prompt")
        wait_until(lambda d: any(s["state"] == "running" for s in d["sessions"]))
        emit("PermissionRequest", tool_name="Bash", tool_input={"command": "rm sample.txt"})
        needs_confirmation = lambda d: any(s["state"] == "awaiting_approval" for s in d["sessions"])
        approval = wait_until(needs_confirmation)["sessions"][0]["approval"]
        assert approval["files"] == ["sample.txt"], approval
        cli("summary", "off")
        hidden = wait_until(lambda d: needs_confirmation(d) and not d["summary_enabled"])
        assert hidden["sessions"][0]["approval"]["files"] == []
        assert hidden["sessions"][0]["approval"]["summary"] is None
        assert "private prompt" not in json.dumps(hidden)
        emit("Interrupt")
        interrupted = wait_until(lambda d: any(s["state"] == "interrupted" for s in d["sessions"]))
        assert interrupted["sessions"][0]["label"] == "已中断"
        assert not interrupted["sessions"][0]["approval"]
        emit("UserPromptSubmit", prompt="resume")
        wait_until(lambda d: any(s["state"] == "running" for s in d["sessions"]))
        emit("Stop")
        wait_until(lambda d: any(s["state"] == "completed" for s in d["sessions"]))
        assert instance()["status"] == "verified"

        cli("off", instance_id)
        wait_until(lambda d: not d["sessions"] and not d["instances"][0]["enabled"])
        cli("on", instance_id)
        wait_until(lambda d: d["sessions"] and d["instances"][0]["enabled"])

        moved = root / "新工具 配置"
        moved.mkdir()
        (moved / "config.toml").touch()
        new_settings = moved / "hooks.json"
        new_settings.write_text("{")
        cli("move", instance_id, f"--dir={moved}", success=False)
        failure = cli("move", instance_id, f"--dir={moved}", success=False, language="en")
        assert "Invalid JSON" in failure and "No changes made" in failure, failure
        assert instance()["status"] == "verified"
        assert instance_id in settings.read_text()
        assert new_settings.read_text() == "{"

        new_settings.write_text('{"custom": true}')
        cli("move", instance_id, f"--dir={moved}")
        current = wait_until(lambda d: d["instances"][0]["resolved_path"] == str(moved))
        assert current["sessions"] == []
        assert current["instances"][0]["status"] == "awaiting_confirm"
        assert json.loads(settings.read_text()) == original
        new_settings.write_text('{"custom": true}')
        wait_until(lambda d: d["instances"][0]["status"] == "hook_missing")
        cli("reinstall", instance_id)
        wait_until(lambda d: d["instances"][0]["status"] == "awaiting_confirm")
        cli("remove", instance_id, "--restore-backup")
        wait_until(lambda d: not d["instances"] and not d["sessions"])
        assert new_settings.read_text() == '{"custom": true}'
    finally:
        monitor.stdin.close()
        try:
            monitor.wait(timeout=3)
        except subprocess.TimeoutExpired:
            monitor.kill()
            monitor.wait()
            raise
        assert monitor.returncode == 0, monitor.stderr.read()


if __name__ == "__main__":
    if not CLI.is_file():
        sys.exit("Build the release binaries before running this test.")
    with tempfile.TemporaryDirectory(prefix="aistate-desktop-", dir=ROOT / "target") as work:
        exercise(Path(work).resolve())
    print("Desktop bridge flow passed")
