//! 运行时目录约定（技术方案 5.2）。
//!
//! Hook 相关文件放在不含空格的目录下，以便写进各工具的 Hook 命令：
//! - macOS / Linux：`~/.aistate`
//! - Windows：`%LOCALAPPDATA%\AIState`
//!
//! 环境变量 `AISTATE_HOME` 可以覆盖根目录（测试和开发用）。

use std::env;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

/// 采集程序的文件名。
pub const HOOK_BIN_NAME: &str = if cfg!(windows) {
    "aistate-hook.exe"
} else {
    "aistate-hook"
};

/// 用户主目录。
pub fn home_dir() -> Option<PathBuf> {
    let var = if cfg!(windows) { "USERPROFILE" } else { "HOME" };
    env::var_os(var)
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Paths {
    root: PathBuf,
}

impl Paths {
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Paths { root: root.into() }
    }

    /// 默认根目录。
    pub fn default_root() -> Option<PathBuf> {
        if cfg!(windows) {
            env::var_os("LOCALAPPDATA")
                .map(PathBuf::from)
                .filter(|p| p.is_absolute())
                .map(|p| p.join("AIState"))
        } else {
            home_dir().map(|h| h.join(".aistate"))
        }
    }

    /// 命令行和常驻进程使用：`AISTATE_HOME` 优先，否则使用默认根目录。
    pub fn from_env() -> Option<Paths> {
        env_override().or_else(Self::default_root).map(Paths::new)
    }

    /// 采集程序使用：`AISTATE_HOME` 优先；否则如果程序位于 `<根目录>/bin/` 下，就以它推出根目录；
    /// 再否则使用默认根目录。这样 AI 工具调用 Hook 时不需要任何环境变量。
    pub fn for_hook() -> Option<Paths> {
        if let Some(p) = env_override() {
            return Some(Paths::new(p));
        }
        if let Ok(exe) = env::current_exe() {
            if let Some(bin) = exe.parent() {
                if bin.file_name().map(|n| n == "bin").unwrap_or(false) {
                    if let Some(root) = bin.parent() {
                        return Some(Paths::new(root));
                    }
                }
            }
        }
        Self::default_root().map(Paths::new)
    }

    pub fn root(&self) -> &Path {
        &self.root
    }
    pub fn bin_dir(&self) -> PathBuf {
        self.root.join("bin")
    }
    pub fn hook_bin(&self) -> PathBuf {
        self.bin_dir().join(HOOK_BIN_NAME)
    }
    pub fn spool_dir(&self, instance_id: &str) -> PathBuf {
        self.root.join("spool").join(instance_id)
    }
    pub fn spool_file(&self, instance_id: &str) -> PathBuf {
        self.spool_dir(instance_id).join("events.spool")
    }
    pub fn run_dir(&self) -> PathBuf {
        self.root.join("run")
    }
    /// 存在即表示该实例的采集开关已关闭（T-07、T-08）。
    pub fn off_flag(&self, instance_id: &str) -> PathBuf {
        self.run_dir().join("off").join(instance_id)
    }
    /// 存在即表示用户关闭了操作摘要（D-15）。
    pub fn no_summary_flag(&self) -> PathBuf {
        self.run_dir().join("no-summary")
    }
    /// 存在即表示该实例开启了原始输入采集（M0 实测用）。
    pub fn capture_flag(&self, instance_id: &str) -> PathBuf {
        self.run_dir().join("capture").join(instance_id)
    }
    pub fn capture_file(&self, instance_id: &str) -> PathBuf {
        self.root
            .join("capture")
            .join(instance_id)
            .join("raw.jsonl")
    }
    pub fn config_dir(&self) -> PathBuf {
        self.root.join("config")
    }
    pub fn instances_file(&self) -> PathBuf {
        self.config_dir().join("instances.json")
    }
}

fn env_override() -> Option<PathBuf> {
    env::var_os("AISTATE_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
}

/// 展开 `~`（以及 Windows 上的 `%VAR%`），并去掉首尾空格和末尾分隔符。
pub fn expand_user(input: &str) -> PathBuf {
    let mut s = input.trim().to_string();
    if cfg!(windows) {
        s = expand_percent_vars(&s);
    }
    if s == "~" {
        if let Some(h) = home_dir() {
            return h;
        }
    }
    if let Some(rest) = s.strip_prefix("~/").or_else(|| s.strip_prefix("~\\")) {
        if let Some(h) = home_dir() {
            return h.join(trim_trailing_separators(rest));
        }
    }
    PathBuf::from(trim_trailing_separators(&s))
}

fn trim_trailing_separators(s: &str) -> &str {
    let trimmed = s.trim_end_matches(['/', '\\']);
    if trimmed.is_empty() || trimmed.ends_with(':') {
        // 保留根目录（"/"、"C:\"）
        s
    } else {
        trimmed
    }
}

fn expand_percent_vars(s: &str) -> String {
    let mut out = String::new();
    let mut rest = s;
    while let Some(start) = rest.find('%') {
        out.push_str(&rest[..start]);
        let after = &rest[start + 1..];
        match after.find('%') {
            Some(end) => {
                let name = &after[..end];
                match env::var(name) {
                    Ok(v) if !name.is_empty() => out.push_str(&v),
                    _ => {
                        out.push('%');
                        out.push_str(name);
                        out.push('%');
                    }
                }
                rest = &after[end + 1..];
            }
            None => {
                out.push('%');
                rest = after;
            }
        }
    }
    out.push_str(rest);
    out
}

/// 用 `~` 缩写主目录，便于界面展示。
pub fn display_with_tilde(path: &Path) -> String {
    if let Some(home) = home_dir() {
        if let Ok(rest) = path.strip_prefix(&home) {
            if rest.as_os_str().is_empty() {
                return "~".into();
            }
            let sep = std::path::MAIN_SEPARATOR;
            return format!("~{sep}{}", rest.display());
        }
    }
    path.display().to_string()
}

/// 比较两个路径是否指向同一位置，包括使用不同大小写规则的 macOS 卷（T-34）。
pub fn same_path(a: &Path, b: &Path) -> bool {
    #[cfg(target_os = "macos")]
    {
        use std::os::unix::fs::MetadataExt;
        if let (Ok(a), Ok(b)) = (fs::metadata(a), fs::metadata(b)) {
            return (a.dev(), a.ino()) == (b.dev(), b.ino());
        }
    }
    if cfg!(windows) {
        a.to_string_lossy().to_lowercase() == b.to_string_lossy().to_lowercase()
    } else {
        a == b
    }
}

/// 创建只允许当前用户访问的目录。
pub fn ensure_private_dir(dir: &Path) -> io::Result<()> {
    fs::create_dir_all(dir)?;
    crate::util::set_mode(dir, Some(0o700))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn expand_tilde() {
        let home = home_dir().unwrap();
        assert_eq!(expand_user("~"), home);
        assert_eq!(expand_user(" ~/.codex/ "), home.join(".codex"));
        assert_eq!(expand_user("/tmp/x/"), PathBuf::from("/tmp/x"));
        assert_eq!(expand_user("/"), PathBuf::from("/"));
    }

    #[test]
    fn tilde_display() {
        let home = home_dir().unwrap();
        assert_eq!(
            display_with_tilde(&home.join(".codex")),
            Path::new("~").join(".codex").to_string_lossy()
        );
    }

    #[test]
    fn layout() {
        let p = Paths::new("/r");
        assert_eq!(p.hook_bin(), PathBuf::from("/r/bin").join(HOOK_BIN_NAME));
        assert_eq!(
            p.spool_file("i1"),
            PathBuf::from("/r/spool/i1/events.spool")
        );
        assert_eq!(p.off_flag("i1"), PathBuf::from("/r/run/off/i1"));
    }
}
