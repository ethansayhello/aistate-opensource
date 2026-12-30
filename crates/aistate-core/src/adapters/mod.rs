//! 工具适配器（需求 T-20、技术方案 5.5）。
//!
//! 每个适配器声明：默认目录、特征文件、Hook 配置文件、注册的事件与超时、接入步骤与帮助文字、
//! 采集程序不返回决定时的输出，以及字段投影和标准化规则。新增工具只需要新增一个适配器。

mod claude_like;
mod codex;
mod common;

use crate::event::HookRecord;
use crate::paths::home_dir;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fmt;
use std::path::PathBuf;

pub use common::ProjectOptions;

/// 授权请求 Hook 的超时（秒）。
///
/// 一期采集程序立即返回，这个值不影响使用；但 Hook 定义一旦写入就不能再改（T-50），
/// 二期“一直等待远程确认”需要用到它。**正式发布前必须用 M0 实测的各工具上限替换。**
pub const APPROVAL_HOOK_TIMEOUT_SECS: u32 = 600;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize, PartialOrd, Ord)]
#[serde(rename_all = "lowercase")]
pub enum ToolKind {
    Codex,
    CodeBuddy,
    WorkBuddy,
}

impl ToolKind {
    pub const ALL: [ToolKind; 3] = [ToolKind::Codex, ToolKind::CodeBuddy, ToolKind::WorkBuddy];

    pub fn id(self) -> &'static str {
        match self {
            ToolKind::Codex => "codex",
            ToolKind::CodeBuddy => "codebuddy",
            ToolKind::WorkBuddy => "workbuddy",
        }
    }

    pub fn parse(s: &str) -> Option<ToolKind> {
        match s.trim().to_ascii_lowercase().as_str() {
            "codex" => Some(ToolKind::Codex),
            "codebuddy" => Some(ToolKind::CodeBuddy),
            "workbuddy" => Some(ToolKind::WorkBuddy),
            _ => None,
        }
    }

    pub fn spec(self) -> &'static AdapterSpec {
        match self {
            ToolKind::Codex => &codex::SPEC,
            ToolKind::CodeBuddy => &claude_like::CODEBUDDY,
            ToolKind::WorkBuddy => &claude_like::WORKBUDDY,
        }
    }

    pub fn display_name(self) -> &'static str {
        self.spec().display_name
    }

    /// 默认目录候选，按查找顺序排列（T-21）。
    pub fn default_dir_candidates(self) -> Vec<PathBuf> {
        let home = home_dir();
        let under_home = |name: &str| home.as_ref().map(|h| h.join(name));
        match self {
            ToolKind::Codex => {
                let mut v = Vec::new();
                if let Some(ch) = std::env::var_os("CODEX_HOME").map(PathBuf::from) {
                    if ch.is_absolute() {
                        v.push(ch);
                    }
                }
                v.extend(under_home(".codex"));
                v
            }
            ToolKind::CodeBuddy => under_home(".codebuddy").into_iter().collect(),
            ToolKind::WorkBuddy => [".workbuddy", ".workbuddy-ai"]
                .iter()
                .filter_map(|n| under_home(n))
                .collect(),
        }
    }

    /// 第一个存在的默认目录。
    pub fn find_default_dir(self) -> Option<PathBuf> {
        self.default_dir_candidates()
            .into_iter()
            .find(|p| p.is_dir())
    }

    /// 把 AI 工具传来的 stdin 投影为白名单记录；不需要记录时返回 None。
    pub fn project(
        self,
        event: &str,
        input: &Value,
        instance_id: &str,
        now_ms: i64,
        opts: &ProjectOptions,
    ) -> Option<HookRecord> {
        if !self.spec().events.iter().any(|e| e.name == event) {
            return None;
        }
        match self {
            ToolKind::Codex => codex::project(event, input, instance_id, now_ms, opts),
            ToolKind::CodeBuddy | ToolKind::WorkBuddy => {
                claude_like::project(self, event, input, instance_id, now_ms, opts)
            }
        }
    }

    /// 把原生事件转换成标准事件。
    pub fn normalize(self, rec: &HookRecord) -> StdKind {
        match self {
            ToolKind::Codex => codex::normalize(rec),
            ToolKind::CodeBuddy | ToolKind::WorkBuddy => claude_like::normalize(rec),
        }
    }
}

impl fmt::Display for ToolKind {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.display_name())
    }
}

/// 要注册的一个 Hook 事件。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HookEventSpec {
    pub name: &'static str,
    pub timeout_secs: u32,
    pub matcher: Option<&'static str>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StepId {
    /// 启用（写入 Hook）
    Enable,
    /// 在工具中审阅并信任 Hook（Codex、CodeBuddy）
    ConfirmInTool,
    /// 重新打开原软件（WorkBuddy）
    RestartApp,
    /// 收到真实状态
    FirstEvent,
}

/// 接入步骤（T-48）。
#[derive(Debug, Clone, Copy)]
pub struct OnboardingStep {
    pub id: StepId,
    pub title: &'static str,
    pub detail: &'static str,
}

#[derive(Debug)]
pub struct AdapterSpec {
    pub kind: ToolKind,
    pub display_name: &'static str,
    /// Hook 配置文件名（相对配置目录）。两种格式都是 `{"hooks": {...}}`。
    pub hook_file: &'static str,
    /// 用来判断"这个目录是不是该工具的配置目录"（T-33）。
    pub signature_files: &'static [&'static str],
    pub events: &'static [HookEventSpec],
    /// 不返回决定时写到 stdout 的内容。
    pub stdout_when_silent: &'static str,
    pub onboarding: &'static [OnboardingStep],
    /// "怎样在 X 完成确认？"
    pub confirm_help: &'static str,
}

impl AdapterSpec {
    pub fn has_step(&self, id: StepId) -> bool {
        self.onboarding.iter().any(|s| s.id == id)
    }
}

/// 标准事件（技术方案 5.6）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StdKind {
    SessionStarted,
    PromptSubmitted,
    ToolStarted,
    ToolFinished {
        ok: bool,
    },
    ApprovalRequested,
    WaitingReply,
    TurnCompleted,
    TurnFailed,
    Interrupted,
    SessionEnded,
    /// 空闲提醒不代表工作事件，也不应该刷新最后活动时间。
    IdleReminder,
    /// 子代理事件等不影响会话状态的事件。
    Ignored,
}

#[cfg(test)]
mod tests;
