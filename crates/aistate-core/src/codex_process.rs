//! Local-only evidence that a pending Codex shell command has actually started.
//! Never grant permissions, inspect process environments or persist arguments.
use crate::util::sha256_hex;
use serde::{Deserialize, Serialize};
use std::path::Path;
use std::process::Command;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Hash)]
pub struct Execution {
    parent: i32,
    born: u64,
    digest: String,
}

fn info(pid: i32) -> Option<libc::proc_bsdinfo> {
    if pid <= 1 {
        return None;
    }
    let mut data = std::mem::MaybeUninit::<libc::proc_bsdinfo>::uninit();
    let size = std::mem::size_of_val(&data) as i32;
    // SAFETY: the flavor selects proc_bsdinfo. Only read a complete result.
    unsafe {
        if libc::proc_pidinfo(
            pid,
            libc::PROC_PIDTBSDINFO,
            0,
            data.as_mut_ptr().cast(),
            size,
        ) != size
        {
            return None;
        }
        let data = data.assume_init();
        (data.pbi_uid == libc::getuid()).then_some(data)
    }
}

fn name(data: &libc::proc_bsdinfo) -> String {
    data.pbi_comm
        .iter()
        .take_while(|&&c| c != 0)
        .map(|&c| c as u8 as char)
        .collect()
}

fn born(data: &libc::proc_bsdinfo) -> u64 {
    data.pbi_start_tvsec * 1_000_000 + data.pbi_start_tvusec
}

fn directory(pid: i32) -> Option<String> {
    let mut data = std::mem::MaybeUninit::<libc::proc_vnodepathinfo>::uninit();
    let size = std::mem::size_of_val(&data) as i32;
    // SAFETY: the kernel fills this flavor's exact buffer, checked before access.
    let data = unsafe {
        if libc::proc_pidinfo(
            pid,
            libc::PROC_PIDVNODEPATHINFO,
            0,
            data.as_mut_ptr().cast(),
            size,
        ) != size
        {
            return None;
        }
        data.assume_init()
    };
    String::from_utf8(
        data.pvi_cdir
            .vip_path
            .iter()
            .flatten()
            .take_while(|&&c| c != 0)
            .map(|&c| c as u8)
            .collect(),
    )
    .ok()
}

fn digest(cwd: &str, command: &str) -> String {
    sha256_hex(format!("{cwd}\0{command}").as_bytes())
}

fn shell_command(line: &str) -> Option<&str> {
    let (shell, args) = line.strip_suffix('\n')?.split_once(' ')?;
    if !matches!(
        shell,
        "/bin/zsh" | "/bin/bash" | "/bin/sh" | "zsh" | "bash" | "sh"
    ) {
        return None;
    }
    args.strip_prefix("-lc ")
        .or_else(|| args.strip_prefix("-c "))
}

impl Execution {
    pub fn capture(input: &serde_json::Value) -> Option<Self> {
        let cmd = input["tool_input"]["command"].as_str()?;
        if cmd.is_empty() || cmd.contains(['\n', '\r']) {
            return None;
        }
        let cwd = Path::new(input["cwd"].as_str()?).canonicalize().ok()?;
        // SAFETY: getppid takes no pointers.
        let mut pid = unsafe { libc::getppid() };
        for _ in 0..3 {
            let parent = info(pid)?;
            match name(&parent).as_str() {
                "codex" => {
                    return Some(Self {
                        parent: pid,
                        born: born(&parent),
                        digest: digest(cwd.to_str()?, cmd),
                    })
                }
                "sh" | "bash" | "zsh" => pid = parent.pbi_ppid as i32,
                _ => return None,
            }
        }
        None
    }

    pub fn started(&self, since: i64, now: i64) -> Option<i64> {
        let parent = info(self.parent)?;
        if born(&parent) != self.born || name(&parent) != "codex" {
            return None;
        }
        let mut children = [0i32; 128];
        // SAFETY: fixed, initialized pid buffer with its size in bytes.
        let count = unsafe {
            libc::proc_listchildpids(
                self.parent,
                children.as_mut_ptr().cast(),
                std::mem::size_of_val(&children) as i32,
            )
        };
        if count <= 0 {
            return None;
        }
        children.into_iter().filter(|&pid| pid > 1).find_map(|pid| {
            let child = info(pid)?;
            let start = (born(&child) / 1000) as i64;
            if child.pbi_ppid != self.parent as u32
                || !(since..=now).contains(&start)
                || !matches!(name(&child).as_str(), "zsh" | "bash" | "sh")
            {
                return None;
            }
            let cwd = directory(pid)?;
            let args = Command::new("/bin/ps")
                .args(["-ww", "-p", &pid.to_string(), "-o", "command="])
                .output()
                .ok()?;
            if !args.status.success() {
                return None;
            }
            let command = shell_command(std::str::from_utf8(&args.stdout).ok()?)?;
            (self.digest == digest(&cwd, command) && born(&info(pid)?) == born(&child))
                .then_some(start)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn exact_shell_and_directory_only() {
        assert_eq!(
            shell_command("/bin/zsh -lc sleep 2 && echo hi\n"),
            Some("sleep 2 && echo hi")
        );
        assert_eq!(shell_command("echo /bin/zsh -lc sleep 2\n"), None);
        assert_ne!(digest("/tmp/one", "sleep 2"), digest("/tmp/two", "sleep 2"));
        assert_ne!(
            digest("/tmp/one", "sleep 2"),
            digest("/tmp/one", "sleep 20")
        );
    }
}
