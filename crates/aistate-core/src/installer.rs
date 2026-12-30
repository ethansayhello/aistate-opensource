//! Hook 写入、备份、移除、校验（T-15、T-16、T-44、T-46、T-50～T-54，技术方案 5.3）。
//!
//! 规则：
//! - 写入前备份为 `<文件>.aistate-backup-<UTC时间>.bak`；
//! - 只追加 AIState 的条目，保留其他工具和用户的 Hook，保持原有键顺序；
//! - 临时文件 + 原子替换，全程持有文件锁；格式错误时拒绝写入，原文件不动；
//! - 通过命令中的 `aistate-hook` 路径和 `--instance <ID>` 识别自己的条目，不在 JSON 里加自定义字段
//!   （以免改变 Codex 计算的 Hook 哈希）；
//! - Hook 命令和超时一经写入就不再修改（T-50）。

use crate::adapters::ToolKind;
use crate::util::{atomic_write, file_mode, FileLock};
use serde_json::{json, Map, Value};
use std::fmt;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::time::Duration;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlannedHook {
    pub event: &'static str,
    pub command: String,
    pub timeout_secs: u32,
    pub matcher: Option<&'static str>,
}

#[derive(Debug, Clone)]
pub struct HookPlan {
    pub kind: ToolKind,
    pub instance_id: String,
    pub file: PathBuf,
    pub hooks: Vec<PlannedHook>,
}

/// 生成某个工具实例要写入的 Hook。
pub fn plan(kind: ToolKind, config_dir: &Path, instance_id: &str, hook_bin: &Path) -> HookPlan {
    let spec = kind.spec();
    HookPlan {
        kind,
        instance_id: instance_id.to_string(),
        file: config_dir.join(spec.hook_file),
        hooks: spec
            .events
            .iter()
            .map(|e| PlannedHook {
                event: e.name,
                command: hook_command(hook_bin, kind, e.name, instance_id),
                timeout_secs: e.timeout_secs,
                matcher: e.matcher,
            })
            .collect(),
    }
}

/// Hook 命令：`<采集程序> <工具> <事件> --instance <ID>`。
pub fn hook_command(hook_bin: &Path, kind: ToolKind, event: &str, instance_id: &str) -> String {
    format!(
        "{} {} {} --instance {}",
        quote_path(hook_bin),
        kind.id(),
        event,
        instance_id
    )
}

/// 按 POSIX shell 规则给路径加引号（Windows 命令格式在 M6 实现）。
fn quote_path(p: &Path) -> String {
    let s = p.to_string_lossy();
    let safe = s
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || "/._-+:@%,=".contains(c));
    if safe && !s.is_empty() {
        s.into_owned()
    } else {
        format!("'{}'", s.replace('\'', "'\\''"))
    }
}

/// 判断一条 Hook 命令是否由 AIState 写入；给出 `instance_id` 时还要求属于该实例。
pub fn is_ours(command: &str, instance_id: Option<&str>) -> bool {
    if !command.contains("aistate-hook") {
        return false;
    }
    match instance_id {
        None => command.contains("--instance"),
        Some(id) => {
            let tokens: Vec<&str> = command.split_whitespace().collect();
            tokens
                .windows(2)
                .any(|w| w[0] == "--instance" && w[1] == id)
        }
    }
}

#[derive(Debug)]
pub enum InstallError {
    Io(io::Error),
    InvalidJson { file: PathBuf, message: String },
    NotObject(PathBuf),
    HooksNotObject(PathBuf),
    Locked(PathBuf),
}

impl fmt::Display for InstallError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if crate::english_diagnostics() {
            return match self {
                Self::Io(e) if e.kind() == io::ErrorKind::PermissionDenied => write!(
                    f,
                    "Permission denied while accessing the configuration file: {e}"
                ),
                Self::Io(e) => write!(f, "Could not read or write the configuration file: {e}"),
                Self::InvalidJson { file, message } => write!(
                    f,
                    "Invalid JSON in {} ({message}). No changes made.",
                    file.display()
                ),
                Self::NotObject(p) => write!(
                    f,
                    "Expected a JSON object in {}. No changes made.",
                    p.display()
                ),
                Self::HooksNotObject(p) => write!(
                    f,
                    "Expected hooks to be a JSON object in {}. No changes made.",
                    p.display()
                ),
                Self::Locked(p) => write!(
                    f,
                    "Another app is editing {}. Try again later.",
                    p.display()
                ),
            };
        }
        match self {
            InstallError::Io(e) => match e.kind() {
                io::ErrorKind::PermissionDenied => write!(f, "没有权限读写配置文件：{e}"),
                _ => write!(f, "读写配置文件失败：{e}"),
            },
            InstallError::InvalidJson { file, message } => {
                write!(
                    f,
                    "配置文件格式错误，未做任何修改：{}（{message}）",
                    file.display()
                )
            }
            InstallError::NotObject(p) => write!(
                f,
                "配置文件的顶层不是 JSON 对象，未做任何修改：{}",
                p.display()
            ),
            InstallError::HooksNotObject(p) => write!(
                f,
                "配置文件中的 hooks 不是 JSON 对象，未做任何修改：{}",
                p.display()
            ),
            InstallError::Locked(p) => {
                write!(f, "配置文件正被其他程序修改，请稍后重试：{}", p.display())
            }
        }
    }
}

impl std::error::Error for InstallError {}

impl From<io::Error> for InstallError {
    fn from(e: io::Error) -> Self {
        InstallError::Io(e)
    }
}

struct Loaded {
    root: Value,
    existed: bool,
    mode: Option<u32>,
}

fn load(file: &Path) -> Result<Loaded, InstallError> {
    let text = match fs::read_to_string(file) {
        Ok(t) => t,
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            return Ok(Loaded {
                root: json!({}),
                existed: false,
                mode: None,
            })
        }
        Err(e) => return Err(e.into()),
    };
    let text = text.trim_start_matches('\u{feff}');
    let root: Value = if text.trim().is_empty() {
        json!({})
    } else {
        serde_json::from_str(text).map_err(|e| InstallError::InvalidJson {
            file: file.to_path_buf(),
            message: e.to_string(),
        })?
    };
    if !root.is_object() {
        return Err(InstallError::NotObject(file.to_path_buf()));
    }
    if let Some(h) = root.get("hooks") {
        if !h.is_object() {
            return Err(InstallError::HooksNotObject(file.to_path_buf()));
        }
    }
    Ok(Loaded {
        root,
        existed: true,
        mode: file_mode(file),
    })
}

fn lock(file: &Path) -> Result<FileLock, InstallError> {
    let mut s = file.as_os_str().to_owned();
    s.push(".aistate.lock");
    FileLock::acquire(
        Path::new(&s),
        Duration::from_secs(3),
        Duration::from_secs(30),
    )?
    .ok_or_else(|| InstallError::Locked(file.to_path_buf()))
}

fn write_json(file: &Path, root: &Value, mode: Option<u32>) -> Result<(), InstallError> {
    let mut text =
        serde_json::to_string_pretty(root).map_err(|e| InstallError::Io(io::Error::other(e)))?;
    text.push('\n');
    atomic_write(file, text.as_bytes(), Some(mode.unwrap_or(0o600)))?;
    Ok(())
}

/// 备份文件路径：`<文件>.aistate-backup-<UTC时间>.bak`。
fn backup_path(file: &Path) -> PathBuf {
    let stamp = chrono::Utc::now().format("%Y%m%dT%H%M%SZ");
    let base = format!("{}.aistate-backup-{stamp}", file.display());
    let mut candidate = PathBuf::from(format!("{base}.bak"));
    let mut n = 2;
    while candidate.exists() {
        candidate = PathBuf::from(format!("{base}-{n}.bak"));
        n += 1;
    }
    candidate
}

fn make_backup(file: &Path, mode: Option<u32>) -> Result<PathBuf, InstallError> {
    let dest = backup_path(file);
    let bytes = fs::read(file)?;
    atomic_write(&dest, &bytes, Some(mode.unwrap_or(0o600)))?;
    Ok(dest)
}

/// 列出 AIState 为某个配置文件做的备份（新的在前）。
pub fn list_backups(file: &Path) -> Vec<PathBuf> {
    let (Some(dir), Some(name)) = (file.parent(), file.file_name()) else {
        return Vec::new();
    };
    let prefix = format!("{}.aistate-backup-", name.to_string_lossy());
    let mut v: Vec<PathBuf> = fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.file_name()
                .map(|n| {
                    let n = n.to_string_lossy();
                    n.starts_with(&prefix) && n.ends_with(".bak")
                })
                .unwrap_or(false)
        })
        .collect();
    v.sort();
    v.reverse();
    v
}

fn hooks_obj(root: &mut Value) -> &mut Map<String, Value> {
    let obj = root.as_object_mut().expect("已校验为对象");
    obj.entry("hooks")
        .or_insert_with(|| Value::Object(Map::new()))
        .as_object_mut()
        .expect("已校验为对象")
}

/// 在事件数组中查找某条命令：返回（分组序号，条目序号，条目）。
fn find_command<'a>(groups: &'a [Value], command: &str) -> Option<(usize, usize, &'a Value)> {
    groups.iter().enumerate().find_map(|(i, g)| {
        g.get("hooks")?
            .as_array()?
            .iter()
            .enumerate()
            .find_map(|(j, h)| {
                (h.get("command").and_then(Value::as_str) == Some(command)).then_some((i, j, h))
            })
    })
}

fn hook_entry(h: &PlannedHook) -> Value {
    json!({ "type": "command", "command": h.command, "timeout": h.timeout_secs })
}

fn group_entry(h: &PlannedHook) -> Value {
    let mut g = Map::new();
    if let Some(m) = h.matcher {
        g.insert("matcher".into(), Value::String(m.into()));
    }
    g.insert("hooks".into(), Value::Array(vec![hook_entry(h)]));
    Value::Object(g)
}

#[derive(Debug, Default, Clone, PartialEq)]
pub struct InstallReport {
    pub backup: Option<PathBuf>,
    pub added: Vec<&'static str>,
    pub repaired: Vec<&'static str>,
    pub already: Vec<&'static str>,
}

impl InstallReport {
    pub fn changed(&self) -> bool {
        !self.added.is_empty() || !self.repaired.is_empty()
    }
}

/// 写入 Hook。已存在且一致的条目不重复写；没有任何变化时不写文件、不备份。
pub fn install(plan: &HookPlan) -> Result<InstallReport, InstallError> {
    if let Some(dir) = plan.file.parent() {
        if !dir.is_dir() {
            return Err(InstallError::Io(io::Error::new(
                io::ErrorKind::NotFound,
                if crate::english_diagnostics() {
                    format!("Configuration folder not found: {}", dir.display())
                } else {
                    format!("配置目录不存在：{}", dir.display())
                },
            )));
        }
    }
    let _lock = lock(&plan.file)?;
    let Loaded {
        mut root,
        existed,
        mode,
    } = load(&plan.file)?;
    let mut report = InstallReport::default();
    {
        let hooks = hooks_obj(&mut root);
        for h in &plan.hooks {
            let arr = hooks
                .entry(h.event)
                .or_insert_with(|| Value::Array(Vec::new()));
            if !arr.is_array() {
                return Err(InstallError::HooksNotObject(plan.file.clone()));
            }
            let groups = arr.as_array_mut().unwrap();
            match find_command(groups, &h.command) {
                Some((i, j, existing)) => {
                    let same = existing.get("timeout").and_then(Value::as_u64)
                        == Some(h.timeout_secs as u64)
                        && existing.get("type").and_then(Value::as_str) == Some("command");
                    if same {
                        report.already.push(h.event);
                    } else {
                        groups[i]["hooks"][j] = hook_entry(h);
                        report.repaired.push(h.event);
                    }
                }
                None => {
                    groups.push(group_entry(h));
                    report.added.push(h.event);
                }
            }
        }
    }
    if !report.changed() {
        return Ok(report);
    }
    if existed {
        report.backup = Some(make_backup(&plan.file, mode)?);
    }
    write_json(&plan.file, &root, mode)?;
    Ok(report)
}

#[derive(Debug, Default, Clone, PartialEq)]
pub struct UninstallReport {
    pub backup: Option<PathBuf>,
    pub removed: usize,
}

/// 只删除某个实例写入的条目（T-46 第一种方式）。
pub fn uninstall(file: &Path, instance_id: &str) -> Result<UninstallReport, InstallError> {
    if !file.exists() {
        return Ok(UninstallReport::default());
    }
    let _lock = lock(file)?;
    let Loaded { mut root, mode, .. } = load(file)?;
    let mut removed = 0;
    if let Some(hooks) = root.get_mut("hooks").and_then(Value::as_object_mut) {
        let mut empty_events = Vec::new();
        for (event, arr) in hooks.iter_mut() {
            let Some(groups) = arr.as_array_mut() else {
                continue;
            };
            let before_groups = groups.len();
            let mut removed_here = 0;
            groups.retain_mut(|g| {
                let Some(items) = g.get_mut("hooks").and_then(Value::as_array_mut) else {
                    return true;
                };
                let before = items.len();
                items.retain(|h| {
                    !h.get("command")
                        .and_then(Value::as_str)
                        .map(|c| is_ours(c, Some(instance_id)))
                        .unwrap_or(false)
                });
                let n = before - items.len();
                removed_here += n;
                !(n > 0 && items.is_empty())
            });
            removed += removed_here;
            if removed_here > 0 && groups.is_empty() && before_groups > 0 {
                empty_events.push(event.clone());
            }
        }
        for e in empty_events {
            hooks.shift_remove(&e);
        }
    }
    if removed == 0 {
        return Ok(UninstallReport::default());
    }
    let backup = Some(make_backup(file, mode)?);
    write_json(file, &root, mode)?;
    Ok(UninstallReport { backup, removed })
}

/// 从备份恢复整个配置文件（T-46 第二种方式）。恢复前先备份当前文件。
pub fn restore_backup(file: &Path, backup: &Path) -> Result<Option<PathBuf>, InstallError> {
    let bytes = fs::read(backup)?;
    let _lock = lock(file)?;
    let mode = file_mode(file).or_else(|| file_mode(backup));
    let current_backup = if file.exists() {
        Some(make_backup(file, mode)?)
    } else {
        None
    };
    atomic_write(file, &bytes, Some(mode.unwrap_or(0o600)))?;
    Ok(current_backup)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Verify {
    Ok,
    FileMissing,
    Invalid(String),
    /// 一条都没有
    NotInstalled,
    /// 部分事件缺失
    Missing(Vec<&'static str>),
    /// 条目在，但超时或类型被改动
    Modified(Vec<&'static str>),
}

/// 校验 Hook 是否完整（T-53）。
pub fn verify(plan: &HookPlan) -> Verify {
    if !plan.file.exists() {
        return Verify::FileMissing;
    }
    let root = match load(&plan.file) {
        Ok(l) => l.root,
        Err(e) => return Verify::Invalid(e.to_string()),
    };
    let empty = Vec::new();
    let (mut missing, mut modified) = (Vec::new(), Vec::new());
    for h in &plan.hooks {
        let groups = root
            .get("hooks")
            .and_then(|x| x.get(h.event))
            .and_then(Value::as_array)
            .unwrap_or(&empty);
        match find_command(groups, &h.command) {
            None => missing.push(h.event),
            Some((_, _, e)) => {
                if e.get("timeout").and_then(Value::as_u64) != Some(h.timeout_secs as u64) {
                    modified.push(h.event);
                }
            }
        }
    }
    if missing.len() == plan.hooks.len() {
        Verify::NotInstalled
    } else if !missing.is_empty() {
        Verify::Missing(missing)
    } else if !modified.is_empty() {
        Verify::Modified(modified)
    } else {
        Verify::Ok
    }
}

fn snake_case(name: &str) -> String {
    let mut out = String::new();
    for (i, c) in name.chars().enumerate() {
        if c.is_ascii_uppercase() {
            if i > 0 {
                out.push('_');
            }
            out.push(c.to_ascii_lowercase());
        } else {
            out.push(c);
        }
    }
    out
}

/// Codex：只读检查 `config.toml` 中是否已有 AIState 各条目的信任记录（接入步骤“在 Codex 确认”）。
///
/// Codex 以 `[hooks.state."<hooks.json 路径>:<事件>:<分组序号>:<条目序号>"]` 记录 `trusted_hash`。
/// 返回 None 表示无法判断（例如 Hook 不在文件中）。键格式需在 M0 实测确认。
pub fn codex_trust_status(config_dir: &Path, plan: &HookPlan) -> Option<bool> {
    let root = load(&plan.file).ok()?.root;
    let config = match fs::read_to_string(config_dir.join("config.toml")) {
        Ok(c) => c,
        Err(_) => return Some(false),
    };
    let file_str = plan.file.to_string_lossy();
    for h in &plan.hooks {
        let groups = root.get("hooks")?.get(h.event)?.as_array()?;
        let (i, j, _) = find_command(groups, &h.command)?;
        let header = format!(
            "[hooks.state.\"{file_str}:{}:{i}:{j}\"]",
            snake_case(h.event)
        );
        let Some(pos) = config.find(&header) else {
            return Some(false);
        };
        let body = &config[pos + header.len()..];
        let section = body.split("\n[").next().unwrap_or("");
        if !section.contains("trusted_hash") {
            return Some(false);
        }
    }
    Some(true)
}

#[cfg(test)]
mod tests {
    use super::*;

    const EXISTING_HOOKS: &str = r#"{
  "enabledPlugins": {"a": true},
  "hooks": {
    "SessionStart": [
      {"matcher": "", "hooks": [{"type": "command", "command": "'/Users/u/.codebuddy/hooks/user-hook.sh'", "timeout": 5}]},
      {"hooks": [{"type": "command", "command": "/opt/example/bin/event-hook codebuddy SessionStart", "timeout": 10}]}
    ],
    "Stop": [
      {"hooks": [{"type": "command", "command": "/opt/example/bin/event-hook codebuddy Stop", "timeout": 10}]}
    ]
  },
  "zLast": 1
}"#;

    fn setup(content: Option<&str>) -> (tempfile::TempDir, HookPlan) {
        let dir = tempfile::tempdir().unwrap();
        if let Some(c) = content {
            fs::write(dir.path().join("settings.json"), c).unwrap();
        }
        let p = plan(
            ToolKind::CodeBuddy,
            dir.path(),
            "inst_cb_1",
            Path::new("/Users/u/.aistate/bin/aistate-hook"),
        );
        (dir, p)
    }

    #[test]
    fn command_format_and_ownership() {
        let c = hook_command(
            Path::new("/Users/u/.aistate/bin/aistate-hook"),
            ToolKind::Codex,
            "Stop",
            "inst_x",
        );
        assert_eq!(
            c,
            "/Users/u/.aistate/bin/aistate-hook codex Stop --instance inst_x"
        );
        assert!(is_ours(&c, Some("inst_x")));
        assert!(!is_ours(&c, Some("inst_y")));
        assert!(!is_ours("/opt/example/bin/event-hook", None));
        let spaced = hook_command(
            Path::new("/Users/a b/.aistate/bin/aistate-hook"),
            ToolKind::Codex,
            "Stop",
            "i",
        );
        assert!(spaced.starts_with("'/Users/a b/.aistate/bin/aistate-hook' codex"));
    }

    #[test]
    fn install_preserves_other_hooks_and_key_order() {
        let (dir, p) = setup(Some(EXISTING_HOOKS));
        let r = install(&p).unwrap();
        assert_eq!(r.added.len(), p.hooks.len());
        assert!(r.backup.as_ref().unwrap().exists());
        assert_eq!(
            fs::read_to_string(r.backup.unwrap()).unwrap(),
            EXISTING_HOOKS
        );

        let text = fs::read_to_string(dir.path().join("settings.json")).unwrap();
        let v: Value = serde_json::from_str(&text).unwrap();
        let keys: Vec<&String> = v.as_object().unwrap().keys().collect();
        assert_eq!(
            keys,
            vec!["enabledPlugins", "hooks", "zLast"],
            "顶层键顺序保持不变"
        );
        let ss = v["hooks"]["SessionStart"].as_array().unwrap();
        assert_eq!(ss.len(), 3, "原有两组 + AIState 一组");
        assert!(ss[0]["hooks"][0]["command"]
            .as_str()
            .unwrap()
            .contains("user-hook.sh"));
        assert!(ss[1]["hooks"][0]["command"]
            .as_str()
            .unwrap()
            .contains("event-hook"));
        assert!(is_ours(
            ss[2]["hooks"][0]["command"].as_str().unwrap(),
            Some("inst_cb_1")
        ));
        assert_eq!(verify(&p), Verify::Ok);
    }

    #[test]
    fn install_is_idempotent() {
        let (_dir, p) = setup(Some(EXISTING_HOOKS));
        install(&p).unwrap();
        let r2 = install(&p).unwrap();
        assert!(!r2.changed());
        assert!(r2.backup.is_none());
        assert_eq!(list_backups(&p.file).len(), 1);
    }

    #[test]
    fn install_creates_missing_file() {
        let (_dir, p) = setup(None);
        let r = install(&p).unwrap();
        assert!(r.backup.is_none());
        assert_eq!(verify(&p), Verify::Ok);
        #[cfg(unix)]
        assert_eq!(file_mode(&p.file), Some(0o600));
    }

    #[test]
    fn invalid_json_is_refused_and_untouched() {
        let (_dir, p) = setup(Some("{ not json"));
        let err = install(&p).unwrap_err();
        assert!(matches!(err, InstallError::InvalidJson { .. }));
        assert_eq!(fs::read_to_string(&p.file).unwrap(), "{ not json");
        assert!(list_backups(&p.file).is_empty());
    }

    #[test]
    fn uninstall_removes_only_ours() {
        let (_dir, p) = setup(Some(EXISTING_HOOKS));
        install(&p).unwrap();
        let r = uninstall(&p.file, "inst_cb_1").unwrap();
        assert_eq!(r.removed, p.hooks.len());
        let v: Value = serde_json::from_str(&fs::read_to_string(&p.file).unwrap()).unwrap();
        let original: Value = serde_json::from_str(EXISTING_HOOKS).unwrap();
        assert_eq!(v, original, "移除后与接入前一致");
        assert_eq!(verify(&p), Verify::NotInstalled);
    }

    #[test]
    fn uninstall_other_instance_untouched() {
        let (_dir, p) = setup(Some(EXISTING_HOOKS));
        install(&p).unwrap();
        let r = uninstall(&p.file, "inst_other").unwrap();
        assert_eq!(r.removed, 0);
        assert_eq!(verify(&p), Verify::Ok);
    }

    #[test]
    fn verify_detects_missing_and_modified() {
        let (_dir, p) = setup(Some("{}"));
        install(&p).unwrap();
        let mut v: Value = serde_json::from_str(&fs::read_to_string(&p.file).unwrap()).unwrap();
        v["hooks"].as_object_mut().unwrap().shift_remove("Stop");
        v["hooks"]["SessionStart"][0]["hooks"][0]["timeout"] = json!(99);
        fs::write(&p.file, v.to_string()).unwrap();
        assert_eq!(verify(&p), Verify::Missing(vec!["Stop"]));
        // 修复
        let r = install(&p).unwrap();
        assert_eq!(r.added, vec!["Stop"]);
        assert_eq!(r.repaired, vec!["SessionStart"]);
        assert_eq!(verify(&p), Verify::Ok);
    }

    #[test]
    fn restore_from_backup() {
        let (_dir, p) = setup(Some(EXISTING_HOOKS));
        let r = install(&p).unwrap();
        let backup = r.backup.unwrap();
        let cur = restore_backup(&p.file, &backup).unwrap();
        assert!(cur.is_some());
        assert_eq!(fs::read_to_string(&p.file).unwrap(), EXISTING_HOOKS);
    }

    #[test]
    fn workbuddy_matchers() {
        let dir = tempfile::tempdir().unwrap();
        let p = plan(
            ToolKind::WorkBuddy,
            dir.path(),
            "w1",
            Path::new("/h/.aistate/bin/aistate-hook"),
        );
        install(&p).unwrap();
        let v: Value = serde_json::from_str(&fs::read_to_string(&p.file).unwrap()).unwrap();
        assert_eq!(v["hooks"]["PreToolUse"][0]["matcher"], json!(".*"));
        assert!(v["hooks"]["Stop"][0].get("matcher").is_none());
    }

    #[test]
    fn codex_trust_detection() {
        let dir = tempfile::tempdir().unwrap();
        let p = plan(
            ToolKind::Codex,
            dir.path(),
            "c1",
            Path::new("/h/.aistate/bin/aistate-hook"),
        );
        install(&p).unwrap();
        assert_eq!(codex_trust_status(dir.path(), &p), Some(false));
        let mut toml = String::from("model = \"x\"\n\n[hooks.state]\n\n");
        for h in &p.hooks {
            toml.push_str(&format!(
                "[hooks.state.\"{}:{}:0:0\"]\ntrusted_hash = \"sha256:abc\"\n\n",
                p.file.display(),
                snake_case(h.event)
            ));
        }
        fs::write(dir.path().join("config.toml"), toml).unwrap();
        assert_eq!(codex_trust_status(dir.path(), &p), Some(true));
    }

    #[test]
    fn snake() {
        assert_eq!(snake_case("PreToolUse"), "pre_tool_use");
        assert_eq!(snake_case("SessionEnd"), "session_end");
    }
}
