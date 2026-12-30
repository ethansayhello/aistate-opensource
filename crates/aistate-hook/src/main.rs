//! AIState 采集程序。
//!
//! 由 AI 工具的 Hook 调用：`aistate-hook <工具> <事件> --instance <实例ID>`，事件 JSON 从 stdin 传入。
//!
//! 约束（D-13、R-16，技术方案 5.4）：
//! - 一期从不返回授权决定：记录事件后立即退出，退出码始终为 0；
//! - 不联网，只追加写本地队列；
//! - 任何异常都静默处理，不影响 AI 工具；
//! - stdout 只按适配器规则输出（CodeBuddy 和 Codex 不输出，WorkBuddy 输出 `{}`），stderr 不输出。

mod codex_review;

use aistate_core::adapters::{ProjectOptions, ToolKind};
use aistate_core::paths::{ensure_private_dir, Paths};
use aistate_core::spool;
use aistate_core::util::now_ms;
use serde_json::Value;
use std::fs::{self, OpenOptions};
use std::io::{Read, Write};

const MAX_INPUT_BYTES: usize = 1024 * 1024;
const MAX_CAPTURE_BYTES: u64 = 5 * 1024 * 1024;

struct Args {
    kind: ToolKind,
    event: String,
    instance_id: String,
}

fn parse_args() -> Option<Args> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let kind = ToolKind::parse(args.first()?)?;
    let event = args.get(1)?.clone();
    let pos = args.iter().position(|a| a == "--instance")?;
    let instance_id = args.get(pos + 1)?.clone();
    let valid = |s: &str| {
        !s.is_empty()
            && s.len() <= 64
            && s.chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
    };
    (valid(&event) && valid(&instance_id)).then_some(Args {
        kind,
        event,
        instance_id,
    })
}

/// 最多读 1MB；超过上限视为无效输入。
fn read_stdin() -> Option<String> {
    let mut buf = Vec::new();
    std::io::stdin()
        .take(MAX_INPUT_BYTES as u64 + 1)
        .read_to_end(&mut buf)
        .ok()?;
    if buf.len() > MAX_INPUT_BYTES {
        return None;
    }
    let s = String::from_utf8_lossy(&buf).into_owned();
    Some(s.trim_start_matches('\u{feff}').to_string())
}

/// M0 实测用：完整记录原始输入（含提示词等内容，只在用户明确开启时写入）。
fn capture_raw(paths: &Paths, args: &Args, raw: &str) {
    let file = paths.capture_file(&args.instance_id);
    let Some(dir) = file.parent() else { return };
    if ensure_private_dir(dir).is_err() {
        return;
    }
    if fs::metadata(&file)
        .map(|m| m.len() > MAX_CAPTURE_BYTES)
        .unwrap_or(false)
    {
        let mut old = file.as_os_str().to_owned();
        old.push(".1");
        let _ = fs::rename(&file, old);
    }
    let input: Value = serde_json::from_str(raw).unwrap_or(Value::String(raw.to_string()));
    let line = serde_json::json!({ "ts": now_ms(), "event": args.event, "input": input })
        .to_string()
        + "\n";
    if let Ok(mut f) = OpenOptions::new().create(true).append(true).open(&file) {
        let _ = f.write_all(line.as_bytes());
        let _ = aistate_core::util::set_mode(&file, Some(0o600));
    }
}

fn record(args: &Args) {
    let Some(paths) = Paths::for_hook() else {
        return;
    };
    if paths.off_flag(&args.instance_id).exists() {
        return;
    }
    let Some(raw) = read_stdin() else { return };
    if paths.capture_flag(&args.instance_id).exists() {
        capture_raw(&paths, args, &raw);
    }
    let Ok(input) = serde_json::from_str::<Value>(&raw) else {
        return;
    };
    if !input.is_object() {
        return;
    }
    let opts = ProjectOptions {
        with_summary: !paths.no_summary_flag().exists(),
    };
    let Some(mut rec) = args
        .kind
        .project(&args.event, &input, &args.instance_id, now_ms(), &opts)
    else {
        return;
    };
    if args.kind == ToolKind::Codex
        && args.event == "PermissionRequest"
        && codex_review::automatic(&input)
    {
        rec.hint = Some(aistate_core::event::hint::AUTO_REVIEW.into());
        rec.approval = None;
    }
    #[cfg(target_os = "macos")]
    if args.kind == ToolKind::Codex
        && args.event == "PermissionRequest"
        && rec.hint.is_none()
        && rec.tool_name.as_deref() == Some("Bash")
    {
        rec.execution = aistate_core::codex_process::Execution::capture(&input);
    }
    let mut line = rec.to_line();
    if line.len() > spool::MAX_EVENT_BYTES {
        if let Some(a) = rec.approval.as_mut() {
            a.files.clear();
            a.summary = None;
        }
        line = rec.to_line();
    }
    let _ = spool::append(&paths.spool_file(&args.instance_id), line.as_bytes());
}

fn silent_output(kind: Option<ToolKind>) -> &'static str {
    kind.map(|k| k.spec().stdout_when_silent).unwrap_or("")
}

fn main() {
    // 不向 stderr 打印任何 panic 信息
    std::panic::set_hook(Box::new(|_| {}));
    let args = parse_args();
    let kind = args.as_ref().map(|a| a.kind);
    if let Some(args) = args {
        let _ = std::panic::catch_unwind(|| record(&args));
    } else {
        // 参数不对时也要把 stdin 读完，避免工具写入时出现管道错误
        let _ = std::io::copy(
            &mut std::io::stdin().take(MAX_INPUT_BYTES as u64),
            &mut std::io::sink(),
        );
    }
    let out = silent_output(kind);
    if !out.is_empty() {
        let mut stdout = std::io::stdout();
        let _ = writeln!(stdout, "{out}");
        let _ = stdout.flush();
    }
    std::process::exit(0);
}
