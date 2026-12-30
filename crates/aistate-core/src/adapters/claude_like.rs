//! CodeBuddy、WorkBuddy 适配器（Hook 格式兼容 Claude Code）。
//!
//! - CodeBuddy IDE 和命令行版共用 `~/.codebuddy/settings.json`；IDE 传给 Hook 的工具名是
//!   `execute_command` 这类风格，据此区分来源。
//! - CodeBuddy 会把部分事件的非 JSON 输出加进模型上下文，所以不返回决定时什么都不输出。
//! - WorkBuddy 的 `permission_prompt` 通知若是“needs your permission to use AskUserQuestion”，
//!   实际是 AI 在对话中提问，不是授权请求。

use super::common::{base_record, str_field, ProjectOptions};
use super::{
    AdapterSpec, HookEventSpec, OnboardingStep, StdKind, StepId, ToolKind,
    APPROVAL_HOOK_TIMEOUT_SECS,
};
use crate::event::{hint, HookRecord};
use crate::util::truncate_chars;
use serde_json::Value;

const fn ev(name: &'static str, timeout_secs: u32) -> HookEventSpec {
    HookEventSpec {
        name,
        timeout_secs,
        matcher: None,
    }
}
const fn ev_m(name: &'static str, timeout_secs: u32, matcher: &'static str) -> HookEventSpec {
    HookEventSpec {
        name,
        timeout_secs,
        matcher: Some(matcher),
    }
}

pub(super) static CODEBUDDY: AdapterSpec = AdapterSpec {
    kind: ToolKind::CodeBuddy,
    display_name: "CodeBuddy",
    hook_file: "settings.json",
    signature_files: &["settings.json", "codebuddy.db", "models.json"],
    events: &[
        ev("SessionStart", 10),
        ev("SessionEnd", 3),
        ev("UserPromptSubmit", 10),
        ev("PreToolUse", 10),
        ev("PostToolUse", 10),
        ev("PostToolUseFailure", 10),
        ev("PermissionRequest", APPROVAL_HOOK_TIMEOUT_SECS),
        ev("Notification", 10),
        ev("Stop", 10),
        ev("StopFailure", 10),
        ev("SubagentStop", 10),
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
            title: "在 CodeBuddy 确认",
            detail: "命令行版：在 /hooks 面板中审查并应用 AIState 的 Hook；IDE：重新开启一个会话。",
        },
        OnboardingStep {
            id: StepId::FirstEvent,
            title: "收到真实状态",
            detail: "开始一次任务。收到第一条真实事件后自动验证。",
        },
    ],
    confirm_help: "1. 命令行版：启动 codebuddy，输入 /hooks，在面板中审查命令包含 aistate-hook 的条目并应用（外部修改的 Hook 需要审查后才生效）。\n2. IDE：关闭当前对话，新开一个会话，让新的 Hook 配置生效。\n3. 开始一次任务，AIState 收到事件后会自动标记为已验证。",
};

pub(super) static WORKBUDDY: AdapterSpec = AdapterSpec {
    kind: ToolKind::WorkBuddy,
    display_name: "WorkBuddy",
    hook_file: "settings.json",
    signature_files: &["settings.json", "argv.json", "device-id"],
    events: &[
        ev("SessionStart", 10),
        ev("SessionEnd", 10),
        ev("UserPromptSubmit", 10),
        ev_m("PreToolUse", 10, ".*"),
        ev_m("PostToolUse", 10, ".*"),
        ev("PostToolUseFailure", 10),
        ev("PermissionRequest", APPROVAL_HOOK_TIMEOUT_SECS),
        ev("Notification", 10),
        ev("Stop", 10),
        ev("FinalStop", 10),
        ev("StopFailure", 10),
    ],
    // 返回空 JSON 对象，由 WorkBuddy 继续处理原生审批流程。
    stdout_when_silent: "{}",
    onboarding: &[
        OnboardingStep {
            id: StepId::Enable,
            title: "启用",
            detail: "写入 AIState 的 Hook。",
        },
        OnboardingStep {
            id: StepId::RestartApp,
            title: "重新打开原软件",
            detail: "退出并重新打开 WorkBuddy，让新的 Hook 生效。",
        },
        OnboardingStep {
            id: StepId::FirstEvent,
            title: "收到真实状态",
            detail: "开始一次任务，AIState 会自动接收工作事件。",
        },
    ],
    confirm_help: "1. 完全退出 WorkBuddy（菜单栏中选择退出），再重新打开。\n2. 开始一次任务，AIState 收到事件后会自动标记为已验证。",
};

/// CodeBuddy IDE 风格的工具名。
const IDE_TOOL_NAMES: &[&str] = &[
    "execute_command",
    "write_to_file",
    "read_file",
    "replace_in_file",
    "list_dir",
    "search_content",
    "web_fetch",
    "web_search",
    "task",
];

fn variant_of(tool_name: Option<&str>) -> Option<String> {
    let t = tool_name?;
    if IDE_TOOL_NAMES.contains(&t) {
        Some("ide".into())
    } else if t
        .chars()
        .next()
        .map(|c| c.is_ascii_uppercase())
        .unwrap_or(false)
    {
        Some("cli".into())
    } else {
        None
    }
}

/// 从“X needs your permission to use Bash”中只提取工具名，不保存消息正文。
fn permission_tool_from_message(message: &str) -> Option<String> {
    let idx = message.find("permission to use ")?;
    let rest = message[idx + "permission to use ".len()..]
        .trim()
        .trim_end_matches('.')
        .trim();
    (!rest.is_empty() && !rest.contains(char::is_whitespace)).then(|| truncate_chars(rest, 128))
}

pub(super) fn project(
    kind: ToolKind,
    event: &str,
    input: &Value,
    instance_id: &str,
    now_ms: i64,
    opts: &ProjectOptions,
) -> Option<HookRecord> {
    if kind == ToolKind::CodeBuddy {
        let sub = input.get("agent_id").map(|v| !v.is_null()).unwrap_or(false)
            || input
                .get("parent_session_id")
                .map(|v| !v.is_null())
                .unwrap_or(false)
            || input.get("is_subagent").and_then(Value::as_bool) == Some(true);
        if sub {
            return None;
        }
    }
    let mut rec = base_record(kind.id(), event, input, instance_id, now_ms, opts)?;
    if kind == ToolKind::CodeBuddy {
        rec.source_variant = variant_of(rec.tool_name.as_deref());
    }
    if event == "Notification" && rec.notification_type.as_deref() == Some("permission_prompt") {
        if let Some(tool) = str_field(input, "message").and_then(permission_tool_from_message) {
            if tool == "AskUserQuestion" {
                rec.hint = Some(hint::ASK_USER.into());
            }
            if rec.tool_name.is_none() {
                rec.tool_name = Some(tool);
            }
        }
    }
    Some(rec)
}

fn is_question_tool(name: &str) -> bool {
    name.eq_ignore_ascii_case("AskUserQuestion")
        || name.eq_ignore_ascii_case("ask_followup_question")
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
        "PostToolUseFailure" => StdKind::ToolFinished { ok: false },
        "PermissionRequest" if is_question_tool(tool) => StdKind::WaitingReply,
        "PermissionRequest" => StdKind::ApprovalRequested,
        "Notification" => {
            if rec.hint.as_deref() == Some(hint::ASK_USER) {
                return StdKind::WaitingReply;
            }
            match rec.notification_type.as_deref() {
                Some("permission_prompt") => StdKind::ApprovalRequested,
                Some("idle_prompt") if rec.source == "workbuddy" => StdKind::IdleReminder,
                Some("idle_prompt") | Some("elicitation_dialog") | Some("agent_needs_input") => {
                    StdKind::WaitingReply
                }
                _ => StdKind::Ignored,
            }
        }
        "Stop" | "FinalStop" => match rec.final_stop_reason.as_deref() {
            Some("error") | Some("failed") => StdKind::TurnFailed,
            Some("cancelled") | Some("canceled") | Some("interrupted") => StdKind::Interrupted,
            _ => StdKind::TurnCompleted,
        },
        "StopFailure" => StdKind::TurnFailed,
        "SessionEnd" => StdKind::SessionEnded,
        _ => StdKind::Ignored,
    }
}
