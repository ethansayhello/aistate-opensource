#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
AISTATE_RELAY_HOST=$(python3 scripts/project_config.py)
export AISTATE_RELAY_HOST
: "${AISTATE_RELAY_HOST:?Configure the test relay host}"
mkdir -p target/test-env
dir=$(mktemp -d "$PWD/target/test-env/probe.XXXXXXXX")
xcrun swiftc -D AISTATE_STAGING -D AISTATE_PROBE -parse-as-library -module-cache-path "$PWD/target/sync/modules" \
    apps/shared/Language.swift apps/shared/SyncProtocol.swift apps/shared/CompanionState.swift \
    apps/macos/SyncOutbox.swift scripts/SyncProbe.swift -o "$dir/probe"
"$dir/probe" "https://$AISTATE_RELAY_HOST/test" "$dir"
