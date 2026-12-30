//! Codex emits PermissionRequest before both automatic and human review.
//! Only a matching turn_context may suppress a human-facing alert.
use serde_json::Value;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;

pub fn automatic(input: &Value) -> bool {
    let home = std::env::var_os("CODEX_HOME")
        .map(std::path::PathBuf::from)
        .or_else(|| aistate_core::paths::home_dir().map(|p| p.join(".codex")));
    home.and_then(|dir| lookup(input, &dir.join("sessions"))) == Some(true)
}

// Codex may split a long session into rollout-…-<session>_<segment UUID>.jsonl.
// Require an exact session boundary and reject arbitrary filename suffixes.
fn matches_rollout(name: &str, session: &str) -> bool {
    let Some(stem) = name
        .strip_prefix("rollout-")
        .and_then(|s| s.strip_suffix(".jsonl"))
    else {
        return false;
    };
    let suffix = format!("-{session}");
    if stem.ends_with(&suffix) {
        return true;
    }
    let Some((base, segment)) = stem.rsplit_once('_') else {
        return false;
    };
    base.ends_with(&suffix)
        && segment.len() == 36
        && segment.bytes().enumerate().all(|(i, c)| {
            if matches!(i, 8 | 13 | 18 | 23) {
                c == b'-'
            } else {
                c.is_ascii_hexdigit()
            }
        })
}

fn lookup(input: &Value, root: &Path) -> Option<bool> {
    let session = input["session_id"].as_str()?;
    let turn = input["turn_id"].as_str()?;
    let path = Path::new(input["transcript_path"].as_str()?)
        .canonicalize()
        .ok()?;
    let name = path.file_name()?.to_str()?;
    if session.is_empty()
        || turn.is_empty()
        || !matches_rollout(name, session)
        || !path.starts_with(root.canonicalize().ok()?)
        || !path.is_file()
    {
        return None;
    }

    // Bound work even for multi-hour sessions. Ignore incomplete leading records.
    const LIMIT: u64 = 4 * 1024 * 1024;
    let mut file = File::open(path).ok()?;
    let start = file.metadata().ok()?.len().saturating_sub(LIMIT);
    file.seek(SeekFrom::Start(start)).ok()?;
    let mut bytes = Vec::new();
    file.take(LIMIT).read_to_end(&mut bytes).ok()?;
    let mut lines = bytes.split(|b| *b == b'\n');
    if start != 0 {
        lines.next();
    }
    for line in lines.rev() {
        if line.len() > 128 * 1024
            || !String::from_utf8_lossy(&line[..line.len().min(256)]).contains("\"turn_context\"")
        {
            continue;
        }
        let Ok(record) = serde_json::from_slice::<Value>(line) else {
            continue;
        };
        if record["type"] == "turn_context" && record["payload"]["turn_id"] == turn {
            return Some(record["payload"]["approvals_reviewer"] == "auto_review");
        }
    }
    None
}
