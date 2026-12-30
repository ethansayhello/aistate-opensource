//! 各适配器按字段白名单提取事件信息，避免将原始输入写入队列。

use crate::event::{HookRecord, RECORD_VERSION};
use crate::summary;
use crate::util::{last_segment, sha256_hex, truncate_chars};
use serde_json::{Map, Value};
use std::path::Path;

/// 投影选项。
#[derive(Debug, Clone)]
pub struct ProjectOptions {
    /// 是否在授权请求中保留操作摘要（D-15，可在隐私设置中关闭）。
    pub with_summary: bool,
}

impl Default for ProjectOptions {
    fn default() -> Self {
        ProjectOptions { with_summary: true }
    }
}

const ID_MAX: usize = 256;

pub(crate) fn str_field<'a>(input: &'a Value, key: &str) -> Option<&'a str> {
    input.get(key).and_then(Value::as_str)
}

pub(crate) fn bounded(input: &Value, key: &str, max: usize) -> Option<String> {
    str_field(input, key)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| truncate_chars(s, max))
}

/// 有效 ID：非空且不超过 256 个字符。ID 不截断，避免前缀碰撞。
pub(crate) fn valid_id(v: Option<&Value>) -> Option<String> {
    let s = v?.as_str()?.trim();
    (!s.is_empty() && s.chars().count() <= ID_MAX).then(|| s.to_string())
}

/// `tool_use_id` 与 `call_id` 都存在时必须一致。
fn call_id(input: &Value) -> Option<String> {
    let ids: Vec<&str> = ["tool_use_id", "call_id", "tool_call_id"]
        .iter()
        .filter_map(|k| str_field(input, k))
        .map(str::trim)
        .collect();
    let first = *ids.first()?;
    (!first.is_empty() && first.chars().count() <= ID_MAX && ids.iter().all(|i| *i == first))
        .then(|| first.to_string())
}

/// 参数的稳定哈希（键排序、去掉 description），不保存参数本身。
fn tool_key(tool_name: &str, input: &Value) -> Option<String> {
    let ti = input.get("tool_input")?;
    if !ti.is_object() {
        return None;
    }
    fn stable(v: &Value) -> Value {
        match v {
            Value::Array(a) => Value::Array(a.iter().map(stable).collect()),
            Value::Object(m) => {
                let mut keys: Vec<&String> = m.keys().filter(|k| *k != "description").collect();
                keys.sort();
                let mut out = Map::new();
                for k in keys {
                    out.insert(k.clone(), stable(&m[k]));
                }
                Value::Object(out)
            }
            other => other.clone(),
        }
    }
    let canonical = Value::Array(vec![Value::String(tool_name.to_lowercase()), stable(ti)]);
    Some(format!(
        "sha256:{}",
        sha256_hex(canonical.to_string().as_bytes())
    ))
}

/// 从工具输出中只识别结果类别。
fn tool_outcome(input: &Value) -> Option<String> {
    let raw = input
        .get("tool_response")
        .or_else(|| input.get("tool_result"))
        .or_else(|| input.get("tool_output"))
        .or_else(|| input.get("output"))?;
    let parsed;
    let obj = match raw {
        Value::String(s) => {
            parsed = serde_json::from_str::<Value>(s).ok()?;
            &parsed
        }
        v => v,
    };
    let o = obj.as_object()?;
    let truthy = |k: &str| o.get(k).and_then(Value::as_bool) == Some(true);
    let falsy = |k: &str| o.get(k).and_then(Value::as_bool) == Some(false);
    let r = if truthy("cancelled") || truthy("canceled") {
        "cancelled"
    } else if truthy("isError") || truthy("is_error") || falsy("success") {
        "failed"
    } else if o.get("answers").map(Value::is_object).unwrap_or(false) {
        "answered"
    } else if truthy("accepted") {
        "accepted"
    } else {
        return None;
    };
    Some(r.to_string())
}

const STOP_REASONS: [&str; 6] = [
    "completed",
    "cancelled",
    "canceled",
    "interrupted",
    "error",
    "failed",
];

/// 投影所有工具都有的公共字段。会话 ID 无效时返回 None（不创建无法归属的会话）。
pub(crate) fn base_record(
    source: &str,
    event: &str,
    input: &Value,
    instance_id: &str,
    now_ms: i64,
    opts: &ProjectOptions,
) -> Option<HookRecord> {
    if let Some(name) = str_field(input, "hook_event_name") {
        if name != event {
            return None;
        }
    }
    let session_id = valid_id(input.get("session_id"))?;
    let tool_name = bounded(input, "tool_name", 128);
    let cwd = str_field(input, "cwd");
    let mut rec = HookRecord {
        v: RECORD_VERSION,
        ts: now_ms,
        source: source.to_string(),
        instance_id: instance_id.to_string(),
        event: event.to_string(),
        session_id,
        turn_id: valid_id(input.get("turn_id")).or_else(|| valid_id(input.get("generation_id"))),
        agent_id: valid_id(input.get("agent_id")),
        call_id: call_id(input),
        tool_key: tool_name.as_deref().and_then(|t| tool_key(t, input)),
        permission_mode: bounded(input, "permission_mode", 64),
        notification_type: bounded(input, "notification_type", 128),
        tool_outcome: tool_outcome(input),
        final_stop_reason: str_field(input, "final_stop_reason")
            .filter(|r| STOP_REASONS.contains(r))
            .map(str::to_string),
        cwd_name: cwd.and_then(last_segment).map(|s| truncate_chars(&s, 128)),
        tool_name,
        ..Default::default()
    };
    if event == "PermissionRequest" {
        let tool = rec.tool_name.clone().unwrap_or_default();
        let ti = input.get("tool_input").cloned().unwrap_or(Value::Null);
        rec.approval = Some(summary::build(
            &tool,
            &ti,
            cwd.map(Path::new),
            opts.with_summary,
        ));
    }
    Some(rec)
}
