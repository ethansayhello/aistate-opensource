//! 授权请求的操作摘要（D-15、技术方案 5.8）。
//!
//! 从工具调用参数中提取：操作类型、命令或路径的前 120 个字符、涉及的前 5 个文件和总数，
//! 并识别删除、移动、覆盖这类需要醒目显示的操作。只用于提醒展示，从不拦截任何操作。

use crate::util::{last_segment, truncate_chars};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::path::Path;

pub const SUMMARY_MAX_CHARS: usize = 120;
pub const MAX_FILES: usize = 5;
const FILE_MAX_CHARS: usize = 200;

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ActionType {
    RunCommand,
    DeleteFiles,
    MoveFiles,
    OverwriteFile,
    CreateFiles,
    ModifyFiles,
    Network,
    McpCall,
    Other,
}

impl ActionType {
    pub fn label_zh(self) -> &'static str {
        match self {
            ActionType::RunCommand => "执行命令",
            ActionType::DeleteFiles => "删除文件",
            ActionType::MoveFiles => "移动文件",
            ActionType::OverwriteFile => "覆盖文件",
            ActionType::CreateFiles => "创建文件",
            ActionType::ModifyFiles => "修改文件",
            ActionType::Network => "访问网络",
            ActionType::McpCall => "调用 MCP 工具",
            ActionType::Other => "其他操作",
        }
    }

    /// 删除、移动、覆盖：在手机和手表上用红色醒目显示（I-04a、W-14）。
    pub fn is_destructive(self) -> bool {
        matches!(
            self,
            ActionType::DeleteFiles | ActionType::MoveFiles | ActionType::OverwriteFile
        )
    }

    fn priority(self) -> u8 {
        match self {
            ActionType::DeleteFiles => 4,
            ActionType::MoveFiles => 3,
            ActionType::OverwriteFile => 2,
            ActionType::Network => 1,
            _ => 0,
        }
    }
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ApprovalView {
    pub action: ActionType,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub summary: Option<String>,
    /// 工具自带的请求说明，例如 Codex 授权请求中的
    /// “是否允许使用网络访问示例网站以获取页面标题？”（M0 实测，`tool_input.description`）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub files: Vec<String>,
    #[serde(default)]
    pub file_count: usize,
    #[serde(default)]
    pub destructive: bool,
}

impl ApprovalView {
    fn new(action: ActionType) -> Self {
        ApprovalView {
            action,
            tool_name: None,
            summary: None,
            reason: None,
            files: Vec::new(),
            file_count: 0,
            destructive: false,
        }
    }

    fn with_files(mut self, files: Vec<String>) -> Self {
        let mut unique: Vec<String> = Vec::new();
        for f in files {
            let f = f.trim().to_string();
            if !f.is_empty() && !unique.contains(&f) {
                unique.push(f);
            }
        }
        self.file_count = unique.len();
        self.files = unique
            .into_iter()
            .take(MAX_FILES)
            .map(|f| truncate_chars(&f, FILE_MAX_CHARS))
            .collect();
        self
    }

    /// 一行中文描述，例如“删除文件：src/a.ts 等 3 个文件”。
    pub fn describe_zh(&self) -> String {
        let label = self.action.label_zh();
        if let Some(first) = self.files.first() {
            if self.file_count > 1 {
                return format!("{label}：{first} 等 {} 个文件", self.file_count);
            }
            return format!("{label}：{first}");
        }
        if let Some(s) = &self.summary {
            return format!("{label}：{s}");
        }
        match &self.tool_name {
            Some(t) => format!("{label}（{t}）"),
            None => label.to_string(),
        }
    }
}

/// 根据工具名和参数生成操作摘要。`with_summary = false` 时只保留操作类型（D-15 关闭摘要）。
pub fn build(
    tool_name: &str,
    input: &Value,
    cwd: Option<&Path>,
    with_summary: bool,
) -> ApprovalView {
    let mut view = classify(tool_name, input, cwd);
    if !tool_name.is_empty() {
        view.tool_name = Some(truncate_chars(tool_name, 128));
    }
    view.destructive = view.action.is_destructive();
    view.reason = input
        .get("description")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| truncate_chars(s, SUMMARY_MAX_CHARS));
    if !with_summary {
        view.summary = None;
        view.reason = None;
        view.files.clear();
        view.file_count = 0;
    }
    view
}

fn classify(tool_name: &str, input: &Value, cwd: Option<&Path>) -> ApprovalView {
    let lname = tool_name.to_ascii_lowercase();

    if lname.starts_with("mcp__") {
        let mut v = ApprovalView::new(ActionType::McpCall);
        v.summary = compact_json(input);
        return v;
    }

    match lname.as_str() {
        "write" | "write_to_file" | "create_file" => {
            if let Some(path) = file_path(input) {
                let exists = resolve(&path, cwd).map(|p| p.exists()).unwrap_or(false);
                let action = if exists {
                    ActionType::OverwriteFile
                } else {
                    ActionType::CreateFiles
                };
                let mut v = ApprovalView::new(action).with_files(vec![path.clone()]);
                v.summary = Some(truncate_chars(&path, SUMMARY_MAX_CHARS));
                return v;
            }
        }
        "edit" | "multiedit" | "replace_in_file" | "str_replace" | "str_replace_editor"
        | "edit_file" | "notebookedit" => {
            if let Some(path) = file_path(input) {
                let mut v =
                    ApprovalView::new(ActionType::ModifyFiles).with_files(vec![path.clone()]);
                v.summary = Some(truncate_chars(&path, SUMMARY_MAX_CHARS));
                return v;
            }
        }
        "webfetch" | "web_fetch" | "websearch" | "web_search" => {
            let mut v = ApprovalView::new(ActionType::Network);
            v.summary = ["url", "query", "q"]
                .iter()
                .find_map(|k| input.get(*k).and_then(Value::as_str))
                .map(|s| truncate_chars(s, SUMMARY_MAX_CHARS));
            return v;
        }
        _ => {}
    }

    if let Some(cmd) = command_text(input) {
        return analyze_command(&cmd);
    }
    if let Some(patch) = ["patch", "input"]
        .iter()
        .find_map(|k| input.get(*k).and_then(Value::as_str))
        .filter(|s| s.contains("*** Begin Patch"))
    {
        return analyze_patch(patch);
    }
    if let Some(path) = file_path(input) {
        let mut v = ApprovalView::new(ActionType::Other).with_files(vec![path.clone()]);
        v.summary = Some(truncate_chars(&path, SUMMARY_MAX_CHARS));
        return v;
    }
    let mut v = ApprovalView::new(ActionType::Other);
    v.summary = compact_json(input);
    v
}

fn compact_json(input: &Value) -> Option<String> {
    match input {
        Value::Null => None,
        Value::Object(m) if m.is_empty() => None,
        _ => Some(truncate_chars(&input.to_string(), SUMMARY_MAX_CHARS)),
    }
}

fn file_path(input: &Value) -> Option<String> {
    [
        "file_path",
        "filePath",
        "path",
        "target_file",
        "notebook_path",
    ]
    .iter()
    .find_map(|k| input.get(*k).and_then(Value::as_str))
    .filter(|s| !s.trim().is_empty())
    .map(|s| s.to_string())
}

fn resolve(path: &str, cwd: Option<&Path>) -> Option<std::path::PathBuf> {
    let p = Path::new(path);
    if p.is_absolute() {
        Some(p.to_path_buf())
    } else {
        cwd.map(|c| c.join(p))
    }
}

/// 取出命令文本：字符串，或 `["bash", "-lc", "<脚本>"]` 这类数组。
fn command_text(input: &Value) -> Option<String> {
    let v = match input {
        Value::String(s) => return Some(s.clone()),
        _ => input.get("command").or_else(|| input.get("cmd"))?,
    };
    match v {
        Value::String(s) if !s.trim().is_empty() => Some(s.clone()),
        Value::Array(items) => {
            let parts: Vec<&str> = items.iter().filter_map(Value::as_str).collect();
            if parts.is_empty() {
                return None;
            }
            let shell = last_segment(parts[0]).unwrap_or_default();
            if parts.len() >= 3
                && matches!(shell.as_str(), "bash" | "sh" | "zsh" | "fish")
                && matches!(parts[1], "-c" | "-lc" | "-ic" | "-lic")
            {
                return Some(parts[2].to_string());
            }
            Some(parts.join(" "))
        }
        _ => None,
    }
}

/// 分析一段 shell 命令。
pub fn analyze_command(cmd: &str) -> ApprovalView {
    if cmd.contains("*** Begin Patch") {
        return analyze_patch(cmd);
    }
    let mut action = ActionType::RunCommand;
    let mut files: Vec<String> = Vec::new();
    for segment in split_segments(cmd) {
        let tokens = tokenize(&segment);
        if tokens.is_empty() {
            continue;
        }
        let (a, f) = classify_segment(&tokens);
        if a.priority() > action.priority() {
            action = a;
            files = f;
        } else if a == action && a != ActionType::RunCommand {
            files.extend(f);
        }
    }
    let mut v = ApprovalView::new(action).with_files(files);
    v.summary = Some(truncate_chars(cmd.trim(), SUMMARY_MAX_CHARS));
    v
}

/// 分析 Codex `apply_patch` 的补丁文本。
pub fn analyze_patch(text: &str) -> ApprovalView {
    let (mut deleted, mut moved, mut updated, mut added) = (vec![], vec![], vec![], vec![]);
    for line in text.lines() {
        let line = line.trim_end();
        if let Some(p) = line.strip_prefix("*** Delete File: ") {
            deleted.push(p.trim().to_string());
        } else if let Some(p) = line.strip_prefix("*** Move to: ") {
            moved.push(p.trim().to_string());
        } else if let Some(p) = line.strip_prefix("*** Update File: ") {
            updated.push(p.trim().to_string());
        } else if let Some(p) = line.strip_prefix("*** Add File: ") {
            added.push(p.trim().to_string());
        }
    }
    let action = if !deleted.is_empty() {
        ActionType::DeleteFiles
    } else if !moved.is_empty() {
        ActionType::MoveFiles
    } else if !updated.is_empty() {
        ActionType::ModifyFiles
    } else if !added.is_empty() {
        ActionType::CreateFiles
    } else {
        ActionType::Other
    };
    let mut files = deleted;
    files.extend(moved);
    files.extend(updated);
    files.extend(added);
    ApprovalView::new(action).with_files(files)
}

/// 按 `;`、`&&`、`||`、`|`、`&`、换行切分命令（引号内的不切）。
fn split_segments(cmd: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let (mut single, mut double, mut escaped) = (false, false, false);
    for c in cmd.chars() {
        if escaped {
            cur.push(c);
            escaped = false;
            continue;
        }
        match c {
            '\\' if !single => {
                cur.push(c);
                escaped = true;
            }
            '\'' if !double => {
                single = !single;
                cur.push(c);
            }
            '"' if !single => {
                double = !double;
                cur.push(c);
            }
            ';' | '\n' | '|' | '&' if !single && !double => {
                if !cur.trim().is_empty() {
                    out.push(std::mem::take(&mut cur));
                } else {
                    cur.clear();
                }
            }
            _ => cur.push(c),
        }
    }
    if !cur.trim().is_empty() {
        out.push(cur);
    }
    out
}

/// 简化的 shell 分词：去掉引号，处理反斜杠转义。
fn tokenize(segment: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut cur = String::new();
    let mut has = false;
    let (mut single, mut double) = (false, false);
    let mut chars = segment.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            '\'' if !double => {
                single = !single;
                has = true;
            }
            '"' if !single => {
                double = !double;
                has = true;
            }
            // 只有后面跟 shell 特殊字符时才是转义；否则保留反斜杠（Windows 路径）
            '\\' if !single => {
                match chars.peek() {
                    Some(&n) if n.is_whitespace() || "'\"\\$`;&|()<>".contains(n) => {
                        cur.push(n);
                        chars.next();
                    }
                    _ => cur.push('\\'),
                }
                has = true;
            }
            c if c.is_whitespace() && !single && !double => {
                if has {
                    tokens.push(std::mem::take(&mut cur));
                    has = false;
                }
            }
            _ => {
                cur.push(c);
                has = true;
            }
        }
    }
    if has {
        tokens.push(cur);
    }
    tokens
}

fn is_env_assignment(t: &str) -> bool {
    match t.split_once('=') {
        Some((name, _)) => {
            !name.is_empty()
                && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
                && !name.chars().next().unwrap().is_ascii_digit()
        }
        None => false,
    }
}

fn program_name(t: &str) -> String {
    let base = last_segment(t).unwrap_or_default().to_ascii_lowercase();
    base.strip_suffix(".exe")
        .map(str::to_string)
        .unwrap_or(base)
}

/// Windows 命令的 `/s`、`/q` 这类参数。
fn is_windows_switch(t: &str) -> bool {
    t.len() == 2
        && t.starts_with('/')
        && t.chars()
            .nth(1)
            .map(|c| c.is_ascii_alphabetic())
            .unwrap_or(false)
}

fn classify_segment(tokens: &[String]) -> (ActionType, Vec<String>) {
    let mut i = 0;
    while i < tokens.len() {
        let t = tokens[i].as_str();
        if is_env_assignment(t)
            || matches!(t, "sudo" | "env" | "command" | "nohup" | "time" | "exec")
        {
            i += 1;
        } else {
            break;
        }
    }
    let Some(first) = tokens.get(i) else {
        return (ActionType::RunCommand, vec![]);
    };
    let prog = program_name(first);
    let args = &tokens[i + 1..];
    let windows_prog = matches!(prog.as_str(), "del" | "erase" | "rd" | "rmdir" | "move");
    let operands = |list: &[String]| -> Vec<String> {
        list.iter()
            .filter(|a| !a.starts_with('-') && !(windows_prog && is_windows_switch(a)))
            .filter(|a| !a.starts_with('>') && !a.contains("&>"))
            .cloned()
            .collect()
    };

    let result = match prog.as_str() {
        "rm" | "unlink" | "shred" | "rmdir" | "del" | "erase" | "rd" | "remove-item" | "ri"
        | "trash" => Some((ActionType::DeleteFiles, operands(args))),
        "git" => {
            let ops = operands(args);
            match ops.first().map(String::as_str) {
                Some("rm") => Some((ActionType::DeleteFiles, ops[1..].to_vec())),
                Some("clean") => Some((ActionType::DeleteFiles, vec![])),
                _ => None,
            }
        }
        "find" => {
            let deletes = args.iter().any(|a| a == "-delete")
                || args
                    .windows(2)
                    .any(|w| w[0] == "-exec" && program_name(&w[1]) == "rm");
            deletes.then(|| {
                (
                    ActionType::DeleteFiles,
                    operands(args).into_iter().take(1).collect(),
                )
            })
        }
        "xargs" => args
            .iter()
            .any(|a| program_name(a) == "rm")
            .then(|| (ActionType::DeleteFiles, vec![])),
        "mv" | "move" | "move-item" | "rename-item" => {
            Some((ActionType::MoveFiles, operands(args)))
        }
        _ => None,
    };
    if let Some(r) = result {
        return r;
    }

    // `> 文件` 覆盖写入（不含 `>>` 追加、`2>`、`>&`、/dev/null）
    let mut idx = 0;
    while idx < tokens.len() {
        let t = tokens[idx].as_str();
        let target = if t == ">" || t == "1>" {
            tokens.get(idx + 1).map(String::as_str)
        } else if let Some(rest) = t.strip_prefix('>') {
            (!rest.is_empty() && !rest.starts_with('>') && !rest.starts_with('&')).then_some(rest)
        } else {
            None
        };
        if let Some(target) = target {
            if target != "/dev/null"
                && !target.starts_with('&')
                && !target.eq_ignore_ascii_case("nul")
            {
                return (ActionType::OverwriteFile, vec![target.to_string()]);
            }
        }
        idx += 1;
    }
    // 访问网络的命令（Codex 默认沙箱禁止联网，这类命令常触发授权请求，M0 实测）
    if matches!(
        prog.as_str(),
        "curl" | "wget" | "http" | "https" | "invoke-webrequest" | "iwr" | "invoke-restmethod"
    ) {
        return (ActionType::Network, vec![]);
    }
    (ActionType::RunCommand, vec![])
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn plain_command() {
        let v = build("Bash", &json!({"command": "npm install"}), None, true);
        assert_eq!(v.action, ActionType::RunCommand);
        assert_eq!(v.summary.as_deref(), Some("npm install"));
        assert!(!v.destructive);
        assert_eq!(v.describe_zh(), "执行命令：npm install");
    }

    #[test]
    fn rm_with_flags_and_chain() {
        let v = analyze_command("cd src && rm -rf old/a.ts 'old/b c.ts' old/d.ts");
        assert_eq!(v.action, ActionType::DeleteFiles);
        assert_eq!(v.files, vec!["old/a.ts", "old/b c.ts", "old/d.ts"]);
        assert_eq!(v.file_count, 3);
        assert_eq!(v.describe_zh(), "删除文件：old/a.ts 等 3 个文件");
    }

    #[test]
    fn delete_beats_other_actions() {
        let v = analyze_command("mv a b; git rm -r --cached x y");
        assert_eq!(v.action, ActionType::DeleteFiles);
        assert_eq!(v.files, vec!["x", "y"]);
    }

    #[test]
    fn env_and_sudo_prefix() {
        assert_eq!(
            analyze_command("FOO=1 sudo rm x").action,
            ActionType::DeleteFiles
        );
        assert_eq!(analyze_command("/bin/rm -f x").files, vec!["x"]);
    }

    #[test]
    fn find_delete_and_xargs() {
        let v = analyze_command("find ./build -name '*.o' -delete");
        assert_eq!(v.action, ActionType::DeleteFiles);
        assert_eq!(v.files, vec!["./build"]);
        assert_eq!(
            analyze_command("ls | xargs rm").action,
            ActionType::DeleteFiles
        );
    }

    #[test]
    fn redirect_overwrite() {
        let v = analyze_command("echo hi > notes.txt");
        assert_eq!(v.action, ActionType::OverwriteFile);
        assert_eq!(v.files, vec!["notes.txt"]);
        assert_eq!(
            analyze_command("echo hi >> log.txt").action,
            ActionType::RunCommand
        );
        assert_eq!(
            analyze_command("make 2>&1 > /dev/null").action,
            ActionType::RunCommand
        );
    }

    #[test]
    fn quoted_separators_do_not_split() {
        let v = analyze_command("echo 'a; rm -rf /' ");
        assert_eq!(v.action, ActionType::RunCommand);
    }

    #[test]
    fn windows_commands() {
        let v = analyze_command("del /q /s build\\out.txt");
        assert_eq!(v.action, ActionType::DeleteFiles);
        assert_eq!(v.files, vec!["build\\out.txt"]);
        assert_eq!(
            analyze_command("Remove-Item -Recurse dist").files,
            vec!["dist"]
        );
    }

    #[test]
    fn codex_command_array() {
        let v = build(
            "shell",
            &json!({"command": ["bash", "-lc", "rm a.txt"]}),
            None,
            true,
        );
        assert_eq!(v.action, ActionType::DeleteFiles);
        assert_eq!(v.summary.as_deref(), Some("rm a.txt"));
    }

    #[test]
    fn apply_patch_delete() {
        let patch = "*** Begin Patch\n*** Delete File: src/old/a.ts\n*** Delete File: src/old/b.ts\n*** Update File: src/main.ts\n@@\n-x\n+y\n*** End Patch\n";
        let v = build("apply_patch", &json!({"command": patch}), None, true);
        assert_eq!(v.action, ActionType::DeleteFiles);
        assert_eq!(v.files, vec!["src/old/a.ts", "src/old/b.ts", "src/main.ts"]);
        assert_eq!(v.file_count, 3);
        assert!(v.destructive);
    }

    #[test]
    fn write_overwrite_vs_create() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("exists.txt"), "x").unwrap();
        let v = build(
            "Write",
            &json!({"file_path": "exists.txt"}),
            Some(dir.path()),
            true,
        );
        assert_eq!(v.action, ActionType::OverwriteFile);
        assert!(v.destructive);
        let v = build(
            "write_to_file",
            &json!({"filePath": "new.txt"}),
            Some(dir.path()),
            true,
        );
        assert_eq!(v.action, ActionType::CreateFiles);
    }

    #[test]
    fn edit_network_mcp() {
        assert_eq!(
            build("Edit", &json!({"file_path": "a.rs"}), None, true).action,
            ActionType::ModifyFiles
        );
        let n = build(
            "WebFetch",
            &json!({"url": "https://example.com"}),
            None,
            true,
        );
        assert_eq!(n.action, ActionType::Network);
        assert_eq!(n.summary.as_deref(), Some("https://example.com"));
        assert_eq!(
            build("mcp__fs__write", &json!({"a": 1}), None, true).action,
            ActionType::McpCall
        );
    }

    /// M0 实测：Codex 桌面版授权请求的 tool_input（访问网络被沙箱拦截后申请提权）。
    #[test]
    fn codex_network_escalation_sample() {
        let input = json!({
            "command": "curl -L -s https://example.org",
            "description": "是否允许使用网络访问示例网站以获取页面标题？",
            "sandbox_permissions": "require_escalated"
        });
        let v = build("Bash", &input, None, true);
        assert_eq!(v.action, ActionType::Network);
        assert_eq!(v.summary.as_deref(), Some("curl -L -s https://example.org"));
        assert_eq!(
            v.reason.as_deref(),
            Some("是否允许使用网络访问示例网站以获取页面标题？")
        );
        assert!(!v.destructive);
        // 下载后覆盖文件时按覆盖处理
        assert_eq!(
            analyze_command("curl -s https://x > out.html").action,
            ActionType::OverwriteFile
        );
        // 删除仍然优先
        assert_eq!(
            analyze_command("curl https://x; rm a").action,
            ActionType::DeleteFiles
        );
    }

    #[test]
    fn summary_can_be_disabled() {
        let v = build(
            "Bash",
            &json!({"command": "rm -rf secret", "description": "删除 secret"}),
            None,
            false,
        );
        assert_eq!(v.action, ActionType::DeleteFiles);
        assert!(v.summary.is_none());
        assert!(v.reason.is_none());
        assert!(v.files.is_empty());
        assert_eq!(v.file_count, 0);
        assert!(v.destructive);
    }

    #[test]
    fn long_command_is_truncated_and_files_capped() {
        let files: Vec<String> = (0..9).map(|i| format!("f{i}")).collect();
        let cmd = format!("rm {} {}", files.join(" "), "x".repeat(200));
        let v = analyze_command(&cmd);
        assert_eq!(
            v.summary.as_ref().unwrap().chars().count(),
            SUMMARY_MAX_CHARS
        );
        assert_eq!(v.files.len(), MAX_FILES);
        assert_eq!(v.file_count, 10);
    }
}
