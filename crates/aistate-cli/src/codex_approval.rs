//! Codex emits no hook at approval time. Correlate its local decision with
//! the preceding Bash call. Missing or unknown log formats leave hooks in control.
use super::{HashMap, HookRecord, PathBuf, SessionKey, Tracker};
use std::path::Path;
use std::process::Command;

#[derive(Default)]
pub(super) struct Approvals(HashMap<SessionKey, Call>);

struct Call {
    turn: String,
    id: String,
    pending_since: Option<i64>,
    #[cfg(target_os = "macos")]
    execution: Option<aistate_core::codex_process::Execution>,
    last_query: Option<std::time::Instant>,
}

impl Approvals {
    pub fn remove_instance(&mut self, instance: &str) {
        self.0.retain(|key, _| key.0 != instance);
    }

    pub fn observe(&mut self, rec: &HookRecord, tracker: &Tracker) {
        if rec.source != "codex" {
            return;
        }
        let key = (rec.instance_id.clone(), rec.session_id.clone());
        match rec.event.as_str() {
            "PreToolUse" => {
                self.0.remove(&key);
                if rec.tool_name.as_deref() != Some("Bash") {
                    return;
                }
                if let (Some(turn), Some(id)) = (&rec.turn_id, &rec.call_id) {
                    if id.starts_with("exec-") {
                        self.0.insert(
                            key,
                            Call {
                                turn: turn.clone(),
                                id: id.clone(),
                                pending_since: None,
                                #[cfg(target_os = "macos")]
                                execution: None,
                                last_query: None,
                            },
                        );
                    }
                }
            }
            "PermissionRequest" => {
                let Some(call) = self.0.get_mut(&key) else {
                    return;
                };
                if rec.tool_name.as_deref() == Some("Bash")
                    && rec.turn_id.as_ref() == Some(&call.turn)
                    && rec.call_id.as_ref().map_or(true, |id| id == &call.id)
                    && tracker
                        .get(&key)
                        .and_then(|s| s.pending.as_ref())
                        .is_some_and(|p| p.since == rec.ts)
                {
                    call.pending_since = Some(rec.ts);
                    #[cfg(target_os = "macos")]
                    {
                        call.execution = rec.execution.clone();
                    }
                } else {
                    self.0.remove(&key);
                }
            }
            _ => {
                self.0.remove(&key);
            }
        }
    }

    pub fn waiting(&self) -> bool {
        self.0.values().any(|c| c.pending_since.is_some())
    }

    pub fn confirmed(
        &mut self,
        configs: &HashMap<String, (PathBuf, Option<i64>)>,
        now: i64,
    ) -> Vec<HookRecord> {
        let mut events = Vec::new();
        #[cfg(target_os = "macos")]
        let mut counts = HashMap::new();
        #[cfg(target_os = "macos")]
        for execution in self.0.values().filter_map(|call| call.execution.clone()) {
            *counts.entry(execution).or_insert(0usize) += 1;
        }
        self.0.retain(|(instance, session), call| {
            let Some(since) = call.pending_since else {
                return true;
            };
            let Some((root, _)) = configs.get(instance) else {
                return false;
            };
            #[cfg(target_os = "macos")]
            let started = call
                .execution
                .as_ref()
                .filter(|e| counts.get(e) == Some(&1))
                .and_then(|e| e.started(since, now));
            #[cfg(not(target_os = "macos"))]
            let started: Option<i64> = None;
            let Some(ts) = started.or_else(|| {
                if call
                    .last_query
                    .is_some_and(|t| t.elapsed() < std::time::Duration::from_millis(250))
                {
                    return None;
                }
                call.last_query = Some(std::time::Instant::now());
                approved_at(root, session, call, since, now)
            }) else {
                return true;
            };
            events.push(HookRecord {
                event: "ExecApproval".into(),
                ts,
                source: "codex".into(),
                instance_id: instance.clone(),
                session_id: session.clone(),
                turn_id: Some(call.turn.clone()),
                call_id: Some(call.id.clone()),
                ..Default::default()
            });
            false
        });
        events
    }
}

fn approved_at(root: &Path, session: &str, call: &Call, since: i64, now: i64) -> Option<i64> {
    let db = root.join("logs_2.sqlite");
    if !db.is_file() || since < 0 || since > now {
        return None;
    }
    // Only bounded identifiers enter SQL. Return a timestamp, never log bodies or commands.
    for value in [session, &call.turn, &call.id] {
        if value.is_empty()
            || value.len() > 128
            || !value
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || c == b'-')
        {
            return None;
        }
    }
    let turn = &call.turn;
    let id = &call.id;
    let sql = format!(
        r#"SELECT ts*1000 + ts_nanos/1000000 FROM logs
        WHERE thread_id='{session}' AND ts BETWEEN {} AND {}
        AND target='codex_core::session::handlers'
        AND instr(feedback_log_body, 'op=ExecApproval {{ id: "{id}", turn_id: Some("{turn}"), decision: approved }}') > 0
        ORDER BY ts DESC, ts_nanos DESC LIMIT 1"#,
        since / 1000,
        now / 1000
    );
    let result = Command::new("/usr/bin/sqlite3")
        .args(["-safe", "-batch", "-readonly", "-init", "/dev/null"])
        .arg(db)
        .arg(sql)
        .output()
        .ok()?;
    if !result.status.success() {
        return None;
    }
    let ts = std::str::from_utf8(&result.stdout)
        .ok()?
        .trim()
        .parse()
        .ok()?;
    (since..=now).contains(&ts).then_some(ts)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{SessionState, Watcher};

    fn fixture() -> (Watcher, HookRecord) {
        let mut watcher = Watcher::new();
        let mut rec = HookRecord {
            source: "codex".into(),
            instance_id: "mac".into(),
            session_id: "test".into(),
            turn_id: Some("turn".into()),
            tool_name: Some("Bash".into()),
            event: "PreToolUse".into(),
            ts: 1100,
            call_id: Some("exec-123".into()),
            ..Default::default()
        };
        watcher.tracker.apply(&rec);
        watcher.approvals.observe(&rec, &watcher.tracker);
        rec.ts = 1200;
        rec.event = "PermissionRequest".into();
        rec.call_id = None;
        watcher.tracker.apply(&rec);
        watcher.approvals.observe(&rec, &watcher.tracker);
        (watcher, rec)
    }

    #[test]
    fn missing_decision_keeps_pending_and_late_decision_cannot_reopen() {
        let (mut w, mut rec) = fixture();
        let key = (rec.instance_id.clone(), rec.session_id.clone());
        assert!(w.tracker.approval_granted(&key, 1199).is_empty());
        assert_eq!(
            w.tracker.get(&key).unwrap().state,
            SessionState::AwaitingApproval
        );
        rec.event = "Stop".into();
        w.tracker.apply(&rec);
        w.approvals.observe(&rec, &w.tracker);
        assert!(w.approvals.0.is_empty());
        assert!(w.tracker.approval_granted(&key, 1500).is_empty());
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn only_matching_explicit_approval_resumes_once_before_post() {
        let (mut w, rec) = fixture();
        let key = (rec.instance_id.clone(), rec.session_id.clone());
        let tmp = tempfile::tempdir().unwrap();
        w.configurations
            .insert(rec.instance_id, (tmp.path().to_owned(), None));
        let sql = |s: &str| {
            assert!(Command::new("/usr/bin/sqlite3")
                .arg(tmp.path().join("logs_2.sqlite"))
                .arg(s)
                .status()
                .unwrap()
                .success())
        };
        sql("CREATE TABLE logs(thread_id TEXT,ts INTEGER,ts_nanos INTEGER,target TEXT,feedback_log_body TEXT);");
        let insert = |session: &str, id: &str, turn: &str, decision: &str, nanos: u32| {
            sql(&format!(
                r#"INSERT INTO logs VALUES ('{session}',1,{nanos},'codex_core::session::handlers','op=ExecApproval {{ id: "{id}", turn_id: Some("{turn}"), decision: {decision} }}');"#
            ))
        };
        insert("test", "exec-123", "turn", "approved", 100000000);
        insert("test", "exec-123", "turn", "denied", 300000000);
        insert("other", "exec-123", "turn", "approved", 400000000);
        insert("test", "exec-124", "turn", "approved", 400000000);
        insert("test", "exec-123", "other", "approved", 400000000);
        assert!(w.poll().is_empty());
        assert!(w.tracker.get(&key).unwrap().pending.is_some());
        insert("test", "exec-123", "turn", "approved", 500000000);
        w.approvals.0.get_mut(&key).unwrap().last_query = None;
        let changes = w.poll();
        assert_eq!(changes.len(), 1);
        let session = w.tracker.get(&key).unwrap();
        assert_eq!(session.last_event_at, 1500);
        assert_eq!(session.state, SessionState::Running);
        assert_eq!(session.tool_calls, 1);
        assert!(session.pending.is_none());
        assert!(w.poll().is_empty());
    }
}
