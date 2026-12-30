//! AIState 命令行：管理工具接入、查看状态。
//!
//! 一期菜单栏应用之前的开发和 M0 实测工具，命令与“连接”页、详情抽屉的功能一一对应。

mod codex_approval;
mod desktop;
mod output;

use aistate_core::adapters::ToolKind;
use aistate_core::event::HookRecord;
use aistate_core::installer;
use aistate_core::instances::{
    evaluate, install_hook_binary, set_enabled, validate_dir, DirSource, Group, Instance,
    InstanceStatus, Registry, StepState,
};
use aistate_core::paths::{display_with_tilde, ensure_private_dir, Paths, HOOK_BIN_NAME};
use aistate_core::spool::SpoolReader;
use aistate_core::state::{Change, CloseReason, NoticeKind, SessionKey, SessionState, Tracker};
use aistate_core::util::{format_duration_zh, now_ms, FileLock};
use anyhow::{anyhow, bail, Context, Result};
use clap::{Parser, Subcommand, ValueEnum};
use output::{fmt_ms, fmt_time, table};
use std::collections::HashMap;
use std::fs;
use std::path::PathBuf;
use std::time::{Duration, Instant};

#[derive(Parser)]
#[command(
    name = "aistate",
    version,
    about = "AIState：管理 AI 编程工具的状态采集"
)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Clone, Copy, ValueEnum)]
enum Switch {
    On,
    Off,
}

#[derive(Subcommand)]
enum Command {
    /// 列出已适配的工具和检测到的默认配置目录（“可添加”）
    Tools,
    /// 添加工具：写入 Hook（配置目录留空时自动查找默认目录）
    Add {
        /// 工具类型：codex / codebuddy / workbuddy
        tool: String,
        /// 配置目录（选填）
        #[arg(long)]
        dir: Option<String>,
        /// 显示名称（选填）
        #[arg(long)]
        name: Option<String>,
        /// 目录看起来不是该工具的配置目录时仍然添加
        #[arg(long)]
        force: bool,
        /// 只添加，暂不写入 Hook（T-17）
        #[arg(long)]
        no_hook: bool,
        /// 输出新实例的 ID（JSON）
        #[arg(long)]
        json: bool,
    },
    /// 列出已添加的工具（“已添加”）
    List,
    /// 查看工具接入详情（接入步骤、配置位置、校验结果、备份）
    Show { instance: String },
    /// 打开采集开关
    On { instance: String },
    /// 关闭采集开关（保留 Hook，采集程序立即退出）
    Off { instance: String },
    /// 重新配置接入：按当前适配器重新写入 Hook
    Reinstall { instance: String },
    /// 修改配置位置
    Move {
        instance: String,
        #[arg(long)]
        dir: String,
        #[arg(long)]
        force: bool,
    },
    /// 修改显示名称
    Rename { instance: String, name: String },
    /// 移除接入：默认只删除 AIState 写入的条目
    Remove {
        instance: String,
        /// 从接入前的备份恢复整个配置文件
        #[arg(long)]
        restore_backup: bool,
    },
    /// 校验所有工具的 Hook 和接入状态（“重新检查”）
    Check,
    /// 根据已记录的事件，显示当前各会话的状态
    Status,
    /// 实时显示状态变化（Ctrl+C 退出）
    Watch {
        /// 先回放已记录的事件
        #[arg(long)]
        from_start: bool,
    },
    /// M0 实测：记录 Hook 的完整原始输入（包含提示词和命令，用完请关闭）
    Capture { instance: String, switch: Switch },
    /// 隐私设置：授权请求是否保留操作摘要
    Summary { switch: Switch },
    /// 显示 AIState 使用的本地目录
    Paths,
    /// 本机菜单栏应用的结构化接口
    #[command(hide = true, subcommand)]
    Desktop(desktop::Command),
}

// Format the selected template before interpolating paths and other user data.
macro_rules! diagnostic {
    ($zh:literal, $en:literal $(, $arg:expr)* $(,)?) => {
        if aistate_core::english_diagnostics() {
            format!($en $(, $arg)*)
        } else {
            format!($zh $(, $arg)*)
        }
    };
}

fn main() {
    if let Err(e) = run(Cli::parse()) {
        eprintln!("{}", diagnostic!("错误：{e:#}", "Error: {e:#}"));
        std::process::exit(1);
    }
}

fn paths() -> Result<Paths> {
    Paths::from_env().ok_or_else(|| {
        anyhow!(diagnostic!(
            "无法确定用户主目录",
            "Could not locate your home folder."
        ))
    })
}

fn hook_source() -> Result<PathBuf> {
    if let Some(p) = std::env::var_os("AISTATE_HOOK_BIN_SOURCE") {
        return Ok(PathBuf::from(p));
    }
    let exe = std::env::current_exe()?;
    let p = exe.with_file_name(HOOK_BIN_NAME);
    if p.is_file() {
        Ok(p)
    } else {
        bail!(diagnostic!(
            "找不到采集程序 {}，请先构建：cargo build --release",
            "Collector not found at {}. Run cargo build --release first.",
            p.display()
        ))
    }
}

fn parse_tool(s: &str) -> Result<ToolKind> {
    ToolKind::parse(s).ok_or_else(|| {
        let all: Vec<&str> = ToolKind::ALL.iter().map(|k| k.id()).collect();
        anyhow!(diagnostic!(
            "不支持的工具：{s}。只能选择已适配的工具：{}",
            "Unsupported tool: {s}. Supported tools: {}",
            all.join(if aistate_core::english_diagnostics() {
                ", "
            } else {
                "、"
            })
        ))
    })
}

fn find(reg: &Registry, q: &str) -> Result<usize> {
    reg.find_index(q).ok_or_else(|| {
        anyhow!(diagnostic!(
            "找不到工具实例：{q}（可以用实例 ID、ID 前缀或显示名称，运行 aistate list 查看）",
            "Tool instance not found: {q}. Use an ID, ID prefix or display name from aistate list."
        ))
    })
}

fn run(cli: Cli) -> Result<()> {
    let paths = paths()?;
    let _lock = match &cli.command {
        Command::Add { .. }
        | Command::On { .. }
        | Command::Off { .. }
        | Command::Reinstall { .. }
        | Command::Move { .. }
        | Command::Rename { .. }
        | Command::Remove { .. } => {
            let file = paths.instances_file().with_extension("lock");
            ensure_private_dir(file.parent().unwrap())?;
            Some(
                FileLock::acquire(&file, Duration::from_secs(3), Duration::from_secs(60))?
                    .ok_or_else(|| {
                        anyhow!(diagnostic!(
                            "正在修改工具接入，请稍后重试",
                            "Tool settings are being updated. Try again shortly."
                        ))
                    })?,
            )
        }
        _ => None,
    };
    match cli.command {
        Command::Tools => cmd_tools(&paths),
        Command::Add {
            tool,
            dir,
            name,
            force,
            no_hook,
            json,
        } => cmd_add(&paths, &tool, dir, name, force, no_hook, json),
        Command::List => cmd_list(&paths),
        Command::Show { instance } => cmd_show(&paths, &instance),
        Command::On { instance } => cmd_switch(&paths, &instance, true),
        Command::Off { instance } => cmd_switch(&paths, &instance, false),
        Command::Reinstall { instance } => cmd_reinstall(&paths, &instance),
        Command::Move {
            instance,
            dir,
            force,
        } => cmd_move(&paths, &instance, &dir, force),
        Command::Rename { instance, name } => {
            let mut reg = Registry::load(&paths)?;
            let i = find(&reg, &instance)?;
            let name = name.trim();
            if name.is_empty() {
                bail!(diagnostic!("显示名称不能为空", "Enter a display name."));
            }
            reg.instances[i].display_name = name.to_string();
            reg.save(&paths)?;
            println!("已改名为：{}", reg.instances[i].display_name);
            Ok(())
        }
        Command::Remove {
            instance,
            restore_backup,
        } => cmd_remove(&paths, &instance, restore_backup),
        Command::Check => cmd_check(&paths),
        Command::Status => cmd_status(&paths),
        Command::Watch { from_start } => cmd_watch(&paths, from_start),
        Command::Capture { instance, switch } => cmd_capture(&paths, &instance, switch),
        Command::Summary { switch } => {
            let flag = paths.no_summary_flag();
            match switch {
                Switch::On => {
                    match fs::remove_file(&flag) {
                        Ok(()) => {}
                        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                        Err(e) => return Err(e.into()),
                    }
                    println!("授权请求将保留操作摘要（命令前 120 个字符、前 5 个文件）。");
                }
                Switch::Off => {
                    ensure_private_dir(flag.parent().unwrap())?;
                    fs::write(&flag, b"")?;
                    println!("授权请求只保留操作类型，不再记录命令和文件路径。");
                }
            }
            Ok(())
        }
        Command::Paths => {
            println!("根目录：      {}", paths.root().display());
            println!("采集程序：    {}", paths.hook_bin().display());
            println!("实例配置：    {}", paths.instances_file().display());
            println!("事件队列：    {}", paths.root().join("spool").display());
            Ok(())
        }
        Command::Desktop(command) => desktop::run(&paths, command),
    }
}

fn cmd_tools(paths: &Paths) -> Result<()> {
    let reg = Registry::load(paths)?;
    let mut rows = vec![vec![
        "工具".into(),
        "默认配置目录".into(),
        "检测结果".into(),
        "已添加".into(),
    ]];
    for kind in ToolKind::ALL {
        let candidates = kind.default_dir_candidates();
        let found = kind.find_default_dir();
        let dir = found
            .as_ref()
            .or(candidates.first())
            .map(|p| display_with_tilde(p))
            .unwrap_or_else(|| "-".into());
        let detected = match &found {
            Some(p)
                if kind
                    .spec()
                    .signature_files
                    .iter()
                    .any(|f| p.join(f).exists()) =>
            {
                "已检测到配置目录"
            }
            Some(_) => "目录存在，未找到特征文件",
            None => "未检测到",
        };
        let added = reg.instances.iter().filter(|i| i.tool_type == kind).count();
        rows.push(vec![
            kind.display_name().into(),
            dir,
            detected.into(),
            if added > 0 {
                format!("{added} 个")
            } else {
                "-".into()
            },
        ]);
    }
    print!("{}", table(&rows));
    println!("\n添加：aistate add <工具> [--dir <配置目录>] [--name <显示名称>]");
    Ok(())
}

fn print_warnings(warnings: &[String]) {
    for w in warnings {
        println!("{}", diagnostic!("提醒：{w}", "Note: {w}"));
    }
}

fn cmd_add(
    paths: &Paths,
    tool: &str,
    dir: Option<String>,
    name: Option<String>,
    force: bool,
    no_hook: bool,
    json: bool,
) -> Result<()> {
    let kind = parse_tool(tool)?;
    let mut reg = Registry::load(paths)?;
    let v = validate_dir(kind, dir.as_deref(), &reg)?;
    if !json {
        print_warnings(&v.warnings);
    }
    if v.requires_confirmation && !force {
        bail!(diagnostic!(
            "已取消。确认目录无误后，加上 --force 再执行一次",
            "Cancelled. Check the folder and retry with --force."
        ));
    }
    let id = Registry::new_id(kind);
    let display_name = name
        .map(|n| n.trim().to_string())
        .filter(|n| !n.is_empty())
        .unwrap_or_else(|| reg.default_display_name(kind, &v.resolved));
    let mut inst = Instance {
        instance_id: id,
        tool_type: kind,
        display_name,
        config_dir: v.display.clone(),
        config_dir_source: v.source,
        resolved_path: v.resolved.clone(),
        hook_file: kind.spec().hook_file.into(),
        enabled: true,
        remote_approval: false,
        hooked: false,
        created_at: chrono::Utc::now().to_rfc3339(),
        events_since_ms: None,
        backups: Vec::new(),
    };
    if !no_hook {
        install_hook_binary(paths, &hook_source()?).context(diagnostic!(
            "安装采集程序失败",
            "Could not install the collector"
        ))?;
        let report = installer::install(&inst.plan(paths))?;
        inst.backups.extend(report.backup.clone());
        inst.hooked = true;
        if !json {
            println!(
                "已写入 {} 个 Hook 事件到 {}",
                report.added.len() + report.repaired.len() + report.already.len(),
                inst.hook_file_path().display()
            );
            if let Some(b) = &report.backup {
                println!("原配置已备份：{}", b.display());
            }
        }
    }
    set_enabled(paths, &mut inst, true)?;
    let id = inst.instance_id.clone();
    reg.instances.push(inst);
    if let Err(error) = reg.save(paths) {
        let added = reg.instances.last().unwrap();
        if added.hooked {
            installer::uninstall(&added.hook_file_path(), &id).with_context(|| {
                diagnostic!(
                    "保存实例失败（{error}），清理新 Hook 也失败",
                    "Could not save instance ({error}) or remove new hooks."
                )
            })?;
        }
        return Err(error.into());
    }
    if json {
        println!("{}", serde_json::json!({ "id": id }));
        return Ok(());
    }
    println!(
        "已添加：{}（{id}）\n",
        reg.instances.last().unwrap().display_name
    );
    cmd_show(paths, &id)
}

fn status_cell(status: InstanceStatus, kind: ToolKind) -> String {
    let hint = status.hint_zh(kind);
    if hint.is_empty() {
        status.label_zh().to_string()
    } else {
        format!("{} · {hint}", status.label_zh())
    }
}

fn cmd_list(paths: &Paths) -> Result<()> {
    let reg = Registry::load(paths)?;
    if reg.instances.is_empty() {
        println!("还没有添加工具。运行 aistate tools 查看可添加的工具。");
        return Ok(());
    }
    let mut evaluated: Vec<(&Instance, _)> = reg
        .instances
        .iter()
        .map(|i| (i, evaluate(i, paths)))
        .collect();
    let order = |g: Group| match g {
        Group::Pending => 0,
        Group::Verified => 1,
        Group::Disabled => 2,
    };
    evaluated.sort_by_key(|(_, r)| order(r.status.group()));
    let pending = evaluated
        .iter()
        .filter(|(_, r)| r.status.group() == Group::Pending)
        .count();

    let mut rows = vec![vec![
        "分组".into(),
        "显示名称".into(),
        "接入状态".into(),
        "最近事件".into(),
        "开关".into(),
        "实例 ID".into(),
    ]];
    for (inst, r) in &evaluated {
        let group = match r.status.group() {
            Group::Pending => "待完成接入",
            Group::Verified => "已验证采集",
            Group::Disabled => "已关闭",
        };
        rows.push(vec![
            group.into(),
            inst.display_name.clone(),
            status_cell(r.status, inst.tool_type),
            r.last_event_at.map(fmt_time).unwrap_or_else(|| "-".into()),
            if inst.enabled {
                "开".into()
            } else {
                "关".into()
            },
            inst.instance_id.clone(),
        ]);
    }
    print!("{}", table(&rows));
    if pending > 0 {
        println!("\n{pending} 项待处理。运行 aistate show <实例> 查看接入步骤。");
    } else {
        println!("\n全部已验证。");
    }
    println!("“采集已验证”表示当前配置收到过工作事件，不代表工具此刻在线。");
    Ok(())
}

fn cmd_show(paths: &Paths, q: &str) -> Result<()> {
    let reg = Registry::load(paths)?;
    let inst = &reg.instances[find(&reg, q)?];
    let spec = inst.tool_type.spec();
    let r = evaluate(inst, paths);

    println!("{}（{}）", inst.display_name, inst.instance_id);
    println!("状态：{}", status_cell(r.status, inst.tool_type));
    if let Some(d) = &r.detail {
        println!("      {d}");
    }
    let steps: Vec<String> = r
        .steps
        .iter()
        .enumerate()
        .map(|(i, (s, st))| match st {
            StepState::Done => format!("✓ {}", s.title),
            StepState::Current => format!("【{} {}】", i + 1, s.title),
            StepState::Pending => format!("{} {}", i + 1, s.title),
        })
        .collect();
    println!("\n接入步骤：{}", steps.join("   "));
    for (i, (s, _)) in r.steps.iter().enumerate() {
        println!("  {}. {}", i + 1, s.detail);
    }
    match r.last_event_at {
        Some(t) => println!("\n已收到真实事件 · {}", fmt_time(t)),
        None => println!("\n尚未收到事件"),
    }
    let label = match inst.config_dir_source {
        DirSource::Default => "自动识别位置",
        DirSource::Custom => "自定义位置",
    };
    println!("{label}：{}", inst.resolved_path.display());
    println!("采集开关：{}", if inst.enabled { "开" } else { "关" });
    if paths.capture_flag(&inst.instance_id).exists() {
        println!(
            "原始输入采集：开（{}）",
            paths.capture_file(&inst.instance_id).display()
        );
    }

    println!("\n高级信息");
    println!("  Hook 配置文件：{}", inst.hook_file_path().display());
    let events: Vec<&str> = spec.events.iter().map(|e| e.name).collect();
    println!("  写入的事件：{}", events.join("、"));
    let verify = match &r.verify {
        Some(installer::Verify::Ok) => "完整".to_string(),
        Some(v) => format!("{v:?}"),
        None => "-".into(),
    };
    println!("  校验结果：{verify}");
    let backups = installer::list_backups(&inst.hook_file_path());
    if backups.is_empty() {
        println!("  备份：无");
    } else {
        println!("  备份：");
        for b in backups.iter().take(5) {
            println!("    {}", b.display());
        }
    }

    if r.status == InstanceStatus::AwaitingConfirm || r.status == InstanceStatus::AwaitingFirstEvent
    {
        println!("\n怎样在 {} 完成确认？", spec.display_name);
        for line in spec.confirm_help.lines() {
            println!("  {line}");
        }
    }
    if r.status == InstanceStatus::HookMissing || r.status == InstanceStatus::Error {
        println!("\n修复：aistate reinstall {}", inst.instance_id);
    }
    Ok(())
}

fn cmd_switch(paths: &Paths, q: &str, on: bool) -> Result<()> {
    let mut reg = Registry::load(paths)?;
    let i = find(&reg, q)?;
    let was_enabled = reg.instances[i].enabled;
    set_enabled(paths, &mut reg.instances[i], on)?;
    if let Err(error) = reg.save(paths) {
        set_enabled(paths, &mut reg.instances[i], was_enabled).with_context(|| {
            diagnostic!(
                "保存开关失败（{error}），恢复开关也失败",
                "Could not save setting ({error}) or restore it."
            )
        })?;
        return Err(error.into());
    }
    let name = &reg.instances[i].display_name;
    if on {
        println!("已打开 {name} 的采集开关，立即生效。");
    } else {
        println!("已关闭 {name} 的采集开关：不再采集和推送，Hook 保留，重新打开后立即恢复。");
    }
    Ok(())
}

fn cmd_reinstall(paths: &Paths, q: &str) -> Result<()> {
    let mut reg = Registry::load(paths)?;
    let i = find(&reg, q)?;
    install_hook_binary(paths, &hook_source()?)?;
    let inst = &mut reg.instances[i];
    let report = installer::install(&inst.plan(paths))?;
    if !inst.hooked {
        inst.backups.extend(report.backup.clone());
    }
    inst.hooked = true;
    let name = inst.display_name.clone();
    reg.save(paths)?;
    if report.changed() {
        println!(
            "已重新配置 {name}：新增 {} 个、修复 {} 个事件。",
            report.added.len(),
            report.repaired.len()
        );
        if inst_needs_confirm(&reg.instances[i]) {
            println!("Hook 有变化，请回到工具中重新确认（见 aistate show）。");
        }
    } else {
        println!("{name} 的 Hook 完整，无需修改。");
    }
    Ok(())
}

fn inst_needs_confirm(inst: &Instance) -> bool {
    inst.tool_type
        .spec()
        .has_step(aistate_core::adapters::StepId::ConfirmInTool)
}

fn cmd_move(paths: &Paths, q: &str, dir: &str, force: bool) -> Result<()> {
    let mut reg = Registry::load(paths)?;
    let i = find(&reg, q)?;
    let kind = reg.instances[i].tool_type;
    let v = validate_dir(kind, Some(dir), &reg)?;
    print_warnings(&v.warnings);
    if v.requires_confirmation && !force {
        bail!(diagnostic!(
            "已取消。确认目录无误后，加上 --force 再执行一次",
            "Cancelled. Check the folder and retry with --force."
        ));
    }
    let old = reg.instances[i].clone();
    let mut inst = old.clone();
    inst.config_dir = v.display;
    inst.config_dir_source = v.source;
    inst.resolved_path = v.resolved;
    install_hook_binary(paths, &hook_source()?)?;
    let report = installer::install(&inst.plan(paths))?;
    let removed = (|| -> Result<bool> {
        if old.hooked && old.resolved_path.is_dir() {
            return Ok(installer::uninstall(&old.hook_file_path(), &old.instance_id)?.removed > 0);
        }
        Ok(false)
    })();
    let removed = match removed {
        Ok(removed) => removed,
        Err(error) => {
            installer::uninstall(&inst.hook_file_path(), &inst.instance_id).with_context(|| {
                diagnostic!(
                    "移除旧 Hook 失败（{error}），清理新 Hook 也失败",
                    "Could not remove old hooks ({error}) or clean up new hooks."
                )
            })?;
            return Err(error);
        }
    };
    inst.backups = report.backup.into_iter().collect();
    inst.hooked = true;
    inst.events_since_ms = Some(now_ms());
    let id = inst.instance_id.clone();
    reg.instances[i] = inst;
    if let Err(error) = reg.save(paths) {
        if removed {
            installer::install(&old.plan(paths)).with_context(|| {
                diagnostic!(
                    "保存位置失败（{error}），恢复旧 Hook 也失败",
                    "Could not save the folder ({error}) or restore old hooks."
                )
            })?;
        }
        installer::uninstall(&reg.instances[i].hook_file_path(), &id).with_context(|| {
            diagnostic!(
                "保存位置失败（{error}），清理新 Hook 也失败",
                "Could not save the folder ({error}) or clean up new hooks."
            )
        })?;
        return Err(error.into());
    }
    println!("已修改配置位置，接入步骤从头开始。\n");
    cmd_show(paths, &id)
}

fn cmd_remove(paths: &Paths, q: &str, restore: bool) -> Result<()> {
    let mut reg = Registry::load(paths)?;
    let i = find(&reg, q)?;
    let inst = reg.instances[i].clone();
    let file = inst.hook_file_path();
    if restore {
        let backup = restore_candidate(&inst, paths).ok_or_else(|| {
            anyhow!(diagnostic!(
                "没有可用的接入前备份，请改用默认方式（只删除 AIState 的条目）",
                "No backup available. Choose the default option to remove only AIState hooks."
            ))
        })?;
        let cur = installer::restore_backup(&file, &backup)?;
        println!("已从备份恢复：{}", backup.display());
        if let Some(c) = cur {
            println!("恢复前的文件另存为：{}", c.display());
        }
    } else if file.exists() {
        let r = installer::uninstall(&file, &inst.instance_id)?;
        println!(
            "已删除 AIState 写入的 {} 个 Hook 条目，其他 Hook 保持不变。",
            r.removed
        );
        if let Some(b) = r.backup {
            println!("修改前已备份：{}", b.display());
        }
    }
    reg.instances.remove(i);
    reg.save(paths)?;
    let _ = fs::remove_file(paths.off_flag(&inst.instance_id));
    let _ = fs::remove_file(paths.capture_flag(&inst.instance_id));
    let _ = fs::remove_dir_all(paths.spool_dir(&inst.instance_id));
    println!(
        "已移除：{}。可以在 aistate tools 中重新添加。",
        inst.display_name
    );
    Ok(())
}

fn restore_candidate(inst: &Instance, paths: &Paths) -> Option<PathBuf> {
    // Older registries may include backups from a previous directory.
    let local = installer::list_backups(&inst.hook_file_path());
    let candidate = inst
        .backups
        .iter()
        .find(|backup| local.contains(backup))
        .cloned()?;
    // Early CLI versions also recorded repair backups, which may already contain our hooks.
    let mut plan = inst.plan(paths);
    plan.file = candidate.clone();
    matches!(installer::verify(&plan), installer::Verify::NotInstalled).then_some(candidate)
}

fn cmd_check(paths: &Paths) -> Result<()> {
    let reg = Registry::load(paths)?;
    if reg.instances.is_empty() {
        println!("还没有添加工具。");
        return Ok(());
    }
    let mut problems = 0;
    for inst in &reg.instances {
        let r = evaluate(inst, paths);
        let mark = match r.status.group() {
            Group::Verified => "✓",
            Group::Disabled => "-",
            Group::Pending => {
                problems += 1;
                "!"
            }
        };
        println!(
            "{mark} {}：{}",
            inst.display_name,
            status_cell(r.status, inst.tool_type)
        );
        if let Some(d) = r.detail {
            println!("    {d}");
        }
    }
    let hook = paths.hook_bin();
    if !hook.is_file() {
        println!(
            "! 采集程序不存在：{}（运行 aistate reinstall <实例> 修复）",
            hook.display()
        );
    }
    if problems > 0 {
        println!("\n{problems} 项待处理。");
    }
    Ok(())
}

struct Watcher {
    approvals: codex_approval::Approvals,
    tracker: Tracker,
    readers: HashMap<String, SpoolReader>,
    names: HashMap<String, String>,
    configurations: HashMap<String, (PathBuf, Option<i64>)>,
}

impl Watcher {
    fn new() -> Self {
        Watcher {
            tracker: Tracker::default(),
            approvals: Default::default(),
            readers: HashMap::new(),
            names: HashMap::new(),
            configurations: HashMap::new(),
        }
    }

    fn sync_instances(&mut self, paths: &Paths, from_start: bool) -> Result<Vec<Change>> {
        let reg = Registry::load(paths)?;
        Ok(self.sync_registry(paths, &reg, from_start))
    }

    fn sync_registry(&mut self, paths: &Paths, reg: &Registry, from_start: bool) -> Vec<Change> {
        let mut changes = Vec::new();
        self.names.clear();
        self.readers.retain(|id, _| {
            let keep = reg.instances.iter().any(|inst| {
                inst.enabled
                    && &inst.instance_id == id
                    && self.configurations.get(id).is_some_and(|(path, since)| {
                        path == &inst.resolved_path && since == &inst.events_since_ms
                    })
            });
            if !keep {
                self.approvals.remove_instance(id);
                changes.extend(self.tracker.remove_instance(id));
            }
            keep
        });
        self.configurations.clear();
        for inst in &reg.instances {
            self.names
                .insert(inst.instance_id.clone(), inst.display_name.clone());
            self.configurations.insert(
                inst.instance_id.clone(),
                (inst.resolved_path.clone(), inst.events_since_ms),
            );
            if inst.enabled && !self.readers.contains_key(&inst.instance_id) {
                let f = paths.spool_file(&inst.instance_id);
                let reader = if from_start {
                    SpoolReader::from_retained(f)
                } else {
                    SpoolReader::from_end(f)
                };
                self.readers.insert(inst.instance_id.clone(), reader);
            }
        }
        changes
    }

    fn poll(&mut self) -> Vec<(HookRecord, Vec<Change>)> {
        let mut out = Vec::new();
        for (id, reader) in &mut self.readers {
            let since = self.configurations.get(id).and_then(|(_, since)| *since);
            for line in reader.read_new().unwrap_or_default() {
                if let Some(rec) = HookRecord::from_line(&line) {
                    if rec.instance_id != *id || since.is_some_and(|since| rec.ts < since) {
                        continue;
                    }
                    let ch = self.tracker.apply(&rec);
                    self.approvals.observe(&rec, &self.tracker);
                    out.push((rec, ch));
                }
            }
        }
        for rec in self.approvals.confirmed(&self.configurations, now_ms()) {
            let key = (rec.instance_id.clone(), rec.session_id.clone());
            let changes = self.tracker.approval_granted(&key, rec.ts);
            if !changes.is_empty() {
                out.push((rec, changes));
            }
        }
        out.sort_by_key(|(r, _)| r.ts);
        out
    }

    fn label(&self, key: &SessionKey) -> String {
        let name = self
            .names
            .get(&key.0)
            .cloned()
            .unwrap_or_else(|| key.0.clone());
        match self.tracker.get(key).and_then(|s| s.project.clone()) {
            Some(p) => format!("{name} · {p}"),
            None => name,
        }
    }

    fn describe(&self, change: &Change) -> Option<(SessionKey, String)> {
        Some(match change {
            Change::StateChanged { key, to, .. } => match to {
                SessionState::Running => (key.clone(), "运行中".into()),
                SessionState::Idle => (key.clone(), "空闲".into()),
                SessionState::Ended => (key.clone(), "会话已结束".into()),
                _ => return None,
            },
            Change::ApprovalOpened { key, .. } | Change::ApprovalUpdated { key, .. } => {
                let view = self
                    .tracker
                    .get(key)
                    .and_then(|s| s.pending.as_ref())
                    .and_then(|p| p.view.as_ref())
                    .map(|v| {
                        let red = if v.destructive { "【注意】" } else { "" };
                        match &v.reason {
                            Some(r) => format!("{red}{}（{r}）", v.describe_zh()),
                            None => format!("{red}{}", v.describe_zh()),
                        }
                    })
                    .unwrap_or_else(|| "需要你确认一次操作".into());
                (key.clone(), format!("待确认：{view}（请回到电脑上确认）"))
            }
            Change::ApprovalClosed { key, reason, .. } => {
                let text = match reason {
                    CloseReason::HandledOnDesktop => "已在电脑上处理，提醒已撤回",
                    CloseReason::Interrupted => "任务已中断，提醒已撤回",
                    CloseReason::SessionEnded => "会话已结束，提醒已撤回",
                };
                (key.clone(), text.into())
            }
            Change::Notice { key, kind } => {
                let text = match kind {
                    NoticeKind::Completed {
                        duration_ms: Some(d),
                    } => format!("已完成，用时 {}", format_duration_zh(*d)),
                    NoticeKind::Completed { duration_ms: None } => "已完成".into(),
                    NoticeKind::Failed => "任务出错".into(),
                    NoticeKind::WaitingReply => "在等待你的回复".into(),
                    NoticeKind::Stale => "可能已停止（长时间没有新事件）".into(),
                };
                (key.clone(), text)
            }
        })
    }
}

fn cmd_status(paths: &Paths) -> Result<()> {
    let mut w = Watcher::new();
    w.tracker.stale_after_ms = desktop::stale_after_ms(paths);
    w.sync_instances(paths, true)?;
    w.poll();
    w.tracker.tick(now_ms());
    let mut sessions: Vec<_> = w
        .tracker
        .sessions()
        .filter(|s| s.state != SessionState::Ended)
        .collect();
    if sessions.is_empty() {
        println!("没有进行中的会话。");
        return Ok(());
    }
    sessions.sort_by_key(|s| {
        (
            std::cmp::Reverse(s.state.attention()),
            std::cmp::Reverse(s.last_event_at),
        )
    });
    let mut rows = vec![vec![
        "工具实例".into(),
        "项目".into(),
        "状态".into(),
        "工具调用".into(),
        "最近事件".into(),
        "待确认内容".into(),
    ]];
    for s in sessions {
        rows.push(vec![
            w.names.get(&s.instance_id).cloned().unwrap_or_default(),
            s.project.clone().unwrap_or_else(|| "-".into()),
            s.state.label_zh().into(),
            s.tool_calls.to_string(),
            fmt_ms(s.last_event_at),
            s.pending
                .as_ref()
                .and_then(|p| p.view.as_ref())
                .map(|v| v.describe_zh())
                .unwrap_or_default(),
        ]);
    }
    print!("{}", table(&rows));
    let sum = w.tracker.summary();
    println!(
        "\n运行中 {} · 待确认 {} · 等待回复 {} · 出错 {}",
        sum.running, sum.approvals, sum.waiting_reply, sum.errors
    );
    Ok(())
}

fn cmd_watch(paths: &Paths, from_start: bool) -> Result<()> {
    let mut w = Watcher::new();
    w.tracker.stale_after_ms = desktop::stale_after_ms(paths);
    w.sync_instances(paths, from_start)?;
    if w.readers.is_empty() {
        println!("没有打开采集开关的工具。先运行 aistate add <工具>。");
    }
    println!("正在实时显示状态变化，按 Ctrl+C 退出。");
    let mut last_sync = Instant::now();
    loop {
        let mut batch: Vec<(i64, Change)> = Vec::new();
        for (rec, changes) in w.poll() {
            batch.extend(changes.into_iter().map(|c| (rec.ts, c)));
        }
        if last_sync.elapsed() > Duration::from_secs(3) {
            for c in w.sync_instances(paths, false)? {
                batch.push((now_ms(), c));
            }
            last_sync = Instant::now();
        }
        for c in w.tracker.tick(now_ms()) {
            batch.push((now_ms(), c));
        }
        for (ts, c) in batch {
            if let Some((key, text)) = w.describe(&c) {
                println!("[{}] {}  {text}", fmt_ms(ts), w.label(&key));
            }
        }
        std::thread::sleep(Duration::from_millis(300));
    }
}

fn cmd_capture(paths: &Paths, q: &str, switch: Switch) -> Result<()> {
    let reg = Registry::load(paths)?;
    let inst = &reg.instances[find(&reg, q)?];
    let flag = paths.capture_flag(&inst.instance_id);
    match switch {
        Switch::On => {
            ensure_private_dir(flag.parent().unwrap())?;
            fs::write(&flag, b"")?;
            println!("已开启 {} 的原始输入采集（M0 实测用）。", inst.display_name);
            println!("注意：会完整记录提示词、命令和工具输出，只保存在本机：");
            println!("  {}", paths.capture_file(&inst.instance_id).display());
            println!("用完请运行：aistate capture {} off", inst.instance_id);
        }
        Switch::Off => {
            let _ = fs::remove_file(&flag);
            println!(
                "已关闭 {} 的原始输入采集。已记录的文件保留在：",
                inst.display_name
            );
            println!("  {}", paths.capture_file(&inst.instance_id).display());
        }
    }
    Ok(())
}
