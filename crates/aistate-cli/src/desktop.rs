//! Structured local interface for the menu bar application.

use super::{parse_tool, restore_candidate, Watcher};
use aistate_core::adapters::ToolKind;
use aistate_core::event::HookRecord;
use aistate_core::installer::{self, Verify};
use aistate_core::instances::{evaluate, validate_dir, Group, Registry, StepState};
use aistate_core::paths::{display_with_tilde, ensure_private_dir, same_path, Paths};
use aistate_core::spool::SpoolReader;
use aistate_core::state::{SessionState, Tracker, DEFAULT_STALE_AFTER_MS};
use aistate_core::util::{atomic_write, now_ms};
use anyhow::Result;
use serde_json::{json, Value};
use std::io::{self, Write};
use std::path::PathBuf;
use std::process::{Command as Process, Stdio};
use std::time::{Duration, Instant};
use std::{fs, thread};

#[derive(clap::Subcommand)]
pub enum Command {
    /// Print the local dashboard as a single JSON object.
    Snapshot,
    /// Stream a new JSON line whenever the dashboard changes.
    Monitor {
        /// End the monitor when the launching app closes its pipe.
        #[arg(long)]
        parent_stdin: bool,
    },
    /// Check a directory without installing hooks.
    Validate {
        tool: String,
        #[arg(long)]
        dir: Option<String>,
    },
    /// Set the number of inactive minutes before a running session is marked stale.
    SetStaleAfter {
        #[arg(value_parser = clap::value_parser!(i64).range(1..=1440))]
        minutes: i64,
    },
    /// Check a synthetic Hook in a disposable spool, independent of the tool's configuration.
    Diagnose { tool: String },
}

pub fn run(paths: &Paths, command: Command) -> Result<()> {
    match command {
        Command::Snapshot => {
            let mut watcher = Watcher::new();
            watcher.tracker.stale_after_ms = stale_after_ms(paths);
            let registry = Registry::load(paths)?;
            watcher.sync_registry(paths, &registry, true);
            watcher.poll();
            watcher.tracker.tick(now_ms());
            println!("{}", dashboard(paths, &registry, &watcher));
        }
        Command::Monitor { parent_stdin } => {
            if parent_stdin {
                thread::spawn(|| {
                    let _ = io::copy(&mut io::stdin().lock(), &mut io::sink());
                    std::process::exit(0);
                });
            }
            monitor(paths)?;
        }
        Command::Validate { tool, dir } => {
            let registry = Registry::load(paths)?;
            let kind = parse_tool(&tool)?;
            let validated = validate_dir(kind, dir.as_deref(), &registry)?;
            println!(
                "{}",
                json!({
                    "resolved_path": validated.resolved,
                    "display_name": registry.default_display_name(kind, &validated.resolved),
                    "warnings": validated.warnings,
                    "requires_confirmation": validated.requires_confirmation,
                })
            );
        }
        Command::SetStaleAfter { minutes } => {
            ensure_private_dir(&paths.config_dir())?;
            atomic_write(
                &stale_preference(paths),
                minutes.to_string().as_bytes(),
                Some(0o600),
            )?;
        }
        Command::Diagnose { tool } => diagnose(parse_tool(&tool)?)?,
    }
    Ok(())
}

fn diagnose(kind: ToolKind) -> Result<()> {
    let temporary = tempfile::tempdir()?;
    let paths = Paths::new(temporary.path());
    let mut child = Process::new(super::hook_source()?)
        .args([kind.id(), "UserPromptSubmit", "--instance", "diagnostic"])
        .env("AISTATE_HOME", paths.root())
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()?;
    let event = json!({
        "hook_event_name": "UserPromptSubmit",
        "session_id": "aistate-diagnostic",
        "cwd": "/aistate-diagnostic",
    });
    let input = serde_json::to_vec(&event)?;
    child.stdin.take().unwrap().write_all(&input)?;
    let hook = child.wait()?.success();
    let records: Vec<_> = SpoolReader::from_start(paths.spool_file("diagnostic"))
        .read_new()?
        .iter()
        .filter_map(|line| HookRecord::from_line(line))
        .collect();
    let queued = records
        .iter()
        .any(|rec| rec.session_id == "aistate-diagnostic");
    let mut tracker = Tracker::default();
    for record in records {
        tracker.apply(&record);
    }
    let aggregated = tracker.sessions().any(|session| {
        session.session_id == "aistate-diagnostic" && session.state == SessionState::Running
    });
    println!(
        "{}",
        json!({ "hook": hook, "queued": queued, "aggregated": aggregated })
    );
    Ok(())
}

fn stale_preference(paths: &Paths) -> PathBuf {
    paths.config_dir().join("stale-after-minutes")
}

pub(super) fn stale_after_ms(paths: &Paths) -> i64 {
    fs::read_to_string(stale_preference(paths))
        .ok()
        .and_then(|value| value.trim().parse::<i64>().ok())
        .filter(|minutes| (1..=1440).contains(minutes))
        .map_or(DEFAULT_STALE_AFTER_MS, |minutes| minutes * 60_000)
}

fn monitor(paths: &Paths) -> Result<()> {
    let mut watcher = Watcher::new();
    watcher.tracker.stale_after_ms = stale_after_ms(paths);
    let mut registry = Registry::load(paths)?;
    watcher.sync_registry(paths, &registry, true);
    let mut connections = connection_data(paths, &registry);
    let mut checked_at = Instant::now();
    let mut previous = Value::Null;
    let mut stdout = io::stdout().lock();
    loop {
        if checked_at.elapsed() >= Duration::from_secs(1) {
            registry = Registry::load(paths)?;
            let stale_after = stale_after_ms(paths);
            if watcher.tracker.stale_after_ms != stale_after {
                watcher = Watcher::new();
                watcher.tracker.stale_after_ms = stale_after;
            }
            watcher.sync_registry(paths, &registry, true);
            connections = connection_data(paths, &registry);
            checked_at = Instant::now();
        }
        watcher.poll();
        watcher.tracker.tick(now_ms());
        let current = session_data(paths, &watcher, connections.clone());
        if current != previous {
            writeln!(stdout, "{current}")?;
            stdout.flush()?;
            previous = current;
        }
        thread::sleep(Duration::from_millis(if watcher.approvals.waiting() {
            60
        } else {
            250
        }));
    }
}

fn dashboard(paths: &Paths, registry: &Registry, watcher: &Watcher) -> Value {
    session_data(paths, watcher, connection_data(paths, registry))
}

fn connection_data(paths: &Paths, registry: &Registry) -> Value {
    let hook_available = paths.hook_bin().is_file();
    let instances = registry
        .instances
        .iter()
        .map(|inst| {
            let report = evaluate(inst, paths);
            let spec = inst.tool_type.spec();
            let file = inst.hook_file_path();
            let steps: Vec<_> = report
                .steps
                .iter()
                .map(|(step, state)| {
                    json!({
                        "title": step.title,
                        "detail": step.detail,
                        "state": match state {
                            StepState::Done => "done",
                            StepState::Current => "current",
                            StepState::Pending => "pending",
                        }
                    })
                })
                .collect();
            json!({
                "id": inst.instance_id,
                "tool": inst.tool_type.id(),
                "tool_name": spec.display_name,
                "name": inst.display_name,
                "enabled": inst.enabled,
                "status": report.status,
                "label": report.status.label_zh(),
                "hint": report.status.hint_zh(inst.tool_type),
                "detail": report.detail,
                "group": match report.status.group() {
                    Group::Pending => "pending",
                    Group::Verified => "verified",
                    Group::Disabled => "disabled",
                },
                "steps": steps,
                "resolved_path": inst.resolved_path,
                "directory_source": inst.config_dir_source,
                "last_event": report.last_event_at.map(super::fmt_time),
                "hook_file": file,
                "hook_events": spec.events.iter().map(|event| event.name).collect::<Vec<_>>(),
                "verification": match report.verify {
                    Some(Verify::Ok) if !hook_available => "采集程序丢失",
                    Some(Verify::Ok) => "完整",
                    Some(_) => "需要检查",
                    None => "尚未校验",
                },
                "backups": installer::list_backups(&file),
                "restore_backup": restore_candidate(inst, paths),
                "confirm_help": spec.confirm_help,
                "adapter_version": env!("CARGO_PKG_VERSION"),
            })
        })
        .collect::<Vec<_>>();
    let tools: Vec<_> = ToolKind::ALL
        .into_iter()
        .map(|kind| {
            let found = kind.find_default_dir();
            let canonical = found.as_ref().and_then(|dir| fs::canonicalize(dir).ok());
            let default_added = canonical.as_ref().is_some_and(|dir| {
                registry
                    .instances
                    .iter()
                    .any(|inst| inst.tool_type == kind && same_path(&inst.resolved_path, dir))
            });
            let has_signature = found.as_ref().is_some_and(|dir| {
                kind.spec()
                    .signature_files
                    .iter()
                    .any(|file| dir.join(file).exists())
            });
            let candidate = found
                .clone()
                .or_else(|| kind.default_dir_candidates().into_iter().next());
            json!({
                "id": kind.id(),
                "name": kind.display_name(),
                "default_directory": candidate.as_deref().map(display_with_tilde),
                "detected": found.is_some(),
                "has_signature": has_signature,
                "default_added": default_added,
            })
        })
        .collect();
    json!({ "tools": tools, "instances": instances, "hook_available": hook_available })
}

fn session_data(paths: &Paths, watcher: &Watcher, mut snapshot: Value) -> Value {
    let summary_enabled = !paths.no_summary_flag().exists();
    let mut sessions: Vec<_> = watcher
        .tracker
        .sessions()
        .filter(|session| session.state != SessionState::Ended)
        .collect();
    sessions.sort_by_key(|session| {
        (
            std::cmp::Reverse(session.state.attention()),
            std::cmp::Reverse(session.last_event_at),
            &session.instance_id,
            &session.session_id,
        )
    });
    snapshot["summary_enabled"] = json!(summary_enabled);
    snapshot["stale_after_minutes"] = json!(watcher.tracker.stale_after_ms / 60_000);
    snapshot["sessions"] = json!(sessions
        .iter()
        .map(|session| {
            let pending = session.pending.as_ref().map(|approval| {
                let view = approval.view.as_ref();
                json!({
                    "since_ms": approval.since,
                    "action": view.map(|v| v.action.label_zh()),
                    "summary": view.filter(|_| summary_enabled).map(|v| v.describe_zh()),
                    "reason": view.filter(|_| summary_enabled).and_then(|v| v.reason.as_ref()),
                    "files": view.filter(|_| summary_enabled).map(|v| v.files.as_slice()).unwrap_or_default(),
                    "file_count": view.filter(|_| summary_enabled).map_or(0, |v| v.file_count),
                    "destructive": view.is_some_and(|v| v.destructive),
                })
            });
            json!({
                "instance_id": session.instance_id,
                "session_id": session.session_id,
                "tool_name": watcher.names.get(&session.instance_id),
                "source": session.source,
                "source_variant": session.source_variant,
                "project": session.project,
                "state": match session.state {
                    SessionState::Idle => "idle",
                    SessionState::Interrupted => "interrupted",
                    SessionState::Running => "running",
                    SessionState::AwaitingApproval => "awaiting_approval",
                    SessionState::WaitingReply => "waiting_reply",
                    SessionState::Completed => "completed",
                    SessionState::Error => "error",
                    SessionState::Stale => "stale",
                    SessionState::Ended => "ended",
                },
                "label": session.state.label_zh(),
                "turn_started_at_ms": session.turn_started_at,
                "codex_initial_prompt": session.codex_start_only && session.state == SessionState::Running,
                "prompt_at_ms": session.prompt_at,
                "prompt_turn_id": session.prompt_turn_id,
                "completed_at_ms": session.completed_at,
                "completed_duration_ms": session.completed_duration_ms,
                "last_event_at_ms": session.last_event_at,
                "tool_calls": session.tool_calls,
                "last_tool": session.last_tool,
                "approval": pending,
            })
        })
        .collect::<Vec<_>>());
    snapshot
}
