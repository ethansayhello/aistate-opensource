//! 会话状态机（需求第 6 章、技术方案 5.6）。
//!
//! 一期规则：授权请求只作为提醒。会话处于“待授权”时，同一会话出现任何后续事件
//! （工具执行完成、下一次工具调用、任务结束、中断、会话结束等），就认为用户已在电脑上处理，
//! 撤回提醒（需求 6.2、I-22、W-13）。

use crate::adapters::{StdKind, ToolKind};
use crate::event::HookRecord;
use crate::summary::ApprovalView;
use crate::util::sha256_hex;
use std::collections::BTreeMap;

/// 运行中超过这个时长没有事件，标记为“可能已停止”（D-22）。
pub const DEFAULT_STALE_AFTER_MS: i64 = 30 * 60 * 1000;

/// 同一会话在这个时间内重复出现的授权请求视为同一次（如 PermissionRequest 与 permission_prompt 通知）。
const APPROVAL_DEDUP_MS: i64 = 10_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum SessionState {
    Idle,
    Running,
    AwaitingApproval,
    /// AI 在对话中提问，等待用户回复（界面显示“等待你的回复”）
    WaitingReply,
    Completed,
    Interrupted,
    Error,
    Stale,
    Ended,
}

impl SessionState {
    pub fn label_zh(self) -> &'static str {
        match self {
            SessionState::Idle => "空闲",
            SessionState::Interrupted => "已中断",
            SessionState::Running => "运行中",
            SessionState::AwaitingApproval => "待确认",
            SessionState::WaitingReply => "等待你的回复",
            SessionState::Completed => "已完成",
            SessionState::Error => "出错",
            SessionState::Stale => "可能已停止",
            SessionState::Ended => "已结束",
        }
    }

    /// 关注优先级：待确认 > 出错 > 等待回复 > 运行中 > 其他。
    pub fn attention(self) -> u8 {
        match self {
            SessionState::AwaitingApproval => 5,
            SessionState::Error => 4,
            SessionState::WaitingReply => 3,
            SessionState::Running => 2,
            SessionState::Stale => 1,
            _ => 0,
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct PendingApproval {
    pub request_id: String,
    pub since: i64,
    pub view: Option<ApprovalView>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Session {
    pub instance_id: String,
    pub session_id: String,
    pub source: String,
    pub source_variant: Option<String>,
    pub project: Option<String>,
    pub state: SessionState,
    pub first_seen: i64,
    // Only the prefix SessionStart -> UserPromptSubmit can be provisional.
    pub codex_start_only: bool,
    /// 本轮任务的开始时间（用于计算用时）。
    pub turn_started_at: Option<i64>,
    pub prompt_at: Option<i64>,
    pub prompt_turn_id: Option<String>,
    /// Preserve the original completion time even if SessionEnd arrives later.
    pub completed_at: Option<i64>,
    pub completed_duration_ms: Option<i64>,
    pub last_event_at: i64,
    pub tool_calls: u32,
    pub tool_failures: u32,
    pub last_tool: Option<String>,
    pub pending: Option<PendingApproval>,
    /// 异步提问只在本轮执行期间有效，收到用户输入或本轮终止时清除。
    pub question_pending: bool,
}

fn is_async_question(tool_name: Option<&str>) -> bool {
    tool_name
        .map(|t| t.to_ascii_lowercase().ends_with("_async"))
        .unwrap_or(false)
}

pub type SessionKey = (String, String);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CloseReason {
    /// 用户已在电脑上处理（之后出现了同一会话的新事件）
    HandledOnDesktop,
    Interrupted,
    SessionEnded,
}

#[derive(Debug, Clone, PartialEq)]
pub enum NoticeKind {
    Completed { duration_ms: Option<i64> },
    Failed,
    WaitingReply,
    Stale,
}

/// 状态机输出的变化，供推送和界面使用。
#[derive(Debug, Clone, PartialEq)]
pub enum Change {
    StateChanged {
        key: SessionKey,
        from: Option<SessionState>,
        to: SessionState,
    },
    ApprovalOpened {
        key: SessionKey,
        request_id: String,
    },
    ApprovalUpdated {
        key: SessionKey,
        request_id: String,
    },
    ApprovalClosed {
        key: SessionKey,
        request_id: String,
        reason: CloseReason,
    },
    Notice {
        key: SessionKey,
        kind: NoticeKind,
    },
}

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Summary {
    pub running: usize,
    pub approvals: usize,
    pub waiting_reply: usize,
    pub errors: usize,
    /// 最需关注的会话。
    pub focus: Option<SessionKey>,
}

#[derive(Debug, Clone)]
pub struct Tracker {
    sessions: BTreeMap<SessionKey, Session>,
    pub stale_after_ms: i64,
}

impl Default for Tracker {
    fn default() -> Self {
        Tracker {
            sessions: BTreeMap::new(),
            stale_after_ms: DEFAULT_STALE_AFTER_MS,
        }
    }
}

fn request_id(rec: &HookRecord) -> String {
    let seed = format!(
        "{}|{}|{}|{}",
        rec.instance_id,
        rec.session_id,
        rec.ts,
        rec.call_id.as_deref().unwrap_or("")
    );
    format!("apr_{}", &sha256_hex(seed.as_bytes())[..16])
}

impl Tracker {
    pub fn sessions(&self) -> impl Iterator<Item = &Session> {
        self.sessions.values()
    }

    pub fn get(&self, key: &SessionKey) -> Option<&Session> {
        self.sessions.get(key)
    }

    /// 移除某个实例的全部会话（关闭采集开关时，T-07）。返回被撤回的待确认请求。
    pub fn remove_instance(&mut self, instance_id: &str) -> Vec<Change> {
        let keys: Vec<SessionKey> = self
            .sessions
            .keys()
            .filter(|(i, _)| i == instance_id)
            .cloned()
            .collect();
        let mut changes = Vec::new();
        for key in keys {
            if let Some(s) = self.sessions.remove(&key) {
                if let Some(p) = s.pending {
                    changes.push(Change::ApprovalClosed {
                        key: key.clone(),
                        request_id: p.request_id,
                        reason: CloseReason::HandledOnDesktop,
                    });
                }
            }
        }
        changes
    }

    /// 处理一条事件。
    pub fn apply(&mut self, rec: &HookRecord) -> Vec<Change> {
        let Some(kind) = ToolKind::parse(&rec.source) else {
            return Vec::new();
        };
        let std = kind.normalize(rec);
        self.apply_std(rec, std)
    }

    pub fn apply_std(&mut self, rec: &HookRecord, std: StdKind) -> Vec<Change> {
        let mut changes = Vec::new();
        if std == StdKind::IdleReminder {
            return changes;
        }
        if std == StdKind::Ignored {
            if let Some(s) = self
                .sessions
                .get_mut(&(rec.instance_id.clone(), rec.session_id.clone()))
            {
                s.codex_start_only = false;
                s.last_event_at = s.last_event_at.max(rec.ts);
            }
            return changes;
        }
        let key: SessionKey = (rec.instance_id.clone(), rec.session_id.clone());
        let session = self.sessions.entry(key.clone()).or_insert_with(|| Session {
            instance_id: rec.instance_id.clone(),
            session_id: rec.session_id.clone(),
            source: rec.source.clone(),
            source_variant: None,
            project: None,
            state: SessionState::Idle,
            first_seen: rec.ts,
            codex_start_only: rec.source == "codex" && std == StdKind::SessionStarted,
            turn_started_at: None,
            prompt_at: None,
            prompt_turn_id: None,
            completed_at: None,
            completed_duration_ms: None,
            last_event_at: rec.ts,
            tool_calls: 0,
            tool_failures: 0,
            last_tool: None,
            pending: None,
            question_pending: false,
        });
        // A delayed terminal hook must not dismiss a newer Codex turn.
        if rec.source == "codex"
            && matches!(rec.event.as_str(), "Stop" | "Interrupt")
            && matches!((&session.prompt_turn_id, &rec.turn_id), (Some(current), Some(ended)) if current != ended)
        {
            return changes;
        }
        // A cancelled tool can finish after the interrupt. A new prompt or
        // a different turn can still resume the same desktop conversation.
        if session.state == SessionState::Interrupted
            && rec.source == "codex"
            && std != StdKind::PromptSubmitted
            && matches!((&session.prompt_turn_id, &rec.turn_id), (Some(a), Some(b)) if a == b)
        {
            return changes;
        }
        session.codex_start_only &= match std {
            StdKind::SessionStarted => session.first_seen == rec.ts && session.prompt_at.is_none(),
            StdKind::PromptSubmitted => {
                session.prompt_at.is_none()
                    && rec.turn_id.is_some()
                    && (0..=250).contains(&rec.ts.saturating_sub(session.first_seen))
            }
            _ => false,
        };
        let before = session.state;
        // Opening or closing the container is not a new turn. Preserve the
        // terminal result and its original visibility deadline across tools.
        if matches!(std, StdKind::SessionStarted | StdKind::SessionEnded)
            && matches!(
                before,
                SessionState::Completed | SessionState::Error | SessionState::Interrupted
            )
        {
            return changes;
        }
        session.last_event_at = session.last_event_at.max(rec.ts);
        if session.project.is_none() {
            session.project = rec.cwd_name.clone();
        }
        if session.source_variant.is_none() {
            session.source_variant = rec.source_variant.clone();
        }

        // 一期：待授权时出现任何其他事件，视为已在电脑上处理
        if std != StdKind::ApprovalRequested {
            if let Some(p) = session.pending.take() {
                let reason = match std {
                    StdKind::Interrupted => CloseReason::Interrupted,
                    StdKind::SessionEnded => CloseReason::SessionEnded,
                    _ => CloseReason::HandledOnDesktop,
                };
                changes.push(Change::ApprovalClosed {
                    key: key.clone(),
                    request_id: p.request_id,
                    reason,
                });
            }
        }

        let start_turn = |s: &mut Session| {
            if !matches!(
                s.state,
                SessionState::Running | SessionState::AwaitingApproval | SessionState::WaitingReply
            ) || s.turn_started_at.is_none()
            {
                if matches!(
                    s.state,
                    SessionState::Completed
                        | SessionState::Interrupted
                        | SessionState::Idle
                        | SessionState::Ended
                        | SessionState::Error
                ) {
                    s.prompt_at = None;
                    s.prompt_turn_id = None;
                }
                s.turn_started_at = Some(rec.ts);
            }
        };

        match std {
            StdKind::SessionStarted => {
                if !matches!(
                    session.state,
                    SessionState::Running
                        | SessionState::AwaitingApproval
                        | SessionState::WaitingReply
                ) {
                    session.state = SessionState::Idle;
                }
            }
            StdKind::PromptSubmitted => {
                // Codex submits the answer as another prompt in the same turn.
                let answering = session.question_pending
                    && rec.source == "codex"
                    && (session.prompt_turn_id.is_none()
                        || rec.turn_id.is_none()
                        || session.prompt_turn_id == rec.turn_id);
                session.prompt_at = Some(rec.ts);
                session.prompt_turn_id = rec.turn_id.clone();
                if !answering || session.turn_started_at.is_none() {
                    session.turn_started_at = Some(rec.ts);
                }
                session.question_pending = false;
                session.state = SessionState::Running;
            }
            StdKind::ToolStarted => {
                start_turn(session);
                session.tool_calls += 1;
                session.last_tool = rec.tool_name.clone();
                session.state = SessionState::Running;
            }
            StdKind::ToolFinished { ok } => {
                start_turn(session);
                if !ok {
                    session.tool_failures += 1;
                }
                session.state = SessionState::Running;
            }
            StdKind::ApprovalRequested => {
                start_turn(session);
                if rec.tool_name.is_some() {
                    session.last_tool = rec.tool_name.clone();
                }
                match &mut session.pending {
                    Some(p) if rec.ts - p.since <= APPROVAL_DEDUP_MS || p.view.is_none() => {
                        if p.view.is_none() && rec.approval.is_some() {
                            p.view = rec.approval.clone();
                            changes.push(Change::ApprovalUpdated {
                                key: key.clone(),
                                request_id: p.request_id.clone(),
                            });
                        }
                    }
                    Some(_) => {}
                    None => {
                        let id = request_id(rec);
                        session.pending = Some(PendingApproval {
                            request_id: id.clone(),
                            since: rec.ts,
                            view: rec.approval.clone(),
                        });
                        changes.push(Change::ApprovalOpened {
                            key: key.clone(),
                            request_id: id,
                        });
                    }
                }
                session.state = SessionState::AwaitingApproval;
            }
            StdKind::WaitingReply => {
                if is_async_question(rec.tool_name.as_deref()) {
                    // A reused desktop thread may begin with a question and no prompt hook.
                    start_turn(session);
                    session.question_pending = true;
                }
                session.state = SessionState::WaitingReply;
                if before != SessionState::WaitingReply {
                    changes.push(Change::Notice {
                        key: key.clone(),
                        kind: NoticeKind::WaitingReply,
                    });
                }
            }
            StdKind::TurnCompleted => {
                session.question_pending = false;
                let duration_ms = session
                    .turn_started_at
                    .map(|t| rec.ts.saturating_sub(t).max(0));
                session.state = SessionState::Completed;
                session.turn_started_at = None;
                if before != SessionState::Completed {
                    session.completed_at = Some(rec.ts);
                    session.completed_duration_ms = duration_ms;
                    changes.push(Change::Notice {
                        key: key.clone(),
                        kind: NoticeKind::Completed { duration_ms },
                    });
                }
            }
            StdKind::TurnFailed => {
                session.question_pending = false;
                session.state = SessionState::Error;
                session.turn_started_at = None;
                if before != SessionState::Error {
                    changes.push(Change::Notice {
                        key: key.clone(),
                        kind: NoticeKind::Failed,
                    });
                }
            }
            StdKind::Interrupted => {
                session.state = SessionState::Interrupted;
                session.turn_started_at = None;
                session.question_pending = false;
            }
            StdKind::SessionEnded => {
                session.state = SessionState::Ended;
                session.turn_started_at = None;
                session.question_pending = false;
            }
            StdKind::Ignored | StdKind::IdleReminder => {}
        }

        // Desktop-created threads and rotated spools may lack UserPromptSubmit.
        // Resolve only the exact Codex turn, never a previous request by time.
        if rec.source == "codex"
            && session.prompt_turn_id.is_none()
            && rec.turn_id.is_some()
            && matches!(
                std,
                StdKind::ToolStarted
                    | StdKind::ToolFinished { .. }
                    | StdKind::WaitingReply
                    | StdKind::ApprovalRequested
                    | StdKind::TurnCompleted
            )
        {
            session.prompt_turn_id = rec.turn_id.clone();
            session.prompt_at.get_or_insert(rec.ts);
        }

        // The host acknowledges an asynchronous question before the human answers.
        // Other tools can still run while the question is visible.
        if session.question_pending && session.state == SessionState::Running {
            if is_async_question(rec.tool_name.as_deref())
                && matches!(
                    rec.tool_outcome.as_deref(),
                    Some("failed" | "answered" | "cancelled")
                )
            {
                session.question_pending = false;
            } else {
                session.state = SessionState::WaitingReply;
            }
        }
        if session.state != SessionState::Completed {
            session.completed_at = None;
            session.completed_duration_ms = None;
        }
        if session.state != before {
            changes.insert(
                0,
                Change::StateChanged {
                    key,
                    from: Some(before),
                    to: session.state,
                },
            );
        }
        changes
    }

    /// Explicit approval resumes the same tool call, without counting a start or finish.
    pub fn approval_granted(&mut self, key: &SessionKey, ts: i64) -> Vec<Change> {
        let Some(s) = self.sessions.get_mut(key) else {
            return vec![];
        };
        if s.state != SessionState::AwaitingApproval
            || !s.pending.as_ref().is_some_and(|p| p.since <= ts)
        {
            return vec![];
        }
        let pending = s.pending.take().unwrap();
        s.state = if s.question_pending {
            SessionState::WaitingReply
        } else {
            SessionState::Running
        };
        s.last_event_at = s.last_event_at.max(ts);
        vec![
            Change::StateChanged {
                key: key.clone(),
                from: Some(SessionState::AwaitingApproval),
                to: s.state,
            },
            Change::ApprovalClosed {
                key: key.clone(),
                request_id: pending.request_id,
                reason: CloseReason::HandledOnDesktop,
            },
        ]
    }

    /// 定时检查“可能已停止”（只针对运行中，待确认不会变成可能已停止，D-22）。
    pub fn tick(&mut self, now_ms: i64) -> Vec<Change> {
        let mut changes = Vec::new();
        for (key, s) in self.sessions.iter_mut() {
            if s.state == SessionState::Running && now_ms - s.last_event_at > self.stale_after_ms {
                s.state = SessionState::Stale;
                changes.push(Change::StateChanged {
                    key: key.clone(),
                    from: Some(SessionState::Running),
                    to: SessionState::Stale,
                });
                changes.push(Change::Notice {
                    key: key.clone(),
                    kind: NoticeKind::Stale,
                });
            }
        }
        changes
    }

    pub fn summary(&self) -> Summary {
        let mut sum = Summary::default();
        let mut best: Option<(u8, i64, &SessionKey)> = None;
        for (key, s) in &self.sessions {
            match s.state {
                SessionState::Running => sum.running += 1,
                SessionState::AwaitingApproval => sum.approvals += 1,
                SessionState::WaitingReply => sum.waiting_reply += 1,
                SessionState::Error => sum.errors += 1,
                _ => {}
            }
            let att = s.state.attention();
            if att > 0 {
                let cand = (att, s.last_event_at, key);
                if best.map(|b| (cand.0, cand.1) > (b.0, b.1)).unwrap_or(true) {
                    best = Some(cand);
                }
            }
        }
        sum.focus = best.map(|b| b.2.clone());
        sum
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::summary::{analyze_command, ActionType};

    fn rec(event: &str, ts: i64) -> HookRecord {
        HookRecord {
            v: 1,
            ts,
            source: "codex".into(),
            instance_id: "i1".into(),
            event: event.into(),
            session_id: "s1".into(),
            cwd_name: Some("aistate".into()),
            ..Default::default()
        }
    }

    fn key() -> SessionKey {
        ("i1".into(), "s1".into())
    }

    #[test]
    fn only_immediate_first_codex_prompt_is_provisional() {
        for event in [
            "PreToolUse",
            "PermissionRequest",
            "Stop",
            "Interrupt",
            "UserPromptSubmit",
        ] {
            let mut t = Tracker::default();
            t.apply(&rec("SessionStart", 100));
            let mut prompt = rec("UserPromptSubmit", 145);
            prompt.turn_id = Some("turn".into());
            t.apply(&prompt);
            assert!(t.get(&key()).unwrap().codex_start_only);
            t.apply(&rec(event, 200));
            assert!(!t.get(&key()).unwrap().codex_start_only, "{event}");
        }
        for (start, time, turn) in [(false, 145, true), (true, 351, true), (true, 145, false)] {
            let mut t = Tracker::default();
            if start {
                t.apply(&rec("SessionStart", 100));
            }
            let mut prompt = rec("UserPromptSubmit", time);
            prompt.turn_id = turn.then(|| "turn".into());
            t.apply(&prompt);
            assert!(!t.get(&key()).unwrap().codex_start_only);
        }
    }

    #[test]
    fn codex_auto_review_keeps_running_without_opening_approval() {
        let mut t = Tracker::default();
        t.apply(&rec("PreToolUse", 100));
        let mut review = rec("PermissionRequest", 139);
        review.hint = Some(crate::event::hint::AUTO_REVIEW.into());
        assert!(t.apply(&review).is_empty());
        let session = t.get(&key()).unwrap();
        assert_eq!(session.state, SessionState::Running);
        assert_eq!(session.tool_calls, 1);
        assert!(session.pending.is_none());
        t.apply(&rec("PermissionRequest", 8000));
        assert_eq!(t.get(&key()).unwrap().state, SessionState::AwaitingApproval);
    }

    #[test]
    fn running_then_completed_with_duration() {
        let mut t = Tracker::default();
        t.apply(&rec("SessionStart", 0));
        let ch = t.apply(&rec("UserPromptSubmit", 1_000));
        assert!(matches!(
            ch[0],
            Change::StateChanged {
                to: SessionState::Running,
                ..
            }
        ));
        let mut pre = rec("PreToolUse", 2_000);
        pre.tool_name = Some("Bash".into());
        t.apply(&pre);
        t.apply(&rec("PostToolUse", 3_000));
        let ch = t.apply(&rec("Stop", 61_000));
        assert!(ch.contains(&Change::Notice {
            key: key(),
            kind: NoticeKind::Completed {
                duration_ms: Some(60_000)
            }
        }));
        let s = t.get(&key()).unwrap();
        assert_eq!(s.state, SessionState::Completed);
        assert_eq!(s.tool_calls, 1);
        assert_eq!(s.project.as_deref(), Some("aistate"));
        assert!(t.apply(&rec("SessionEnd", 61_001)).is_empty());
        let completed = t.get(&key()).unwrap();
        assert_eq!(completed.state, SessionState::Completed);
        assert_eq!(completed.completed_at, Some(61_000));
        assert_eq!(completed.completed_duration_ms, Some(60_000));
        t.apply(&rec("UserPromptSubmit", 70_000));
        assert_eq!(t.get(&key()).unwrap().completed_at, None);
        assert_eq!(t.get(&key()).unwrap().completed_duration_ms, None);
    }

    #[test]
    fn asynchronous_question_survives_ack_and_concurrent_tools() {
        let mut t = Tracker::default();
        t.apply(&rec("UserPromptSubmit", 1));
        for (event, name, ts) in [
            ("PreToolUse", "request_user_input_async", 2),
            ("PostToolUse", "request_user_input_async", 3),
            ("PreToolUse", "Bash", 4),
            ("PostToolUse", "Bash", 5),
        ] {
            let mut r = rec(event, ts);
            r.tool_name = Some(name.into());
            if ts == 3 {
                r.tool_outcome = Some("accepted".into());
            }
            t.apply(&r);
            assert_eq!(t.get(&key()).unwrap().state, SessionState::WaitingReply);
        }
        t.apply(&rec("PermissionRequest", 6));
        assert_eq!(t.get(&key()).unwrap().state, SessionState::AwaitingApproval);
        t.approval_granted(&key(), 7);
        assert_eq!(t.get(&key()).unwrap().state, SessionState::WaitingReply);
        t.apply(&rec("UserPromptSubmit", 8));
        assert_eq!(t.get(&key()).unwrap().state, SessionState::Running);
        assert_eq!(t.get(&key()).unwrap().turn_started_at, Some(1));
        t.apply(&rec("Stop", 10));
        assert_eq!(t.get(&key()).unwrap().completed_duration_ms, Some(9));
    }

    #[test]
    fn desktop_turn_without_prompt_hook_can_resolve_its_request() {
        let mut t = Tracker::default();
        t.apply(&rec("SessionStart", 1));
        let mut q = rec("PreToolUse", 2);
        q.tool_name = Some("request_user_input_async".into());
        q.turn_id = Some("desktop-turn".into());
        t.apply(&q);
        t.apply(&rec("PostToolUse", 3));
        t.apply(&rec("Stop", 4));
        let session = t.get(&key()).unwrap();
        assert_eq!(session.prompt_turn_id.as_deref(), Some("desktop-turn"));
        assert_eq!(session.prompt_at, Some(2));
        assert_eq!(session.state, SessionState::Completed);
        t.apply(&rec("PreToolUse", 5));
        assert_eq!(t.get(&key()).unwrap().prompt_turn_id, None);
    }

    #[test]
    fn repeated_desktop_turns_can_start_with_a_question() {
        let mut t = Tracker::default();
        for (start, turn) in [(10, "first"), (1000, "second")] {
            for (offset, event) in [
                (0, "PreToolUse"),
                (1, "PostToolUse"),
                (10, "UserPromptSubmit"),
                (30, "Stop"),
            ] {
                let mut r = rec(event, start + offset);
                r.turn_id = Some(turn.into());
                if offset < 2 {
                    r.tool_name = Some("request_user_input_async".into());
                }
                t.apply(&r);
                let s = t.get(&key()).unwrap();
                assert_eq!(s.prompt_turn_id.as_deref(), Some(turn));
                if offset < 30 {
                    assert_eq!(s.turn_started_at, Some(start));
                } else {
                    assert_eq!(s.completed_duration_ms, Some(30));
                }
            }
        }
    }

    #[test]
    fn unanswered_question_expires_only_on_its_own_terminal_event() {
        for (reason, expected) in [
            (None, SessionState::Completed),
            (Some("failed"), SessionState::Error),
            (Some("cancelled"), SessionState::Interrupted),
        ] {
            let mut t = Tracker::default();
            let mut prompt = rec("UserPromptSubmit", 100);
            prompt.turn_id = Some("current".into());
            t.apply(&prompt);
            let mut question = rec("PreToolUse", 200);
            question.tool_name = Some("request_user_input_async".into());
            t.apply(&question);
            t.apply(&rec("PostToolUse", 300));
            let mut stop = rec("Stop", 400);
            stop.final_stop_reason = reason.map(String::from);
            stop.turn_id = Some("older".into());
            assert!(t.apply(&stop).is_empty());
            assert_eq!(t.get(&key()).unwrap().state, SessionState::WaitingReply);
            stop.turn_id = prompt.turn_id;
            let changes = t.apply(&stop);
            let session = t.get(&key()).unwrap();
            assert_eq!(session.state, expected);
            assert!(!session.question_pending);
            if expected == SessionState::Completed {
                assert_eq!(session.completed_duration_ms, Some(300));
                assert!(changes.contains(&Change::Notice {
                    key: key(),
                    kind: NoticeKind::Completed {
                        duration_ms: Some(300)
                    }
                }));
                assert!(t.apply(&stop).is_empty());
            }
        }
    }

    #[test]
    fn buddy_session_lifecycle_preserves_result_until_new_turn() {
        for source in ["codebuddy", "workbuddy"] {
            for (end, expected) in [
                ("Stop", SessionState::Completed),
                ("StopFailure", SessionState::Error),
            ] {
                let event = |name, ts| HookRecord {
                    source: source.into(),
                    ..rec(name, ts)
                };
                let mut t = Tracker::default();
                t.apply(&event("UserPromptSubmit", 1_000));
                t.apply(&event(end, 27_000));
                for (name, at) in [("SessionEnd", 49_000), ("SessionStart", 51_000)] {
                    assert!(t.apply(&event(name, at)).is_empty());
                    let result = t.get(&key()).unwrap();
                    assert_eq!(result.state, expected);
                    assert_eq!(result.last_event_at, 27_000);
                    if expected == SessionState::Completed {
                        assert_eq!(result.completed_at, Some(27_000));
                        assert_eq!(result.completed_duration_ms, Some(26_000));
                    }
                }
                t.apply(&event("UserPromptSubmit", 52_000));
                assert_eq!(t.get(&key()).unwrap().state, SessionState::Running);
                assert_eq!(t.get(&key()).unwrap().completed_at, None);
                t.apply(&event("SessionEnd", 53_000));
                assert_eq!(t.get(&key()).unwrap().state, SessionState::Ended);
            }
        }
    }

    #[test]
    fn workbuddy_idle_after_final_stop_cannot_reopen_or_extend_a_task() {
        let mut tracker = Tracker::default();
        let event = |name, ts| HookRecord {
            source: "workbuddy".into(),
            ..rec(name, ts)
        };
        let mut idle = event("Notification", 160_000);
        idle.notification_type = Some("idle_prompt".into());
        assert!(tracker.apply(&idle).is_empty());
        assert!(tracker.get(&key()).is_none());
        tracker.apply(&event("UserPromptSubmit", 0));
        tracker.apply(&event("Stop", 99_333));
        let mut end = event("FinalStop", 99_405);
        end.final_stop_reason = Some("completed".into());
        tracker.apply(&end);
        let completed = tracker.get(&key()).unwrap().clone();
        assert_eq!(completed.state, SessionState::Completed);
        assert_eq!(completed.completed_duration_ms, Some(99_333));
        assert!(tracker.apply(&idle).is_empty());
        assert_eq!(tracker.get(&key()), Some(&completed));

        let mut ask = event("Notification", 161_000);
        ask.notification_type = Some("agent_needs_input".into());
        tracker.apply(&ask);
        let waiting = tracker.get(&key()).unwrap();
        assert_eq!(waiting.state, SessionState::WaitingReply);
        assert_eq!(waiting.completed_at, None);
        tracker.apply(&event("PermissionRequest", 162_000));
        idle.ts = 163_000;
        assert!(tracker.apply(&idle).is_empty());
        assert_eq!(
            tracker.get(&key()).unwrap().state,
            SessionState::AwaitingApproval
        );
    }

    #[test]
    fn approval_opened_then_closed_by_next_event() {
        let mut t = Tracker::default();
        t.apply(&rec("UserPromptSubmit", 0));
        let mut pr = rec("PermissionRequest", 10);
        pr.approval = Some(analyze_command("rm -rf build"));
        let ch = t.apply(&pr);
        let opened = ch.iter().find_map(|c| match c {
            Change::ApprovalOpened { request_id, .. } => Some(request_id.clone()),
            _ => None,
        });
        let id = opened.expect("opened");
        assert_eq!(t.summary().approvals, 1);
        assert_eq!(
            t.get(&key())
                .unwrap()
                .pending
                .as_ref()
                .unwrap()
                .view
                .as_ref()
                .unwrap()
                .action,
            ActionType::DeleteFiles
        );

        let ch = t.apply(&rec("PostToolUse", 20));
        assert!(ch.contains(&Change::ApprovalClosed {
            key: key(),
            request_id: id,
            reason: CloseReason::HandledOnDesktop
        }));
        assert_eq!(t.get(&key()).unwrap().state, SessionState::Running);
        assert_eq!(t.summary().approvals, 0);
    }

    #[test]
    fn interrupted_turn_ignores_late_hooks_without_blocking_the_next_prompt() {
        let mut t = Tracker::default();
        let event = |name, ts, turn: &str| HookRecord {
            turn_id: Some(turn.into()),
            ..rec(name, ts)
        };
        t.apply(&event("UserPromptSubmit", 10, "first"));
        t.apply(&event("Interrupt", 20, "first"));
        assert!(t.apply(&event("PostToolUse", 21, "first")).is_empty());
        assert!(t.apply(&event("Stop", 22, "first")).is_empty());
        assert_eq!(t.get(&key()).unwrap().state, SessionState::Interrupted);
        t.apply(&event("UserPromptSubmit", 30, "second"));
        assert!(t.apply(&event("Interrupt", 31, "first")).is_empty());
        assert_eq!(t.get(&key()).unwrap().state, SessionState::Running);
    }

    #[test]
    fn approval_closed_by_interrupt() {
        let mut t = Tracker::default();
        t.apply(&rec("PermissionRequest", 10));
        let ch = t.apply(&rec("Interrupt", 20));
        assert!(ch.iter().any(|c| matches!(
            c,
            Change::ApprovalClosed {
                reason: CloseReason::Interrupted,
                ..
            }
        )));
        assert_eq!(t.get(&key()).unwrap().state, SessionState::Interrupted);
        t.apply(&rec("SessionEnd", 21));
        assert_eq!(t.get(&key()).unwrap().state, SessionState::Interrupted);
        t.apply(&rec("UserPromptSubmit", 30));
        assert_eq!(t.get(&key()).unwrap().state, SessionState::Running);
    }

    #[test]
    fn duplicate_approval_signals_are_merged() {
        let mut t = Tracker::default();
        let mut notif = rec("Notification", 10);
        notif.source = "workbuddy".into();
        notif.notification_type = Some("permission_prompt".into());
        let ch = t.apply(&notif);
        assert_eq!(
            ch.iter()
                .filter(|c| matches!(c, Change::ApprovalOpened { .. }))
                .count(),
            1
        );
        let mut pr = rec("PermissionRequest", 20);
        pr.source = "workbuddy".into();
        pr.approval = Some(analyze_command("npm install"));
        let ch = t.apply(&pr);
        assert!(ch
            .iter()
            .all(|c| !matches!(c, Change::ApprovalOpened { .. })));
        assert!(ch
            .iter()
            .any(|c| matches!(c, Change::ApprovalUpdated { .. })));
        assert!(t
            .get(&key())
            .unwrap()
            .pending
            .as_ref()
            .unwrap()
            .view
            .is_some());
    }

    #[test]
    fn stale_only_for_running() {
        let mut t = Tracker {
            stale_after_ms: 100,
            ..Default::default()
        };
        t.apply(&rec("UserPromptSubmit", 0));
        let ch = t.tick(1_000);
        assert!(ch.contains(&Change::Notice {
            key: key(),
            kind: NoticeKind::Stale
        }));

        let mut t = Tracker {
            stale_after_ms: 100,
            ..Default::default()
        };
        t.apply(&rec("PermissionRequest", 0));
        assert!(t.tick(1_000).is_empty(), "待确认不会变成可能已停止");
    }

    #[test]
    fn waiting_reply_and_summary_focus() {
        let mut t = Tracker::default();
        let mut q = rec("PreToolUse", 5);
        q.tool_name = Some("request_user_input".into());
        let ch = t.apply(&q);
        assert!(ch.contains(&Change::Notice {
            key: key(),
            kind: NoticeKind::WaitingReply
        }));

        let mut other = rec("PermissionRequest", 6);
        other.session_id = "s2".into();
        t.apply(&other);
        let sum = t.summary();
        assert_eq!(sum.waiting_reply, 1);
        assert_eq!(sum.approvals, 1);
        assert_eq!(sum.focus, Some(("i1".into(), "s2".into())));
    }

    #[test]
    fn remove_instance_withdraws_pending() {
        let mut t = Tracker::default();
        t.apply(&rec("PermissionRequest", 0));
        let ch = t.remove_instance("i1");
        assert_eq!(ch.len(), 1);
        assert!(t.sessions().next().is_none());
    }
}
