//! 采集程序写入本地队列的事件记录（每行一条 JSON）。
//!
//! 只保留白名单字段（D-11）：不含提示词、命令内容、工具输出；工具参数只保存哈希。
//! 唯一的例外是授权请求的操作摘要（[`crate::summary::ApprovalView`]，D-15）。

use crate::summary::ApprovalView;
use serde::{Deserialize, Serialize};

pub const RECORD_VERSION: u32 = 1;

/// 适配器识别出的附加提示。
pub mod hint {
    /// AI 在对话中提问，等待用户回复（R-15）。
    pub const AUTO_REVIEW: &str = "auto_review";
    pub const ASK_USER: &str = "ask_user";
}

#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq)]
pub struct HookRecord {
    pub v: u32,
    /// 采集时间（Unix 毫秒）。
    pub ts: i64,
    /// 工具类型：`codex` / `codebuddy` / `workbuddy`。
    pub source: String,
    pub instance_id: String,
    /// 同一工具的不同形态，例如 CodeBuddy 的 `ide` / `cli`。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_variant: Option<String>,
    /// 工具原生的事件名，例如 `PreToolUse`。
    pub event: String,
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub call_id: Option<String>,
    /// 工具参数的 SHA-256（不保存参数本身）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_key: Option<String>,
    #[cfg(target_os = "macos")]
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub execution: Option<crate::codex_process::Execution>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub permission_mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notification_type: Option<String>,
    /// `accepted` / `answered` / `cancelled` / `failed`。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_outcome: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub final_stop_reason: Option<String>,
    /// 工作目录的最后一级目录名，作为项目名。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hint: Option<String>,
    /// 只在授权请求中出现：提醒用的操作摘要。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub approval: Option<ApprovalView>,
}

impl HookRecord {
    pub fn to_line(&self) -> String {
        let mut s = serde_json::to_string(self).unwrap_or_default();
        s.push('\n');
        s
    }

    pub fn from_line(line: &str) -> Option<HookRecord> {
        serde_json::from_str(line.trim_end()).ok()
    }
}
