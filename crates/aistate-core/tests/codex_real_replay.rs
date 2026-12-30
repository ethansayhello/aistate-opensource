//! 使用合成标识和固定时间间隔回放 Codex 桌面版的事件顺序。
//!
//! 包含：无工具调用的任务、在电脑上允许删除文件、AI 用 request_user_input_async 异步提问。

use aistate_core::event::HookRecord;
use aistate_core::state::{Change, CloseReason, NoticeKind, SessionState, Tracker};
use aistate_core::summary::ActionType;

fn records() -> Vec<HookRecord> {
    include_str!("fixtures/codex_desktop_real.jsonl")
        .lines()
        .map(|l| HookRecord::from_line(l).expect("样例行可解析"))
        .collect()
}

#[test]
fn approval_allowed_on_desktop_then_withdrawn() {
    let recs = records();
    let mut t = Tracker::default();
    let mut opened = None;
    let mut closed = None;
    let mut completed_after_close = false;
    for r in &recs {
        for c in t.apply(r) {
            match c {
                Change::ApprovalOpened { ref key, .. } => {
                    let s = t.get(key).unwrap();
                    assert_eq!(s.state, SessionState::AwaitingApproval);
                    let v = s.pending.as_ref().unwrap().view.as_ref().unwrap();
                    assert_eq!(v.action, ActionType::DeleteFiles);
                    assert_eq!(v.files, vec!["~/aistate-test.txt"]);
                    assert!(v.destructive);
                    opened = Some(r.ts);
                }
                Change::ApprovalClosed { reason, .. } => {
                    assert_eq!(reason, CloseReason::HandledOnDesktop);
                    assert_eq!(r.event, "PostToolUse", "允许后由工具执行完成事件撤回");
                    closed = Some(r.ts);
                }
                Change::Notice {
                    kind: NoticeKind::Completed { .. },
                    ..
                } if closed.is_some() => {
                    completed_after_close = true;
                }
                _ => {}
            }
        }
    }
    let (o, c) = (opened.expect("出现授权请求"), closed.expect("提醒被撤回"));
    assert!(c > o && c - o < 60_000);
    assert!(completed_after_close);
}

#[test]
fn async_question_waits_after_ack_and_expires_at_stop() {
    let mut t = Tracker::default();
    let mut waiting = None;
    let mut verified = false;
    for r in records() {
        let key = (r.instance_id.clone(), r.session_id.clone());
        t.apply(&r);
        if r.tool_name.as_deref() == Some("request_user_input_async") && r.event == "PostToolUse" {
            assert_eq!(t.get(&key).unwrap().state, SessionState::WaitingReply);
            waiting = Some(key);
        } else if r.event == "Stop" && waiting.as_ref() == Some(&key) {
            let session = t.get(&key).unwrap();
            assert_eq!(session.state, SessionState::Completed);
            assert_eq!(session.completed_at, Some(r.ts));
            assert!(!session.question_pending);
            waiting = None;
            verified = true;
        }
    }
    assert!(verified && waiting.is_none());
}

/// 真实授权请求输入的字段结构（M0 原始样例，已替换为演示值）：
/// 没有 tool_use_id；tool_input 带 description（请求说明）和 sandbox_permissions。
#[test]
fn raw_permission_request_projection() {
    use aistate_core::adapters::{ProjectOptions, ToolKind};
    let input: serde_json::Value =
        serde_json::from_str(include_str!("fixtures/codex_permission_request_raw.json")).unwrap();
    let rec = ToolKind::Codex
        .project(
            "PermissionRequest",
            &input,
            "inst",
            1,
            &ProjectOptions::default(),
        )
        .unwrap();
    assert!(rec.call_id.is_none(), "Codex 的授权请求不带调用编号");
    assert_eq!(rec.cwd_name.as_deref(), Some("aistate"));
    let a = rec.approval.as_ref().unwrap();
    assert_eq!(a.action, ActionType::Network);
    assert_eq!(
        a.reason.as_deref(),
        Some("是否允许使用网络访问示例网站以获取页面标题？")
    );
    let line = rec.to_line();
    for secret in [
        "transcript_path",
        "rollout-demo",
        "demo-model",
        "/Users/demo",
    ] {
        assert!(!line.contains(secret), "队列中不应出现 {secret}");
    }
}

/// 在电脑上点“拒绝”后，Codex 不发 PostToolUse，下一条是 Stop（M0 实测）：提醒应在 Stop 时撤回。
#[test]
fn approval_denied_then_stop_withdraws() {
    let lines = [
        r#"{"v":1,"ts":1000,"source":"codex","instance_id":"i","event":"UserPromptSubmit","session_id":"s","turn_id":"t"}"#,
        r#"{"v":1,"ts":2000,"source":"codex","instance_id":"i","event":"PreToolUse","session_id":"s","turn_id":"t","tool_name":"Bash","call_id":"exec-1"}"#,
        r#"{"v":1,"ts":2050,"source":"codex","instance_id":"i","event":"PostToolUse","session_id":"s","turn_id":"t","tool_name":"Bash","call_id":"exec-1"}"#,
        r#"{"v":1,"ts":4000,"source":"codex","instance_id":"i","event":"PreToolUse","session_id":"s","turn_id":"t","tool_name":"Bash","call_id":"exec-2"}"#,
        r#"{"v":1,"ts":4050,"source":"codex","instance_id":"i","event":"PermissionRequest","session_id":"s","turn_id":"t","tool_name":"Bash","approval":{"action":"network","summary":"curl -L -s https://example.org","file_count":0,"destructive":false}}"#,
        r#"{"v":1,"ts":16800,"source":"codex","instance_id":"i","event":"Stop","session_id":"s","turn_id":"t"}"#,
    ];
    let mut t = Tracker::default();
    let mut closed_by = None;
    for l in lines {
        let r = HookRecord::from_line(l).unwrap();
        for c in t.apply(&r) {
            if let Change::ApprovalClosed { reason, .. } = c {
                assert_eq!(reason, CloseReason::HandledOnDesktop);
                closed_by = Some(r.event.clone());
            }
        }
    }
    assert_eq!(closed_by.as_deref(), Some("Stop"));
    assert_eq!(t.summary().approvals, 0);
}

#[test]
fn every_turn_is_closed() {
    let mut t = Tracker::default();
    for r in records() {
        t.apply(&r);
    }
    let sum = t.summary();
    assert_eq!(sum.running, 0);
    assert_eq!(sum.approvals, 0);
}
