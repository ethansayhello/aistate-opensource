//! 通用工具函数：时间、哈希、字符串截断、原子写入、文件锁。

use sha2::{Digest, Sha256};
use std::fmt::Write as _;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// 当前时间（Unix 毫秒）。
pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// SHA-256 十六进制字符串。
pub fn sha256_hex(data: &[u8]) -> String {
    let digest = Sha256::digest(data);
    let mut out = String::with_capacity(64);
    for b in digest {
        let _ = write!(out, "{b:02x}");
    }
    out
}

/// 按字符数截断，超长时以“…”结尾。
pub fn truncate_chars(s: &str, max: usize) -> String {
    if max == 0 {
        return String::new();
    }
    let mut chars = s.chars();
    let head: String = chars.by_ref().take(max).collect();
    if chars.next().is_none() {
        head
    } else {
        let mut cut: String = head.chars().take(max.saturating_sub(1)).collect();
        cut.push('…');
        cut
    }
}

/// 取路径最后一段（同时识别 `/` 和 `\`）。
pub fn last_segment(path: &str) -> Option<String> {
    path.split(['/', '\\'])
        .rev()
        .find(|s| !s.is_empty())
        .map(|s| s.to_string())
}

/// 生成随机十六进制串（时间、进程号、计数器的哈希，足够用于 ID 和临时文件名）。
pub fn random_hex(len: usize) -> String {
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let seed = format!(
        "{nanos}:{}:{}",
        std::process::id(),
        COUNTER.fetch_add(1, Ordering::Relaxed)
    );
    let mut hex = sha256_hex(seed.as_bytes());
    hex.truncate(len.min(64));
    hex
}

/// 原子写入：写临时文件、`fsync`、重命名覆盖。`mode` 只在 Unix 上生效。
pub fn atomic_write(path: &Path, bytes: &[u8], mode: Option<u32>) -> io::Result<()> {
    let dir = path.parent().ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            if crate::english_diagnostics() {
                "Path has no parent folder"
            } else {
                "路径没有上级目录"
            },
        )
    })?;
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "file".into());
    let tmp = dir.join(format!(".{name}.aistate-tmp-{}", random_hex(8)));
    let result = (|| {
        let mut f = OpenOptions::new().write(true).create_new(true).open(&tmp)?;
        f.write_all(bytes)?;
        f.sync_all()?;
        drop(f);
        set_mode(&tmp, mode)?;
        fs::rename(&tmp, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    result
}

/// 设置文件权限（仅 Unix）。
pub fn set_mode(path: &Path, mode: Option<u32>) -> io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Some(m) = mode {
            fs::set_permissions(path, fs::Permissions::from_mode(m))?;
        }
    }
    #[cfg(not(unix))]
    {
        let _ = (path, mode);
    }
    Ok(())
}

/// 读取文件权限（仅 Unix，其他平台返回 None）。
pub fn file_mode(path: &Path) -> Option<u32> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::metadata(path)
            .ok()
            .map(|m| m.permissions().mode() & 0o7777)
    }
    #[cfg(not(unix))]
    {
        let _ = path;
        None
    }
}

/// 基于“独占创建锁文件”的跨进程锁。超过 `stale` 的锁视为遗留并清除。
pub struct FileLock {
    path: PathBuf,
    token: String,
}

impl FileLock {
    /// 在 `wait` 时间内尝试获取锁；超时返回 `Ok(None)`。
    pub fn acquire(path: &Path, wait: Duration, stale: Duration) -> io::Result<Option<FileLock>> {
        let deadline = Instant::now() + wait;
        loop {
            match OpenOptions::new().write(true).create_new(true).open(path) {
                Ok(mut f) => {
                    let token = format!("{}:{}\n", std::process::id(), random_hex(16));
                    let _ = f.write_all(token.as_bytes());
                    return Ok(Some(FileLock {
                        path: path.to_path_buf(),
                        token,
                    }));
                }
                Err(e)
                    if e.kind() == io::ErrorKind::AlreadyExists
                        // Windows 上正在删除的锁文件会短暂返回“拒绝访问”
                        || (cfg!(windows) && e.kind() == io::ErrorKind::PermissionDenied) =>
                {
                    if let Ok(meta) = fs::symlink_metadata(path) {
                        let age = meta
                            .modified()
                            .ok()
                            .and_then(|m| SystemTime::now().duration_since(m).ok())
                            .unwrap_or_default();
                        if meta.is_file() && age > stale {
                            let _ = fs::remove_file(path);
                            continue;
                        }
                    }
                }
                Err(e) => return Err(e),
            }
            if Instant::now() >= deadline {
                return Ok(None);
            }
            std::thread::sleep(Duration::from_millis(5));
        }
    }
}

impl Drop for FileLock {
    fn drop(&mut self) {
        if let Ok(content) = fs::read_to_string(&self.path) {
            if content == self.token {
                let _ = fs::remove_file(&self.path);
            }
        }
    }
}

/// 把毫秒时长格式化为“3 分 43 秒”这类中文描述。
pub fn format_duration_zh(ms: i64) -> String {
    let secs = (ms.max(0) / 1000) as u64;
    let (h, m, s) = (secs / 3600, (secs % 3600) / 60, secs % 60);
    if h > 0 {
        format!("{h} 小时 {m} 分")
    } else if m > 0 {
        format!("{m} 分 {s} 秒")
    } else {
        format!("{s} 秒")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn truncate_keeps_short_strings() {
        assert_eq!(truncate_chars("abc", 5), "abc");
        assert_eq!(truncate_chars("abcdef", 4), "abc…");
        assert_eq!(truncate_chars("删除文件夹", 3), "删除…");
    }

    #[test]
    fn last_segment_handles_both_separators() {
        assert_eq!(
            last_segment("/Users/a/aistate/").as_deref(),
            Some("aistate")
        );
        assert_eq!(last_segment(r"C:\work\proj").as_deref(), Some("proj"));
        assert_eq!(last_segment(""), None);
    }

    #[test]
    fn lock_is_exclusive_and_released() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("x.lock");
        let a = FileLock::acquire(&p, Duration::from_millis(10), Duration::from_secs(10))
            .unwrap()
            .expect("first lock");
        let b = FileLock::acquire(&p, Duration::from_millis(20), Duration::from_secs(10)).unwrap();
        assert!(b.is_none());
        drop(a);
        assert!(!p.exists());
    }

    #[test]
    fn atomic_write_replaces_content() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("f.json");
        atomic_write(&p, b"one", Some(0o600)).unwrap();
        atomic_write(&p, b"two", Some(0o600)).unwrap();
        assert_eq!(fs::read_to_string(&p).unwrap(), "two");
        #[cfg(unix)]
        assert_eq!(file_mode(&p), Some(0o600));
    }

    #[test]
    fn duration_format() {
        assert_eq!(format_duration_zh(5_000), "5 秒");
        assert_eq!(format_duration_zh(223_000), "3 分 43 秒");
        assert_eq!(format_duration_zh(3_900_000), "1 小时 5 分");
    }
}
