#!/bin/bash
# Run only on a disposable, booted iPhone/Watch pair. No direct simulator link or Watch relay reads.
set -euo pipefail
cd "$(dirname "$0")/.."
phone="${1:?Specify the paired test phone UUID}"
watch="${2:?Specify the paired test watch UUID}"
bundle="${AISTATE_BUNDLE_PREFIX:-com.aistate}.phone"
work="$(mktemp -d "$PWD/target/apple/native-watch.XXXXXX")"
echo "Native test report $work"
project="$(python3 scripts/generate-apple-project.py)"
data="$PWD/target/apple/PhoneUITest"
xcodebuild -project "$project" -scheme AIStatePhone -destination "platform=iOS Simulator,id=$phone" \
    -derivedDataPath "$data" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- build >"$work/build.log" 2>&1
start=$(date '+%Y-%m-%d %H:%M:%S')
unset SIMCTL_CHILD_AISTATE_SIM_WATCH
export TEST_RUNNER_AISTATE_WC_ONLY=1
result=0
# XCTest can remove the companion when replacing the phone app.
bash scripts/test-apple-ui.sh "$phone" >"$work/ui.log" 2>&1 &
runner=$!
while kill -0 "$runner" 2>/dev/null; do
    if grep -Fq "Launch $bundle" "$work/ui.log" 2>/dev/null; then
        xcrun simctl install "$watch" "$data/Build/Products/Debug-watchsimulator/AIStateWatch.app"
        SIMCTL_CHILD_AISTATE_WC_ONLY=1 xcrun simctl launch --terminate-running-process "$watch" "$bundle.watchkitapp"
        break
    fi
    sleep 0.5
done
wait "$runner" || result=$?
for id in "$watch" "$phone"; do
    xcrun simctl spawn "$id" log show --info --start "$start" --predicate \
        'subsystem == "com.aistate.sync" OR (process == "wcd" AND (eventMessage CONTAINS "initial set up failed" OR eventMessage CONTAINS "appconduitd.device-connection was invalidated"))' >"$work/$id.log"
done
grep -E 'TEST (SUCCEEDED|FAILED)|Executed 2 tests' "$work/ui.log" | tail -2 || true
if [[ "$result" != 0 ]]; then exit "$result"; fi
python3 - "$work/$watch.log" "$work/$phone.log" <<'PY'
import re
import sys
from pathlib import Path

watch, phone = [Path(p).read_text() for p in sys.argv[1:]]
if "SimulatorWatchLink" in watch + phone:
    sys.exit("Unexpected simulator fallback")
receipts = set(re.findall(r"Watch acknowledged snapshot (\d+)", phone))
expected = ["running", "awaiting_approval", "completed", "stale", "running", "empty", "running", "empty"]
for seq, phase in re.findall(r"WC test applied (\d+) (\w+)", watch):
    if expected and phase == expected[0] and seq in receipts:
        print("Matched Watch receipt", seq, expected.pop(0))
if expected:
    sys.exit(f"Native WCSession did not confirm {expected}. Check the paired device logs.")
print("Native WatchConnectivity delivery passed")
PY
