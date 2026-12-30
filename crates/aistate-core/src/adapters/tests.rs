use super::*;
use crate::summary::ActionType;
use serde_json::json;

fn opts() -> ProjectOptions {
    ProjectOptions::default()
}

#[test]
fn parse_and_ids() {
    assert_eq!(ToolKind::parse("Codex"), Some(ToolKind::Codex));
    assert_eq!(ToolKind::parse("workbuddy"), Some(ToolKind::WorkBuddy));
    assert_eq!(ToolKind::parse("cursor"), None);
    for k in ToolKind::ALL {
        assert_eq!(ToolKind::parse(k.id()), Some(k));
        assert!(k
            .spec()
            .events
            .iter()
            .any(|e| e.name == "PermissionRequest"));
        assert!(k.spec().has_step(StepId::Enable) && k.spec().has_step(StepId::FirstEvent));
    }
}

#[test]
fn codex_permission_request_has_summary_but_no_raw_input() {
    let input = json!({
        "session_id": "s1", "turn_id": "t1", "cwd": "/Users/x/proj/aistate",
        "hook_event_name": "PermissionRequest", "model": "gpt", "permission_mode": "default",
        "tool_name": "Bash", "tool_use_id": "call_1",
        "tool_input": {"command": "rm -rf build/out secret.txt", "description": "clean"}
    });
    let rec = ToolKind::Codex
        .project("PermissionRequest", &input, "inst_1", 1000, &opts())
        .unwrap();
    assert_eq!(rec.session_id, "s1");
    assert_eq!(rec.cwd_name.as_deref(), Some("aistate"));
    assert_eq!(rec.call_id.as_deref(), Some("call_1"));
    assert!(rec.tool_key.as_deref().unwrap().starts_with("sha256:"));
    let a = rec.approval.as_ref().unwrap();
    assert_eq!(a.action, ActionType::DeleteFiles);
    assert_eq!(a.files, vec!["build/out", "secret.txt"]);
    // 请求说明作为提醒内容保留（受摘要开关控制）；队列中不出现模型名、完整工作目录
    assert_eq!(a.reason.as_deref(), Some("clean"));
    let line = rec.to_line();
    assert!(!line.contains("gpt") && !line.contains("/Users/x"));
    assert_eq!(ToolKind::Codex.normalize(&rec), StdKind::ApprovalRequested);
}

#[test]
fn codex_rejects_mismatched_or_missing_session() {
    let wrong = json!({"session_id": "s", "hook_event_name": "Stop"});
    assert!(ToolKind::Codex
        .project("PreToolUse", &wrong, "i", 0, &opts())
        .is_none());
    let none = json!({"hook_event_name": "Stop"});
    assert!(ToolKind::Codex
        .project("Stop", &none, "i", 0, &opts())
        .is_none());
    let unknown_event = json!({"session_id": "s"});
    assert!(ToolKind::Codex
        .project("Notification", &unknown_event, "i", 0, &opts())
        .is_none());
}

#[test]
fn codex_question_tool_is_waiting_reply() {
    let input = json!({"session_id": "s", "hook_event_name": "PreToolUse", "tool_name": "request_user_input", "tool_input": {}});
    let rec = ToolKind::Codex
        .project("PreToolUse", &input, "i", 0, &opts())
        .unwrap();
    assert_eq!(ToolKind::Codex.normalize(&rec), StdKind::WaitingReply);
}

#[test]
fn codex_stop_reasons() {
    let mk = |reason: Option<&str>| {
        let mut input = json!({"session_id": "s", "hook_event_name": "Stop"});
        if let Some(r) = reason {
            input["final_stop_reason"] = json!(r);
        }
        ToolKind::Codex.normalize(
            &ToolKind::Codex
                .project("Stop", &input, "i", 0, &opts())
                .unwrap(),
        )
    };
    assert_eq!(mk(None), StdKind::TurnCompleted);
    assert_eq!(mk(Some("error")), StdKind::TurnFailed);
    assert_eq!(mk(Some("interrupted")), StdKind::Interrupted);
    assert_eq!(mk(Some("whatever")), StdKind::TurnCompleted);
}

#[test]
fn codebuddy_skips_subagents_and_detects_variant() {
    let sub = json!({"session_id": "s", "hook_event_name": "PreToolUse", "tool_name": "Bash", "agent_id": "a1"});
    assert!(ToolKind::CodeBuddy
        .project("PreToolUse", &sub, "i", 0, &opts())
        .is_none());

    let ide = json!({"session_id": "s", "hook_event_name": "PreToolUse", "tool_name": "execute_command",
        "tool_input": {"command": "npm install", "requires_approval": false}});
    let rec = ToolKind::CodeBuddy
        .project("PreToolUse", &ide, "i", 0, &opts())
        .unwrap();
    assert_eq!(rec.source_variant.as_deref(), Some("ide"));

    let cli = json!({"session_id": "s", "hook_event_name": "PreToolUse", "tool_name": "Bash"});
    let rec = ToolKind::CodeBuddy
        .project("PreToolUse", &cli, "i", 0, &opts())
        .unwrap();
    assert_eq!(rec.source_variant.as_deref(), Some("cli"));
}

#[test]
fn workbuddy_ask_user_notification_is_not_approval() {
    let n = json!({"session_id": "s", "hook_event_name": "Notification", "notification_type": "permission_prompt",
        "message": "WorkBuddy needs your permission to use AskUserQuestion"});
    let rec = ToolKind::WorkBuddy
        .project("Notification", &n, "i", 0, &opts())
        .unwrap();
    assert_eq!(rec.hint.as_deref(), Some("ask_user"));
    assert_eq!(rec.tool_name.as_deref(), Some("AskUserQuestion"));
    assert!(!rec.to_line().contains("needs your permission"));
    assert_eq!(ToolKind::WorkBuddy.normalize(&rec), StdKind::WaitingReply);

    let p = json!({"session_id": "s", "hook_event_name": "Notification", "notification_type": "permission_prompt",
        "message": "WorkBuddy needs your permission to use Bash"});
    let rec = ToolKind::WorkBuddy
        .project("Notification", &p, "i", 0, &opts())
        .unwrap();
    assert_eq!(rec.tool_name.as_deref(), Some("Bash"));
    assert_eq!(
        ToolKind::WorkBuddy.normalize(&rec),
        StdKind::ApprovalRequested
    );

    let idle = json!({"session_id": "s", "hook_event_name": "Notification", "notification_type": "idle_prompt"});
    let rec = ToolKind::WorkBuddy
        .project("Notification", &idle, "i", 0, &opts())
        .unwrap();
    assert_eq!(ToolKind::WorkBuddy.normalize(&rec), StdKind::IdleReminder);
}

#[test]
fn claude_like_failures_and_final_stop() {
    let f =
        json!({"session_id": "s", "hook_event_name": "PostToolUseFailure", "tool_name": "Bash"});
    let rec = ToolKind::WorkBuddy
        .project("PostToolUseFailure", &f, "i", 0, &opts())
        .unwrap();
    assert_eq!(
        ToolKind::WorkBuddy.normalize(&rec),
        StdKind::ToolFinished { ok: false }
    );

    let r = json!({"session_id": "s", "hook_event_name": "PostToolUse", "tool_name": "Bash",
        "tool_response": {"success": false}});
    let rec = ToolKind::CodeBuddy
        .project("PostToolUse", &r, "i", 0, &opts())
        .unwrap();
    assert_eq!(rec.tool_outcome.as_deref(), Some("failed"));

    let fs = json!({"session_id": "s", "hook_event_name": "FinalStop"});
    let rec = ToolKind::WorkBuddy
        .project("FinalStop", &fs, "i", 0, &opts())
        .unwrap();
    assert_eq!(ToolKind::WorkBuddy.normalize(&rec), StdKind::TurnCompleted);
}

#[test]
fn summary_flag_respected() {
    let input = json!({"session_id": "s", "hook_event_name": "PermissionRequest", "tool_name": "Bash",
        "tool_input": {"command": "rm -rf x"}});
    let rec = ToolKind::CodeBuddy
        .project(
            "PermissionRequest",
            &input,
            "i",
            0,
            &ProjectOptions {
                with_summary: false,
            },
        )
        .unwrap();
    let a = rec.approval.unwrap();
    assert_eq!(a.action, ActionType::DeleteFiles);
    assert!(a.summary.is_none() && a.files.is_empty());
}

#[test]
fn codex_background_classification_preserves_user_projects_and_path_privacy() {
    let home = std::env::var_os("CODEX_HOME")
        .map(std::path::PathBuf::from)
        .filter(|path| path.is_absolute())
        .unwrap_or_else(|| crate::paths::home_dir().unwrap().join(".codex"));
    for (path, variant) in [
        (home.join("memories"), Some("internal")),
        (home.join("memories/run"), Some("internal")),
        (home.join("memories-project"), None),
        (home.join("projects/memories"), Some("workspace")),
    ] {
        let input = json!({"session_id":"s","cwd":path});
        let event = ToolKind::Codex
            .project("SessionStart", &input, "i", 1, &opts())
            .unwrap();
        assert_eq!(event.source_variant.as_deref(), variant);
        assert!(!event.to_line().contains(path.to_str().unwrap()));
    }
}
