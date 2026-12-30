#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

node --test server/*.test.mjs
mkdir -p target/sync
xcrun swiftc -parse-as-library -module-cache-path "$PWD/target/sync/modules" \
  apps/shared/Language.swift apps/shared/SyncProtocol.swift apps/shared/CompanionState.swift apps/macos/TaskTitle.swift \
  apps/macos/TurnReader.swift scripts/PreviewProbe.swift -o target/sync/preview-probe
target/sync/preview-probe
xcrun swiftc -parse-as-library -module-cache-path "$PWD/target/sync/modules" \
  apps/macos/TaskTitle.swift scripts/TaskTitleProbe.swift -o target/sync/title-probe
target/sync/title-probe
xcrun swiftc -parse-as-library -module-cache-path "$PWD/target/sync/modules" \
  apps/shared/Language.swift apps/shared/SyncProtocol.swift apps/shared/CompanionState.swift apps/macos/SyncOutbox.swift scripts/SyncProbe.swift -o target/sync/probe
data="$(mktemp -d "$PWD/target/sync/run.XXXXXX")"
port="${AISTATE_TEST_PORT:-18787}"
PORT="$port" AISTATE_RELAY_DATA="$data/relay.json" node server/relay.mjs > "$data/relay.log" 2>&1 &
relay_pid=$!
trap 'kill "$relay_pid" 2>/dev/null || true' EXIT
for ((i = 0; i < 20; i++)); do
  if curl -fsS "http://127.0.0.1:$port/health" >/dev/null 2>&1; then
    kill -0 "$relay_pid"
    target/sync/probe "http://127.0.0.1:$port" "$data"
    if rg -q 'Private Mac' "$data/relay.json"; then
      echo 'The relay stored plaintext' >&2
      exit 1
    fi
    exit 0
  fi
  sleep 0.2
done
cat "$data/relay.log" >&2
exit 1
