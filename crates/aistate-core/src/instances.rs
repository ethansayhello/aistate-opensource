//! 工具实例：注册表、目录校验、开关、接入状态与接入步骤（需求 5.1.1）。
//!
//! "一种工具 + 一个配置目录"是一个工具实例。同一种工具可以添加多个实例。

use crate::adapters::{OnboardingStep, StepId, ToolKind};
use crate::installer::{self, HookPlan, Verify};
use crate::paths::{display_with_tilde, ensure_private_dir, expand_user, same_path, Paths};
use crate::util::{atomic_write, last_segment, random_hex, sha256_hex};
use serde::{Deserialize, Serialize};
use std::fmt;
use std::fs::{self, OpenOptions};
use std::io;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum DirSource {
    /// 自动识别的默认目录
    Default,
    /// 用户自定义
    Custom,
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Instance {
    pub instance_id: String,
    pub tool_type: ToolKind,
    pub display_name: String,
    /// 界面展示用，例如 `~/.codex`
    pub config_dir: String,
    pub config_dir_source: DirSource,
    /// 解析符号链接后的真实路径
    pub resolved_path: PathBuf,
    pub hook_file: String,
    /// 采集开关（T-07）
    pub enabled: bool,
    /// 二期：是否允许在手机和手表上授权（T-43a）；一期不生效
    #[serde(default)]
    pub remote_approval: bool,
    /// 是否已写入 Hook
    pub hooked: bool,
    pub created_at: String,
    /// Ignore events captured before switching to the current configuration directory.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub events_since_ms: Option<i64>,
    /// AIState 修改配置文件前做的备份（第一项是接入前的原始文件）
    #[serde(default)]
    pub backups: Vec<PathBuf>,
}

impl Instance {
    pub fn hook_file_path(&self) -> PathBuf {
        self.resolved_path.join(&self.hook_file)
    }

    pub fn plan(&self, paths: &Paths) -> HookPlan {
        installer::plan(
            self.tool_type,
            &self.resolved_path,
            &self.instance_id,
            &paths.hook_bin(),
        )
    }
}

#[derive(Serialize, Deserialize, Default, Debug, Clone)]
pub struct Registry {
    #[serde(default)]
    pub version: u32,
    #[serde(default)]
    pub instances: Vec<Instance>,
}

impl Registry {
    pub fn load(paths: &Paths) -> io::Result<Registry> {
        match fs::read_to_string(paths.instances_file()) {
            Ok(text) => serde_json::from_str(&text).map_err(|e| {
                io::Error::new(
                    io::ErrorKind::InvalidData,
                    if crate::english_diagnostics() {
                        format!("Invalid instance configuration: {e}")
                    } else {
                        format!("实例配置文件损坏：{e}")
                    },
                )
            }),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(Registry {
                version: 1,
                instances: Vec::new(),
            }),
            Err(e) => Err(e),
        }
    }

    pub fn save(&self, paths: &Paths) -> io::Result<()> {
        ensure_private_dir(&paths.config_dir())?;
        let mut text = serde_json::to_string_pretty(self).map_err(io::Error::other)?;
        text.push('\n');
        atomic_write(&paths.instances_file(), text.as_bytes(), Some(0o600))
    }

    /// 按实例 ID、ID 前缀或显示名称（不区分大小写）查找；有歧义时返回 None。
    pub fn find_index(&self, query: &str) -> Option<usize> {
        let q = query.trim();
        if let Some(i) = self.instances.iter().position(|x| x.instance_id == q) {
            return Some(i);
        }
        let by_name: Vec<usize> = self
            .instances
            .iter()
            .enumerate()
            .filter(|(_, x)| x.display_name.eq_ignore_ascii_case(q))
            .map(|(i, _)| i)
            .collect();
        if by_name.len() == 1 {
            return Some(by_name[0]);
        }
        let by_prefix: Vec<usize> = self
            .instances
            .iter()
            .enumerate()
            .filter(|(_, x)| !q.is_empty() && x.instance_id.starts_with(q))
            .map(|(i, _)| i)
            .collect();
        (by_prefix.len() == 1).then(|| by_prefix[0])
    }

    pub fn new_id(kind: ToolKind) -> String {
        format!("inst_{}_{}", kind.id(), random_hex(6))
    }

    /// 默认显示名称：第一个实例用工具名，之后的加上目录名（T-14）。
    pub fn default_display_name(&self, kind: ToolKind, dir: &Path) -> String {
        let exists = self.instances.iter().any(|i| i.tool_type == kind);
        if !exists {
            return kind.display_name().to_string();
        }
        let dir_name = last_segment(&dir.to_string_lossy()).unwrap_or_default();
        format!("{} · {dir_name}", kind.display_name())
    }
}

/// 目录校验错误（T-30～T-34）。
#[derive(Debug)]
pub enum DirError {
    NoDefault(ToolKind),
    Relative(String),
    NotFound(PathBuf),
    NotDir(PathBuf),
    NotWritable(PathBuf, String),
    Duplicate { instance_id: String, path: PathBuf },
    Io(io::Error),
}

impl fmt::Display for DirError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if crate::english_diagnostics() {
            return match self {
                Self::NoDefault(k) => write!(f, "No configuration folder found for {k}. Open the tool once or choose a folder manually."),
                Self::Relative(s) => write!(f, "Enter an absolute path or a path starting with ~: {s}"),
                Self::NotFound(p) => write!(f, "Folder not found: {}", p.display()),
                Self::NotDir(p) => write!(f, "Not a folder: {}", p.display()),
                Self::NotWritable(p, e) => write!(f, "Permission to create and edit files is required in {} ({e})", p.display()),
                Self::Duplicate { instance_id, path } => write!(f, "This folder is already in use by {instance_id}: {}", path.display()),
                Self::Io(e) => write!(f, "Could not read folder: {e}"),
            };
        }
        match self {
            DirError::NoDefault(k) => write!(
                f,
                "未找到 {k} 的配置目录，请确认已安装并至少运行过一次，或手动指定目录"
            ),
            DirError::Relative(s) => write!(f, "请填写绝对路径或以 ~ 开头的路径：{s}"),
            DirError::NotFound(p) => write!(f, "目录不存在：{}", p.display()),
            DirError::NotDir(p) => write!(f, "不是目录：{}", p.display()),
            DirError::NotWritable(p, e) => write!(
                f,
                "没有这个目录的读写权限（需要能在其中创建和修改文件）：{}（{e}）",
                p.display()
            ),
            DirError::Duplicate { instance_id, path } => write!(
                f,
                "这个目录已经添加过（实例 {instance_id}）：{}",
                path.display()
            ),
            DirError::Io(e) => write!(f, "读取目录失败：{e}"),
        }
    }
}

impl std::error::Error for DirError {}

#[derive(Debug, Clone)]
pub struct ValidatedDir {
    pub display: String,
    pub resolved: PathBuf,
    pub source: DirSource,
    /// 不阻止添加的提醒，例如“看起来不是 X 的配置目录”（T-33、T-37）
    pub warnings: Vec<String>,
    pub requires_confirmation: bool,
}

/// 校验配置目录。`input` 为空时使用默认目录（T-21）。
pub fn validate_dir(
    kind: ToolKind,
    input: Option<&str>,
    registry: &Registry,
) -> Result<ValidatedDir, DirError> {
    let (raw, source) = match input.map(str::trim).filter(|s| !s.is_empty()) {
        Some(s) => (expand_user(s), DirSource::Custom),
        None => (
            kind.find_default_dir().ok_or(DirError::NoDefault(kind))?,
            DirSource::Default,
        ),
    };
    if !raw.is_absolute() {
        return Err(DirError::Relative(raw.display().to_string()));
    }
    let meta = match fs::metadata(&raw) {
        Ok(m) => m,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Err(DirError::NotFound(raw)),
        Err(e) => return Err(DirError::Io(e)),
    };
    if !meta.is_dir() {
        return Err(DirError::NotDir(raw));
    }
    let resolved = fs::canonicalize(&raw).map_err(DirError::Io)?;
    fs::read_dir(&resolved).map_err(|error| {
        if error.kind() == io::ErrorKind::PermissionDenied {
            DirError::NotWritable(resolved.clone(), error.to_string())
        } else {
            DirError::Io(error)
        }
    })?;

    let probe = resolved.join(format!(".aistate-write-test-{}", random_hex(8)));
    match OpenOptions::new().write(true).create_new(true).open(&probe) {
        Ok(_) => {
            let _ = fs::remove_file(&probe);
        }
        Err(e) => return Err(DirError::NotWritable(resolved, e.to_string())),
    }

    if let Some(dup) = registry
        .instances
        .iter()
        .find(|i| i.tool_type == kind && same_path(&i.resolved_path, &resolved))
    {
        return Err(DirError::Duplicate {
            instance_id: dup.instance_id.clone(),
            path: resolved,
        });
    }

    let mut warnings = Vec::new();
    let spec = kind.spec();
    let requires_confirmation = !spec
        .signature_files
        .iter()
        .any(|f| resolved.join(f).exists());
    if requires_confirmation {
        warnings.push(if crate::english_diagnostics() {
            format!("This may not be the {} configuration folder. Expected files not found: {}. You can continue if the tool has not created its configuration yet.", spec.display_name, spec.signature_files.join(", "))
        } else {
            format!(
                "这个目录看起来不是 {} 的配置目录（没有找到 {}）。如果工具刚安装、还没生成配置，可以继续添加。",
                spec.display_name,
                spec.signature_files.join("、")
            )
        });
    }
    if source == DirSource::Custom {
        let is_default = kind
            .default_dir_candidates()
            .iter()
            .filter_map(|p| fs::canonicalize(p).ok())
            .any(|p| same_path(&p, &resolved));
        if !is_default {
            let tip = match kind {
                ToolKind::Codex if crate::english_diagnostics() => "Set CODEX_HOME to this folder before launching Codex so it can load the hooks.",
                _ if crate::english_diagnostics() => "Make sure the tool uses this folder so it can load the hooks.",
                ToolKind::Codex => "请确认 Codex 实际使用这个目录：启动 Codex 前需要把环境变量 CODEX_HOME 设为这个目录，否则写入的 Hook 不会生效。",
                _ => "请确认工具实际使用这个目录，否则写入的 Hook 不会生效。",
            };
            warnings.push(tip.to_string());
        }
    }
    Ok(ValidatedDir {
        display: display_with_tilde(&raw),
        resolved,
        source,
        warnings,
        requires_confirmation,
    })
}

/// 接入状态（T-06）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum InstanceStatus {
    NotHooked,
    AwaitingConfirm,
    AwaitingFirstEvent,
    Verified,
    Disabled,
    DirUnavailable,
    HookMissing,
    Error,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Group {
    /// 待完成接入
    Pending,
    /// 已验证采集
    Verified,
    /// 已关闭
    Disabled,
}

impl InstanceStatus {
    pub fn label_zh(self) -> &'static str {
        match self {
            InstanceStatus::NotHooked => "未接入",
            InstanceStatus::AwaitingConfirm => "等待确认",
            InstanceStatus::AwaitingFirstEvent => "等待首次任务",
            InstanceStatus::Verified => "采集已验证",
            InstanceStatus::Disabled => "已关闭",
            InstanceStatus::DirUnavailable => "目录不可用",
            InstanceStatus::HookMissing => "Hook 丢失",
            InstanceStatus::Error => "异常",
        }
    }

    pub fn group(self) -> Group {
        match self {
            InstanceStatus::Verified => Group::Verified,
            InstanceStatus::Disabled => Group::Disabled,
            _ => Group::Pending,
        }
    }

    /// 下一步提示。
    pub fn hint_zh(self, kind: ToolKind) -> &'static str {
        match self {
            InstanceStatus::NotHooked => "启用后写入 Hook",
            InstanceStatus::AwaitingConfirm => match kind {
                ToolKind::Codex => "在 Codex 中用 /hooks 审阅并信任",
                ToolKind::CodeBuddy => "在 CodeBuddy 的 /hooks 面板中审查，或重开 IDE 会话",
                ToolKind::WorkBuddy => "在 WorkBuddy 中确认",
            },
            InstanceStatus::AwaitingFirstEvent => match kind {
                ToolKind::WorkBuddy => "重新打开原软件并开始一次任务",
                _ => "重新打开会话并开始一次任务",
            },
            InstanceStatus::Verified => "",
            InstanceStatus::Disabled => "打开开关即可恢复",
            InstanceStatus::DirUnavailable => "检查目录，或修改配置位置",
            InstanceStatus::HookMissing => "重新配置接入",
            InstanceStatus::Error => "查看原因",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StepState {
    Done,
    Current,
    Pending,
}

#[derive(Debug, Clone)]
pub struct StatusReport {
    pub status: InstanceStatus,
    pub steps: Vec<(OnboardingStep, StepState)>,
    pub last_event_at: Option<SystemTime>,
    pub verify: Option<Verify>,
    pub detail: Option<String>,
}

/// 最近一次收到真实事件的时间（队列文件的修改时间）。
pub fn last_event_time(paths: &Paths, instance_id: &str) -> Option<SystemTime> {
    let f = paths.spool_file(instance_id);
    let mut rotated = f.as_os_str().to_owned();
    rotated.push(".1");
    [f.clone(), PathBuf::from(rotated)]
        .iter()
        .filter_map(|p| fs::metadata(p).ok())
        .filter(|m| m.len() > 0)
        .filter_map(|m| m.modified().ok())
        .max()
}

/// 计算接入状态和步骤（T-06、T-48）。
pub fn evaluate(inst: &Instance, paths: &Paths) -> StatusReport {
    let spec = inst.tool_type.spec();
    let last_event_at = last_event_time(paths, &inst.instance_id).filter(|time| {
        let ms = time
            .duration_since(SystemTime::UNIX_EPOCH)
            .map_or(0, |elapsed| elapsed.as_millis() as i64);
        inst.events_since_ms.map_or(true, |since| ms >= since)
    });
    let has_event = last_event_at.is_some();
    let dir_ok = inst.resolved_path.is_dir();
    let plan = inst.plan(paths);
    let verify = (inst.hooked && dir_ok).then(|| installer::verify(&plan));

    let confirm_done = has_event
        || (inst.tool_type == ToolKind::Codex
            && inst.hooked
            && installer::codex_trust_status(&inst.resolved_path, &plan) == Some(true));

    let done = |id: StepId| match id {
        StepId::Enable => inst.hooked,
        StepId::ConfirmInTool => inst.hooked && confirm_done,
        StepId::RestartApp | StepId::FirstEvent => inst.hooked && has_event,
    };
    let mut steps = Vec::new();
    let mut current_set = false;
    for step in spec.onboarding {
        let state = if done(step.id) {
            StepState::Done
        } else if !current_set {
            current_set = true;
            StepState::Current
        } else {
            StepState::Pending
        };
        steps.push((*step, state));
    }

    let mut detail = None;
    let status = if !dir_ok {
        InstanceStatus::DirUnavailable
    } else if !inst.hooked {
        InstanceStatus::NotHooked
    } else {
        match &verify {
            Some(Verify::Invalid(msg)) => {
                detail = Some(msg.clone());
                InstanceStatus::Error
            }
            Some(Verify::FileMissing) | Some(Verify::NotInstalled) => InstanceStatus::HookMissing,
            Some(Verify::Missing(ev)) => {
                detail = Some(format!("缺少事件：{}", ev.join("、")));
                InstanceStatus::HookMissing
            }
            Some(Verify::Modified(ev)) => {
                detail = Some(format!("这些事件的 Hook 被改动：{}", ev.join("、")));
                InstanceStatus::HookMissing
            }
            _ if !inst.enabled => InstanceStatus::Disabled,
            _ if has_event => InstanceStatus::Verified,
            _ if spec.has_step(StepId::ConfirmInTool) && !confirm_done => {
                InstanceStatus::AwaitingConfirm
            }
            _ => InstanceStatus::AwaitingFirstEvent,
        }
    };
    StatusReport {
        status,
        steps,
        last_event_at,
        verify,
        detail,
    }
}

/// 设置采集开关：关闭时创建标记文件，采集程序检查到就立即退出（T-07、T-08）。
pub fn set_enabled(paths: &Paths, inst: &mut Instance, on: bool) -> io::Result<()> {
    let flag = paths.off_flag(&inst.instance_id);
    if on {
        match fs::remove_file(&flag) {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
    } else {
        if let Some(dir) = flag.parent() {
            ensure_private_dir(dir)?;
        }
        fs::write(&flag, b"")?;
    }
    inst.enabled = on;
    Ok(())
}

/// 把采集程序复制到固定位置 `<根目录>/bin/`。内容相同则不动，返回是否有更新。
/// 只替换程序文件，不改 Hook 命令，因此不会触发工具重新信任（T-50）。
pub fn install_hook_binary(paths: &Paths, source: &Path) -> io::Result<bool> {
    let dest = paths.hook_bin();
    let new_bytes = fs::read(source)?;
    if let Ok(old) = fs::read(&dest) {
        if sha256_hex(&old) == sha256_hex(&new_bytes) {
            return Ok(false);
        }
    }
    ensure_private_dir(&paths.bin_dir())?;
    atomic_write(&dest, &new_bytes, Some(0o755))?;
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_instance(kind: ToolKind, dir: &Path) -> Instance {
        Instance {
            instance_id: "inst_t".into(),
            tool_type: kind,
            display_name: kind.display_name().into(),
            config_dir: dir.display().to_string(),
            config_dir_source: DirSource::Custom,
            resolved_path: fs::canonicalize(dir).unwrap(),
            hook_file: kind.spec().hook_file.into(),
            enabled: true,
            remote_approval: false,
            hooked: false,
            created_at: "now".into(),
            events_since_ms: None,
            backups: Vec::new(),
        }
    }

    #[test]
    fn validate_custom_dir_rules() {
        let dir = tempfile::tempdir().unwrap();
        let reg = Registry::default();
        assert!(matches!(
            validate_dir(ToolKind::Codex, Some("relative/x"), &reg),
            Err(DirError::Relative(_))
        ));
        let missing = dir.path().join("nope");
        assert!(matches!(
            validate_dir(ToolKind::Codex, Some(missing.to_str().unwrap()), &reg),
            Err(DirError::NotFound(_))
        ));
        let file = dir.path().join("f");
        fs::write(&file, "").unwrap();
        assert!(matches!(
            validate_dir(ToolKind::Codex, Some(file.to_str().unwrap()), &reg),
            Err(DirError::NotDir(_))
        ));

        let ok = validate_dir(
            ToolKind::Codex,
            Some(&format!("{}/", dir.path().display())),
            &reg,
        )
        .unwrap();
        assert_eq!(ok.source, DirSource::Custom);
        assert!(ok.warnings.iter().any(|w| w.contains("看起来不是")));
        assert!(ok.warnings.iter().any(|w| w.contains("CODEX_HOME")));

        fs::write(dir.path().join("config.toml"), "").unwrap();
        let ok = validate_dir(ToolKind::Codex, Some(dir.path().to_str().unwrap()), &reg).unwrap();
        assert!(!ok.warnings.iter().any(|w| w.contains("看起来不是")));
    }

    #[test]
    fn duplicate_dir_rejected_including_symlink() {
        let dir = tempfile::tempdir().unwrap();
        let real = dir.path().join("real");
        fs::create_dir(&real).unwrap();
        let mut reg = Registry::default();
        reg.instances
            .push(make_instance(ToolKind::WorkBuddy, &real));
        assert!(matches!(
            validate_dir(ToolKind::WorkBuddy, Some(real.to_str().unwrap()), &reg),
            Err(DirError::Duplicate { .. })
        ));
        #[cfg(unix)]
        {
            let link = dir.path().join("link");
            std::os::unix::fs::symlink(&real, &link).unwrap();
            assert!(matches!(
                validate_dir(ToolKind::WorkBuddy, Some(link.to_str().unwrap()), &reg),
                Err(DirError::Duplicate { .. })
            ));
        }
        // 同一目录作为另一种工具是允许的
        assert!(validate_dir(ToolKind::CodeBuddy, Some(real.to_str().unwrap()), &reg).is_ok());
    }

    #[test]
    fn status_progression() {
        let dir = tempfile::tempdir().unwrap();
        let cfg = dir.path().join("cfg");
        fs::create_dir(&cfg).unwrap();
        let paths = Paths::new(dir.path().join("home"));
        let mut inst = make_instance(ToolKind::WorkBuddy, &cfg);

        assert_eq!(evaluate(&inst, &paths).status, InstanceStatus::NotHooked);

        installer::install(&inst.plan(&paths)).unwrap();
        inst.hooked = true;
        let r = evaluate(&inst, &paths);
        assert_eq!(r.status, InstanceStatus::AwaitingFirstEvent);
        assert_eq!(r.steps[0].1, StepState::Done);
        assert_eq!(r.steps[1].1, StepState::Current);
        assert_eq!(r.steps[2].1, StepState::Pending);

        set_enabled(&paths, &mut inst, false).unwrap();
        assert!(paths.off_flag(&inst.instance_id).exists());
        assert_eq!(evaluate(&inst, &paths).status, InstanceStatus::Disabled);
        set_enabled(&paths, &mut inst, true).unwrap();

        crate::spool::append(&paths.spool_file(&inst.instance_id), b"{}\n");
        let r = evaluate(&inst, &paths);
        assert_eq!(r.status, InstanceStatus::Verified);
        assert!(r.steps.iter().all(|s| s.1 == StepState::Done));

        installer::uninstall(&inst.hook_file_path(), &inst.instance_id).unwrap();
        assert_eq!(evaluate(&inst, &paths).status, InstanceStatus::HookMissing);
    }

    #[test]
    fn codex_awaits_confirmation() {
        let dir = tempfile::tempdir().unwrap();
        let paths = Paths::new(dir.path().join("home"));
        let mut inst = make_instance(ToolKind::Codex, dir.path());
        installer::install(&inst.plan(&paths)).unwrap();
        inst.hooked = true;
        let r = evaluate(&inst, &paths);
        assert_eq!(r.status, InstanceStatus::AwaitingConfirm);
        assert_eq!(r.steps[1].0.id, StepId::ConfirmInTool);
        assert_eq!(r.steps[1].1, StepState::Current);
    }

    #[test]
    fn registry_roundtrip_and_lookup() {
        let dir = tempfile::tempdir().unwrap();
        let paths = Paths::new(dir.path());
        let mut reg = Registry::load(&paths).unwrap();
        assert!(reg.instances.is_empty());
        let mut a = make_instance(ToolKind::Codex, dir.path());
        a.instance_id = "inst_codex_abc123".into();
        reg.instances.push(a);
        reg.save(&paths).unwrap();
        let reg = Registry::load(&paths).unwrap();
        assert_eq!(reg.find_index("inst_codex_abc123"), Some(0));
        assert_eq!(reg.find_index("codex"), Some(0));
        assert_eq!(reg.find_index("inst_codex_a"), Some(0));
        assert_eq!(reg.find_index("nothing"), None);
        assert_eq!(
            reg.default_display_name(ToolKind::Codex, Path::new("/x/.codex-work")),
            "Codex · .codex-work"
        );
        assert_eq!(
            reg.default_display_name(ToolKind::WorkBuddy, Path::new("/x")),
            "WorkBuddy"
        );
    }

    #[test]
    fn hook_binary_copy_is_idempotent() {
        let dir = tempfile::tempdir().unwrap();
        let paths = Paths::new(dir.path().join("home"));
        let src = dir.path().join("src-bin");
        fs::write(&src, b"binary-v1").unwrap();
        assert!(install_hook_binary(&paths, &src).unwrap());
        assert!(!install_hook_binary(&paths, &src).unwrap());
        fs::write(&src, b"binary-v2").unwrap();
        assert!(install_hook_binary(&paths, &src).unwrap());
        assert_eq!(fs::read(paths.hook_bin()).unwrap(), b"binary-v2");
    }
}
