//! 采集程序集成测试：在临时目录中运行编译好的 aistate-hook，不接触真实配置。

use serde_json::{json, Value};
use std::io::Write;
use std::path::Path;
use std::process::{Command, Output, Stdio};
use std::time::Instant;

fn run_hook(home: &Path, args: &[&str], stdin: &str) -> Output {
    let mut child = Command::new(env!("CARGO_BIN_EXE_aistate-hook"))
        .args(args)
        .env("AISTATE_HOME", home)
        .env("CODEX_HOME", home)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(stdin.as_bytes())
        .unwrap();
    child.wait_with_output().unwrap()
}

fn spool_lines(home: &Path, instance: &str) -> Vec<Value> {
    let p = home.join("spool").join(instance).join("events.spool");
    std::fs::read_to_string(p)
        .unwrap_or_default()
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect()
}

#[test]
fn codex_permission_request_is_recorded_silently() {
    let home = tempfile::tempdir().unwrap();
    let input = json!({
        "session_id": "sess-1", "turn_id": "t-1", "cwd": "/Users/u/work/aistate",
        "hook_event_name": "PermissionRequest", "model": "gpt-5", "permission_mode": "default",
        "tool_name": "apply_patch", "tool_use_id": "call-9",
        "tool_input": {"command": "*** Begin Patch\n*** Delete File: src/old/a.ts\n*** Delete File: src/old/b.ts\n*** Delete File: src/old/c.ts\n*** End Patch"}
    });
    let out = run_hook(
        home.path(),
        &["codex", "PermissionRequest", "--instance", "inst_codex_t1"],
        &input.to_string(),
    );
    assert!(out.status.success());
    assert!(out.stdout.is_empty(), "一期不输出任何决定");
    assert!(out.stderr.is_empty());

    let lines = spool_lines(home.path(), "inst_codex_t1");
    assert_eq!(lines.len(), 1);
    let rec = &lines[0];
    assert_eq!(rec["event"], "PermissionRequest");
    assert_eq!(rec["cwd_name"], "aistate");
    assert_eq!(rec["approval"]["action"], "delete_files");
    assert_eq!(rec["approval"]["file_count"], 3);
    assert_eq!(rec["approval"]["destructive"], true);
    let raw = rec.to_string();
    assert!(
        !raw.contains("gpt-5") && !raw.contains("/Users/u"),
        "不保存模型名和完整路径"
    );
}

#[test]
fn workbuddy_prints_empty_object_and_codebuddy_prints_nothing() {
    let home = tempfile::tempdir().unwrap();
    let wb = run_hook(
        home.path(),
        &["workbuddy", "Stop", "--instance", "w1"],
        r#"{"session_id":"s","hook_event_name":"Stop"}"#,
    );
    assert_eq!(String::from_utf8_lossy(&wb.stdout), "{}\n");
    let cb = run_hook(
        home.path(),
        &["codebuddy", "Stop", "--instance", "c1"],
        r#"{"session_id":"s","hook_event_name":"Stop"}"#,
    );
    assert!(cb.stdout.is_empty());
    assert_eq!(spool_lines(home.path(), "w1").len(), 1);
    assert_eq!(spool_lines(home.path(), "c1").len(), 1);
}

#[test]
fn off_flag_skips_recording() {
    let home = tempfile::tempdir().unwrap();
    let off = home.path().join("run/off/i1");
    std::fs::create_dir_all(off.parent().unwrap()).unwrap();
    std::fs::write(&off, "").unwrap();
    let out = run_hook(
        home.path(),
        &["codex", "Stop", "--instance", "i1"],
        r#"{"session_id":"s"}"#,
    );
    assert!(out.status.success());
    assert!(spool_lines(home.path(), "i1").is_empty());
}

#[test]
fn bad_input_never_fails() {
    let home = tempfile::tempdir().unwrap();
    for (args, stdin) in [
        (vec!["codex", "Stop", "--instance", "i1"], "not json"),
        (vec!["codex", "Stop", "--instance", "i1"], ""),
        (vec!["codex", "Stop", "--instance", "i1"], "[1,2]"),
        (vec!["unknown-tool", "Stop", "--instance", "i1"], "{}"),
        (vec!["codex"], "{}"),
        (
            vec!["codex", "Stop", "--instance", "../../etc"],
            r#"{"session_id":"s"}"#,
        ),
    ] {
        let out = run_hook(home.path(), &args, stdin);
        assert!(out.status.success(), "{args:?}");
        assert!(out.stderr.is_empty(), "{args:?}");
    }
    assert!(!home.path().join("etc").exists());
    assert!(spool_lines(home.path(), "i1").is_empty());
}

#[test]
fn bom_prefixed_input_is_accepted() {
    let home = tempfile::tempdir().unwrap();
    let out = run_hook(
        home.path(),
        &["codex", "SessionStart", "--instance", "i1"],
        "\u{feff}{\"session_id\":\"s\",\"hook_event_name\":\"SessionStart\"}",
    );
    assert!(out.status.success());
    assert_eq!(spool_lines(home.path(), "i1").len(), 1);
}

#[test]
fn no_summary_flag_drops_command_text() {
    let home = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(home.path().join("run")).unwrap();
    std::fs::write(home.path().join("run/no-summary"), "").unwrap();
    let input = json!({"session_id": "s", "hook_event_name": "PermissionRequest", "tool_name": "Bash",
        "tool_input": {"command": "rm -rf secret-dir"}});
    run_hook(
        home.path(),
        &["codebuddy", "PermissionRequest", "--instance", "c1"],
        &input.to_string(),
    );
    let rec = &spool_lines(home.path(), "c1")[0];
    assert_eq!(rec["approval"]["action"], "delete_files");
    assert!(!rec.to_string().contains("secret-dir"));
}

#[test]
fn capture_flag_records_raw_input() {
    let home = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(home.path().join("run/capture")).unwrap();
    std::fs::write(home.path().join("run/capture/i1"), "").unwrap();
    run_hook(
        home.path(),
        &["codex", "UserPromptSubmit", "--instance", "i1"],
        r#"{"session_id":"s","hook_event_name":"UserPromptSubmit","prompt":"hello"}"#,
    );
    let raw = std::fs::read_to_string(home.path().join("capture/i1/raw.jsonl")).unwrap();
    assert!(raw.contains("\"prompt\":\"hello\""));
    // 队列中仍然不含提示词
    assert!(!spool_lines(home.path(), "i1")[0]
        .to_string()
        .contains("hello"));
}

#[test]
fn hook_is_fast() {
    let home = tempfile::tempdir().unwrap();
    let input = json!({"session_id": "s", "hook_event_name": "PreToolUse", "tool_name": "Bash",
        "tool_input": {"command": "ls"}})
    .to_string();
    let mut times = Vec::new();
    for _ in 0..30 {
        let t = Instant::now();
        run_hook(
            home.path(),
            &["codex", "PreToolUse", "--instance", "perf"],
            &input,
        );
        times.push(t.elapsed().as_millis());
    }
    times.sort();
    let p95 = times[(times.len() * 95 / 100).min(times.len() - 1)];
    eprintln!("aistate-hook 耗时 P95 = {p95} ms（调试构建）");
    assert!(p95 < 200, "调试构建下 P95 = {p95} ms");
    assert_eq!(spool_lines(home.path(), "perf").len(), 30);
}

#[test]
fn only_current_codex_turn_can_mark_automatic_review() {
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join("sessions");
    std::fs::create_dir(&dir).unwrap();
    let file = dir.join("rollout-test-s1.jsonl");
    std::fs::write(&file, concat!(
        "{\"type\":\"turn_context\",\"payload\":{\"turn_id\":\"a\",\"approvals_reviewer\":\"auto_review\"}}\n",
        "{\"type\":\"turn_context\",\"payload\":{\"turn_id\":\"b\",\"approvals_reviewer\":\"user\"}}\n"
    )).unwrap();
    for turn in ["a", "b", "unknown"] {
        let input = json!({"hook_event_name":"PermissionRequest","session_id":"s1","turn_id":turn,
            "transcript_path":file,"permission_mode":"default","tool_name":"Bash",
            "tool_input":{"command":"echo ready > $d/phone.boot"}});
        let out = run_hook(
            home.path(),
            &["codex", "PermissionRequest", "--instance", "test"],
            &input.to_string(),
        );
        assert!(out.status.success() && out.stdout.is_empty() && out.stderr.is_empty());
        let records = spool_lines(home.path(), "test");
        let rec = records.last().unwrap();
        assert_eq!(rec["hint"] == "auto_review", turn == "a");
        assert_eq!(rec.get("approval").is_none(), turn == "a");
        assert!(rec.get("transcript_path").is_none());
    }
}

#[test]
fn segmented_codex_rollout_requires_matching_session_turn_and_review_mode() {
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join("sessions");
    std::fs::create_dir(&dir).unwrap();
    let segment = "12345678-1234-7890-8abc-0123456789ab";
    for (stem, turn, automatic) in [
        (format!("s1_{segment}"), "auto", true),
        (format!("s1_{segment}"), "human", false),
        (format!("s1_{segment}"), "unknown", false),
        (format!("s10_{segment}"), "auto", false),
        ("s1_unrelated".to_owned(), "auto", false),
    ] {
        let file = dir.join(format!("rollout-test-{stem}.jsonl"));
        std::fs::write(&file, concat!(
            "{\"type\":\"turn_context\",\"payload\":{\"turn_id\":\"auto\",\"approvals_reviewer\":\"auto_review\"}}\n",
            "{\"type\":\"turn_context\",\"payload\":{\"turn_id\":\"human\",\"approvals_reviewer\":\"user\"}}\n"
        )).unwrap();
        let input = json!({"session_id":"s1", "turn_id":turn, "transcript_path":file,
            "tool_name":"Bash", "tool_input":{"command":"echo test"}});
        let out = run_hook(
            home.path(),
            &["codex", "PermissionRequest", "--instance", "test"],
            &input.to_string(),
        );
        assert!(out.status.success());
        let records = spool_lines(home.path(), "test");
        let record = records.last().unwrap();
        assert_eq!(record["hint"] == "auto_review", automatic);
        assert_eq!(record.get("approval").is_none(), automatic);
    }
}
