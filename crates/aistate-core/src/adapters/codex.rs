//! Codex 适配器（命令行版和桌面版共用 `$CODEX_HOME/hooks.json`）。
//!
//! 依据：Codex Hooks 官方文档；本机 `~/.codex/hooks.json`。
//! - Codex 没有 Notification 事件；AI 提问通过 `request_user_input` 工具出现在 PreToolUse 中。
//! - SessionEnd、Interrupt 的超时最多 3 秒。
//! - Hook 按定义的哈希信任，新增或修改后要在 `/hooks` 中审阅（接入步骤“在 Codex 确认”）。

use super::common::{base_record, ProjectOptions};
use super::{
    AdapterSpec, HookEventSpec, OnboardingStep, StdKind, StepId, ToolKind,
    APPROVAL_HOOK_TIMEOUT_SECS,
};
use crate::event::HookRecord;
use serde_json::Value;

const fn ev(name: &'static str, timeout_secs: u32) -> HookEventSpec {
    HookEventSpec {
        name,
        timeout_secs,
        matcher: None,
    }
}

pub(super) static SPEC: AdapterSpec = AdapterSpec {
    kind: ToolKind::Codex,
    display_name: "Codex",
    hook_file: "hooks.json",
    signature_files: &["config.toml", "auth.json", "hooks.json"],
    events: &[
        ev("SessionStart", 10),
        ev("SessionEnd", 3),
        ev("UserPromptSubmit", 10),
        ev("PreToolUse", 10),
        ev("PostToolUse", 10),
        ev("PermissionRequest", APPROVAL_HOOK_TIMEOUT_SECS),
        ev("SubagentStart", 10),
        ev("SubagentStop", 10),
        ev("Stop", 10),
        ev("Interrupt", 3),
    ],
    stdout_when_silent: "",
    onboarding: &[
        OnboardingStep {
            id: StepId::Enable,
            title: "启用",
            detail: "写入 AIState 的 Hook。",
        },
        OnboardingStep {
            id: StepId::ConfirmInTool,
            title: "在 Codex 确认",
            detail: "在 Codex 的钩子设置中审阅并信任 AIState 的 Hook：命令行版输入 /hooks，桌面版打开「设置 > Hooks」。未审阅时 Codex 会跳过采集。",
        },
        OnboardingStep {
            id: StepId::FirstEvent,
            title: "收到真实状态",
            detail: "重新打开 Codex 会话，开始一次任务。收到第一条真实事件后自动验证。",
        },
    ],
    confirm_help: "1. 打开 Codex 命令行，输入 /hooks；桌面版在输入框旁选择 Review hooks，或打开「设置 > Hooks」。\n2. 找到命令中包含 aistate-hook 的条目，查看命令和来源。\n3. 选择信任（Trust）。也可以在启动提示 Hooks need review 中选择 Review hooks。\n4. 重新打开会话并开始一次任务，AIState 收到事件后会自动标记为已验证。",
};

fn is_question_tool(name: &str) -> bool {
    let n = name.to_ascii_lowercase();
    n == "request_user_input" || n == "request_user_input_async" || n.ends_with("askuserquestion")
}

pub(super) fn project(
    event: &str,
    input: &Value,
    instance_id: &str,
    now_ms: i64,
    opts: &ProjectOptions,
) -> Option<HookRecord> {
    let mut record = base_record("codex", event, input, instance_id, now_ms, opts)?;
    // Classify before discarding the absolute path. Only the category enters the spool.
    let home = std::env::var_os("CODEX_HOME")
        .map(std::path::PathBuf::from)
        .filter(|path| path.is_absolute())
        .or_else(|| crate::paths::home_dir().map(|home| home.join(".codex")));
    let cwd = input
        .get("cwd")
        .and_then(Value::as_str)
        .map(std::path::Path::new);
    let maintenance = matches!(
        input.get("source").and_then(Value::as_str),
        Some("memory_consolidation" | "memory_generation")
    ) || matches!(cwd.zip(home), Some((dir, root)) if dir.starts_with(root.join("memories")));
    if maintenance {
        record.source_variant = Some("internal".into());
    } else if record.cwd_name.as_deref() == Some("memories") {
        record.source_variant = Some("workspace".into());
    }
    Some(record)
}

pub(super) fn normalize(rec: &HookRecord) -> StdKind {
    let tool = rec.tool_name.as_deref().unwrap_or("");
    match rec.event.as_str() {
        "SessionStart" => StdKind::SessionStarted,
        "UserPromptSubmit" => StdKind::PromptSubmitted,
        "PreToolUse" if is_question_tool(tool) => StdKind::WaitingReply,
        "PreToolUse" => StdKind::ToolStarted,
        "PostToolUse" => StdKind::ToolFinished {
            ok: rec.tool_outcome.as_deref() != Some("failed"),
        },
        "PermissionRequest" if rec.hint.as_deref() == Some(crate::event::hint::AUTO_REVIEW) => {
            StdKind::Ignored
        }
        "PermissionRequest" => StdKind::ApprovalRequested,
        "Stop" => match rec.final_stop_reason.as_deref() {
            Some("error") | Some("failed") => StdKind::TurnFailed,
            Some("cancelled") | Some("canceled") | Some("interrupted") => StdKind::Interrupted,
            _ => StdKind::TurnCompleted,
        },
        "Interrupt" => StdKind::Interrupted,
        "SessionEnd" => StdKind::SessionEnded,
        _ => StdKind::Ignored,
    }
}
