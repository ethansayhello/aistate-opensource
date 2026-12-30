//! AIState 核心库。
//!
//! - [`adapters`]：Codex、CodeBuddy、WorkBuddy 的适配器（默认目录、Hook 事件、字段投影、标准化）
//! - [`summary`]：授权请求的操作摘要与删除、移动、覆盖类操作识别
//! - [`spool`]：本地事件队列（追加写入、轮转、按读取位置增量读）
//! - [`state`]：会话状态机（一期：待确认提醒在后续事件到来时撤回）
//! - [`installer`]：Hook 写入、备份、移除、校验
//! - [`instances`]：工具实例注册表、目录校验、接入状态
//!
//! 一期不做远程确认：采集程序从不向 AI 工具返回授权决定。

pub mod adapters;
#[cfg(target_os = "macos")]
pub mod codex_process;
pub mod event;
pub mod installer;
pub mod instances;
pub mod paths;
pub mod spool;
pub mod state;
pub mod summary;
pub mod util;

pub use adapters::ToolKind;
pub use event::HookRecord;
pub use paths::Paths;

/// Set by the desktop client for each child process. Standalone CLI defaults to Chinese.
pub fn english_diagnostics() -> bool {
    std::env::var_os("AISTATE_UI_LANGUAGE").as_deref() == Some(std::ffi::OsStr::new("en"))
}
