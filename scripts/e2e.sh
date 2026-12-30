#!/bin/bash
# 端到端演练：全部在 target/e2e 下进行，不接触真实的 ~/.codex、~/.workbuddy 等配置。
# 用法：. scripts/dev-env.sh && cargo build --release && bash scripts/e2e.sh
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$REPO/target/release"
mkdir -p "$REPO/target/e2e"
WORK="$(mktemp -d "$REPO/target/e2e/run.XXXXXX")"
mkdir -p "$WORK/codex-home" "$WORK/workbuddy-home"

export AISTATE_HOME="$WORK/aistate-home"
A="$BIN/aistate"

# 模拟的 Codex 配置目录：预先配置一个独立的 Stop Hook
cat > "$WORK/codex-home/config.toml" <<'EOF'
model = "test"
EOF
cat > "$WORK/codex-home/hooks.json" <<'EOF'
{
  "hooks": {
    "Stop": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "/opt/example/bin/event-hook codex Stop",
            "timeout": 10
          }
        ]
      }
    ]
  }
}
EOF
cp "$WORK/codex-home/hooks.json" "$WORK/codex-hooks.original.json"

# 模拟的 WorkBuddy 配置目录：已有其他设置
cat > "$WORK/workbuddy-home/settings.json" <<'EOF'
{
  "enabledPlugins": {"x": true},
  "sandbox": {"enabled": false}
}
EOF
cp "$WORK/workbuddy-home/settings.json" "$WORK/workbuddy-settings.original.json"

step() { printf '\n==== %s ====\n' "$*"; }

step "添加 Codex（自定义目录）"
"$A" add codex --dir "$WORK/codex-home" --name "Codex 测试"

step "添加 WorkBuddy（自定义目录）"
"$A" add workbuddy --dir "$WORK/workbuddy-home"

step "列表"
"$A" list

CODEX_ID=$("$A" list | awk '/Codex 测试/ {print $NF}')
WB_ID=$("$A" list | awk '/WorkBuddy/ {print $NF}')
HOOK="$AISTATE_HOME/bin/aistate-hook"

# 模拟 Codex 调用 Hook。注意：不设置 AISTATE_HOME，验证采集程序能根据自身位置找到根目录
call() {
  local tool=$1 event=$2 id=$3 json=$4
  env -u AISTATE_HOME "$HOOK" "$tool" "$event" --instance "$id" <<<"$json"
}

step "模拟一次 Codex 任务：删除文件前需要确认，在电脑上允许后继续"
call codex SessionStart "$CODEX_ID" '{"session_id":"s1","hook_event_name":"SessionStart","cwd":"/Users/demo/aistate","source":"startup"}'
call codex UserPromptSubmit "$CODEX_ID" '{"session_id":"s1","turn_id":"t1","hook_event_name":"UserPromptSubmit","cwd":"/Users/demo/aistate","prompt":"清理旧文件"}'
call codex PreToolUse "$CODEX_ID" '{"session_id":"s1","turn_id":"t1","hook_event_name":"PreToolUse","cwd":"/Users/demo/aistate","tool_name":"Bash","tool_use_id":"c1","tool_input":{"command":"rm -rf src/old/a.ts src/old/b.ts src/old/c.ts"}}'
call codex PermissionRequest "$CODEX_ID" '{"session_id":"s1","turn_id":"t1","hook_event_name":"PermissionRequest","cwd":"/Users/demo/aistate","tool_name":"Bash","tool_use_id":"c1","tool_input":{"command":"rm -rf src/old/a.ts src/old/b.ts src/old/c.ts"}}'

step "状态：应为待确认，并显示要删除的文件"
"$A" status

call codex PostToolUse "$CODEX_ID" '{"session_id":"s1","turn_id":"t1","hook_event_name":"PostToolUse","cwd":"/Users/demo/aistate","tool_name":"Bash","tool_use_id":"c1","tool_response":{"success":true}}'
call codex Stop "$CODEX_ID" '{"session_id":"s1","turn_id":"t1","hook_event_name":"Stop","cwd":"/Users/demo/aistate"}'

step "WorkBuddy：AI 在对话中提问（不是授权请求）"
OUT=$(call workbuddy Notification "$WB_ID" '{"session_id":"w1","hook_event_name":"Notification","cwd":"/Users/demo/site","notification_type":"permission_prompt","message":"WorkBuddy needs your permission to use AskUserQuestion"}')
echo "WorkBuddy Hook 输出：$OUT"

step "状态：Codex 已完成，WorkBuddy 等待回复"
"$A" status

step "队列中不应出现提示词或完整路径"
if grep -R -e "清理旧文件" -e "/Users/demo" "$AISTATE_HOME/spool" >/dev/null; then
  echo "失败：队列中出现了不应保存的内容"; exit 1
else
  echo "通过"
fi

step "详情（应为采集已验证，三个接入步骤都完成）"
"$A" show "$CODEX_ID"

step "关闭 WorkBuddy 开关后，事件不再记录"
"$A" off "$WB_ID"
BEFORE=$(wc -l < "$AISTATE_HOME/spool/$WB_ID/events.spool")
call workbuddy Stop "$WB_ID" '{"session_id":"w1","hook_event_name":"Stop"}' >/dev/null
AFTER=$(wc -l < "$AISTATE_HOME/spool/$WB_ID/events.spool")
[ "$BEFORE" = "$AFTER" ] && echo "通过：关闭后没有新增事件" || { echo "失败"; exit 1; }
"$A" on "$WB_ID"

step "重新检查"
"$A" check

step "移除 Codex（只删除 AIState 的条目），配置文件应与接入前一致"
"$A" remove "$CODEX_ID"
python3 - "$WORK/codex-home/hooks.json" "$WORK/codex-hooks.original.json" <<'EOF'
import json, sys
a, b = (json.load(open(p)) for p in sys.argv[1:3])
print("通过：与接入前一致" if a == b else "失败：与接入前不一致"); sys.exit(0 if a == b else 1)
EOF

step "移除 WorkBuddy（从接入前的备份恢复整个文件）"
"$A" remove "$WB_ID" --restore-backup
cmp -s "$WORK/workbuddy-home/settings.json" "$WORK/workbuddy-settings.original.json" \
  && echo "通过：与接入前逐字节一致" || { echo "失败"; exit 1; }

step "全部完成"
