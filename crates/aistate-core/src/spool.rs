//! 本地事件队列（D-14、D-20）。
//!
//! - 写入：加锁追加一行；单条不超过 16KB；文件超过 512KB 时轮转为 `.1`。
//! - 读取：记录文件标识和读取位置，只读新增的完整行；能处理轮转和截断。

use crate::paths::ensure_private_dir;
use crate::util::{set_mode, sha256_hex, FileLock};
use serde::{Deserialize, Serialize};
use std::fs::{self, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;

pub const MAX_SPOOL_BYTES: u64 = 512 * 1024;
pub const MAX_EVENT_BYTES: usize = 16 * 1024;
const LOCK_WAIT: Duration = Duration::from_millis(1500);
const LOCK_STALE: Duration = Duration::from_secs(10);
const CURSOR_CHECK_BYTES: usize = 64;

fn rotated_path(path: &Path) -> PathBuf {
    let mut s = path.as_os_str().to_owned();
    s.push(".1");
    PathBuf::from(s)
}

fn lock_path(path: &Path) -> PathBuf {
    let mut s = path.as_os_str().to_owned();
    s.push(".lock");
    PathBuf::from(s)
}

/// 追加一行（`line` 需以换行结尾）。成功返回 true；超限、拿不到锁或出错返回 false。
pub fn append(path: &Path, line: &[u8]) -> bool {
    append_with_limit(path, line, MAX_SPOOL_BYTES).unwrap_or(false)
}

pub fn append_with_limit(path: &Path, line: &[u8], max_bytes: u64) -> io::Result<bool> {
    if line.is_empty() || line.len() > MAX_EVENT_BYTES || line.len() as u64 > max_bytes {
        return Ok(false);
    }
    let dir = path.parent().ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            if crate::english_diagnostics() {
                "Invalid queue path"
            } else {
                "队列路径无效"
            },
        )
    })?;
    ensure_private_dir(dir)?;
    let Some(_lock) = FileLock::acquire(&lock_path(path), LOCK_WAIT, LOCK_STALE)? else {
        return Ok(false);
    };
    if let Ok(meta) = fs::symlink_metadata(path) {
        if !meta.is_file() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                if crate::english_diagnostics() {
                    "Queue path is not a regular file"
                } else {
                    "队列文件不是普通文件"
                },
            ));
        }
        if meta.len() + line.len() as u64 > max_bytes {
            let rotated = rotated_path(path);
            let _ = fs::remove_file(&rotated);
            fs::rename(path, &rotated)?;
        }
    }
    let mut f = OpenOptions::new().create(true).append(true).open(path)?;
    f.write_all(line)?;
    drop(f);
    set_mode(path, Some(0o600))?;
    Ok(true)
}

/// Use the open segment handle so a concurrent rename cannot change its identity.
fn file_id(file: &fs::File) -> io::Result<u64> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        Ok(file.metadata()?.ino())
    }
    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawHandle;
        use windows_sys::Win32::Storage::FileSystem::{
            GetFileInformationByHandle, BY_HANDLE_FILE_INFORMATION,
        };

        // Creation times can match across rapid rotations. Both segments live
        // in the same directory, so the volume-local file index is sufficient.
        let mut info = BY_HANDLE_FILE_INFORMATION::default();
        // SAFETY: file keeps the handle alive and info is writable for the call.
        if unsafe { GetFileInformationByHandle(file.as_raw_handle(), &mut info) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok((u64::from(info.nFileIndexHigh) << 32) | u64::from(info.nFileIndexLow))
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = file;
        Ok(0)
    }
}

#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq, Eq)]
pub struct Cursor {
    pub file_id: Option<u64>,
    pub offset: u64,
    #[serde(default)]
    boundary_digest: Option<String>,
}

/// 增量读取器。
#[derive(Debug, Clone)]
pub struct SpoolReader {
    path: PathBuf,
    cursor: Cursor,
}

impl SpoolReader {
    /// 从头读。
    pub fn from_start(path: impl Into<PathBuf>) -> Self {
        SpoolReader {
            path: path.into(),
            cursor: Cursor::default(),
        }
    }

    /// Start with the oldest retained events, including the previous segment after a restart.
    pub fn from_retained(path: impl Into<PathBuf>) -> Self {
        let path = path.into();
        let cursor = Cursor {
            file_id: fs::File::open(rotated_path(&path))
                .and_then(|file| file_id(&file))
                .ok(),
            ..Cursor::default()
        };
        Self { path, cursor }
    }

    /// 从当前末尾开始，只读之后的新事件。
    pub fn from_end(path: impl Into<PathBuf>) -> Self {
        let path = path.into();
        let cursor = fs::File::open(&path)
            .or_else(|_| fs::File::open(rotated_path(&path)))
            .and_then(|mut file| {
                let meta = file.metadata()?;
                Ok(Cursor {
                    file_id: Some(file_id(&file)?),
                    offset: meta.len(),
                    boundary_digest: boundary_digest(&mut file, meta.len())?,
                })
            })
            .unwrap_or_default();
        SpoolReader { path, cursor }
    }

    pub fn with_cursor(path: impl Into<PathBuf>, cursor: Cursor) -> Self {
        SpoolReader {
            path: path.into(),
            cursor,
        }
    }

    pub fn cursor(&self) -> &Cursor {
        &self.cursor
    }

    /// 读取新增的完整行。
    pub fn read_new(&mut self) -> io::Result<Vec<String>> {
        let current = open_if_present(&self.path)?;
        let mut cursor = self.cursor.clone();
        let mut lines = Vec::new();
        let current_id = current.as_ref().map(|(id, _)| *id);
        if cursor.file_id.is_some() && cursor.file_id != current_id {
            // The current segment may be absent between rename and append.
            if let Some((id, mut file)) = open_if_present(&rotated_path(&self.path))? {
                if Some(id) != current_id {
                    lines.extend(read_segment(&mut file, id, &mut cursor)?);
                }
            }
        }
        if let Some((id, mut file)) = current {
            lines.extend(read_segment(&mut file, id, &mut cursor)?);
        }
        self.cursor = cursor;
        Ok(lines)
    }
}

fn open_if_present(path: &Path) -> io::Result<Option<(u64, fs::File)>> {
    match fs::File::open(path) {
        Ok(file) => Ok(Some((file_id(&file)?, file))),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

fn read_segment(file: &mut fs::File, id: u64, cursor: &mut Cursor) -> io::Result<Vec<String>> {
    let len = file.metadata()?.len();
    let can_resume = cursor.file_id == Some(id)
        && cursor.offset <= len
        && (cursor.boundary_digest.is_none()
            || cursor.boundary_digest == boundary_digest(file, cursor.offset)?);
    let start = if can_resume { cursor.offset } else { 0 };
    let (lines, consumed) = read_lines_from(file, start)?;
    let offset = start + consumed;
    let digest = if can_resume && consumed == 0 {
        cursor.boundary_digest.clone()
    } else {
        boundary_digest(file, offset)?
    };
    *cursor = Cursor {
        file_id: Some(id),
        offset,
        boundary_digest: digest,
    };
    Ok(lines)
}

fn boundary_digest(file: &mut fs::File, offset: u64) -> io::Result<Option<String>> {
    if offset == 0 {
        return Ok(None);
    }
    let start = offset.saturating_sub(CURSOR_CHECK_BYTES as u64);
    file.seek(SeekFrom::Start(start))?;
    let mut bytes = [0; CURSOR_CHECK_BYTES];
    let boundary = &mut bytes[..(offset - start) as usize];
    file.read_exact(boundary)?;
    Ok(Some(sha256_hex(boundary)))
}

/// 读取新增的完整行，返回行和消耗的字节数。
fn read_lines_from(f: &mut fs::File, offset: u64) -> io::Result<(Vec<String>, u64)> {
    f.seek(SeekFrom::Start(offset))?;
    let mut buf = Vec::new();
    f.read_to_end(&mut buf)?;
    let Some(last_nl) = buf.iter().rposition(|b| *b == b'\n') else {
        return Ok((Vec::new(), 0));
    };
    let complete = &buf[..=last_nl];
    let lines = complete
        .split(|b| *b == b'\n')
        .filter(|l| !l.is_empty())
        .map(|l| String::from_utf8_lossy(l).into_owned())
        .collect();
    Ok((lines, complete.len() as u64))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn append_and_incremental_read() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("s/events.spool");
        assert!(append(&p, b"{\"a\":1}\n"));
        let mut r = SpoolReader::from_start(&p);
        assert_eq!(r.read_new().unwrap(), vec!["{\"a\":1}"]);
        assert!(r.read_new().unwrap().is_empty());
        assert!(append(&p, b"{\"a\":2}\n"));
        assert_eq!(r.read_new().unwrap(), vec!["{\"a\":2}"]);
        #[cfg(unix)]
        assert_eq!(crate::util::file_mode(&p), Some(0o600));
    }

    #[test]
    fn partial_line_waits_for_newline() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("events.spool");
        fs::write(&p, b"one\ntw").unwrap();
        let mut r = SpoolReader::from_start(&p);
        assert_eq!(r.read_new().unwrap(), vec!["one"]);
        let mut f = OpenOptions::new().append(true).open(&p).unwrap();
        f.write_all(b"o\n").unwrap();
        assert_eq!(r.read_new().unwrap(), vec!["two"]);
    }

    #[test]
    fn rotation_does_not_lose_lines() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("events.spool");
        let mut r = SpoolReader::from_start(&p);
        let mut all = Vec::new();
        for i in 0..10 {
            let line = format!("{{\"n\":{i:04}}}\n");
            assert!(append_with_limit(&p, line.as_bytes(), 40).unwrap());
            if i % 3 == 0 {
                all.extend(r.read_new().unwrap());
            }
        }
        all.extend(r.read_new().unwrap());
        // At most one rotation occurs between reads. No event may be skipped or repeated.
        assert!(rotated_path(&p).exists());
        let expected: Vec<_> = (0..10).map(|i| format!("{{\"n\":{i:04}}}")).collect();
        assert_eq!(all, expected);
        assert!(r.read_new().unwrap().is_empty());
    }

    #[test]
    fn single_rotation_between_reads_is_lossless() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("events.spool");
        append_with_limit(&p, b"aaaa\n", 12).unwrap();
        let mut r = SpoolReader::from_start(&p);
        assert_eq!(r.read_new().unwrap(), vec!["aaaa"]);
        append_with_limit(&p, b"bbbb\n", 12).unwrap(); // 10 字节
        append_with_limit(&p, b"cccc\n", 12).unwrap(); // 轮转
        assert_eq!(r.read_new().unwrap(), vec!["bbbb", "cccc"]);
    }

    #[test]
    fn truncation_restarts() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("events.spool");
        fs::write(&p, b"one\ntwo\n").unwrap();
        let mut r = SpoolReader::from_start(&p);
        r.read_new().unwrap();
        fs::write(&p, b"x\n").unwrap();
        assert_eq!(r.read_new().unwrap(), vec!["x"]);
    }

    #[test]
    fn overwrite_past_previous_offset_restarts() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("events.spool");
        fs::write(&path, b"one\ntwo\n").unwrap();
        let mut reader = SpoolReader::from_start(&path);
        assert_eq!(reader.read_new().unwrap(), ["one", "two"]);
        fs::write(&path, b"different\nlonger\n").unwrap();
        assert_eq!(reader.read_new().unwrap(), ["different", "longer"]);
    }

    #[test]
    fn retained_replay_works_during_rotation_gap() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("events.spool");
        fs::write(rotated_path(&path), b"previous\n").unwrap();
        let mut reader = SpoolReader::from_retained(&path);
        assert_eq!(reader.read_new().unwrap(), ["previous"]);
        assert!(reader.read_new().unwrap().is_empty());
        fs::write(&path, b"current\n").unwrap();
        assert_eq!(reader.read_new().unwrap(), ["current"]);
    }

    #[test]
    fn oversized_line_rejected() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("events.spool");
        let big = vec![b'x'; MAX_EVENT_BYTES + 1];
        assert!(!append(&p, &big));
    }

    #[test]
    fn from_end_skips_history() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("events.spool");
        append(&p, b"old\n");
        let mut r = SpoolReader::from_end(&p);
        append(&p, b"new\n");
        assert_eq!(r.read_new().unwrap(), vec!["new"]);
    }

    #[test]
    fn concurrent_writers() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("events.spool");
        let handles: Vec<_> = (0..8)
            .map(|t| {
                let p = p.clone();
                std::thread::spawn(move || {
                    for i in 0..25 {
                        assert!(append(&p, format!("{t}-{i}\n").as_bytes()));
                    }
                })
            })
            .collect();
        for h in handles {
            h.join().unwrap();
        }
        let lines = SpoolReader::from_start(&p).read_new().unwrap();
        assert_eq!(lines.len(), 200);
    }
}
