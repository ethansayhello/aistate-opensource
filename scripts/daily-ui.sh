#!/bin/bash
# Internal runner. The Python entrypoint validates the dedicated simulator pair.
set -euo pipefail
cd "$(dirname "$0")/.."
phone=$1 watch=$2 dir=$3
# Uninstalling an iOS app preserves its keychain. Use a fresh access group on every run.
export AISTATE_DAILY=1 AISTATE_BUNDLE_PREFIX="com.aistate.dailyqa.run$(uuidgen | tr -d '-')"
printf '%s\n' "$AISTATE_BUNDLE_PREFIX" >"$dir/prefix"
bundle=$AISTATE_BUNDLE_PREFIX.phone
project=$(python3 scripts/generate-apple-project.py)
data="$PWD/target/daily-apple/BuildData"
args=(-project "$project" -scheme AIStatePhone -destination "platform=iOS Simulator,id=$phone"
      -derivedDataPath "$data" -parallel-testing-enabled NO CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=-)
xcodebuild "${args[@]}" build-for-testing >"$dir/build.log" 2>&1
echo "Simulator build passed"
node server/admin.mjs init "$dir/relay.json.admin" >/dev/null
node scripts/simulator-relay.mjs "$dir" "$phone" "$bundle" >"$dir/relay.log" 2>&1 &
relay=$!
trap 'kill "$relay" 2>/dev/null || true' EXIT
for _ in {1..100}; do
    if [[ -s "$dir/address" ]]; then break; fi
    kill -0 "$relay"
    sleep .1
done
address=$(cat "$dir/address")
curl -fsS "$address/health"
export TEST_RUNNER_AISTATE_UI_RELAY="$address" TEST_RUNNER_AISTATE_TEST_FEEDBACK=1
export TEST_RUNNER_AISTATE_WC_ONLY=1 TEST_RUNNER_AISTATE_DAILY=1
export TEST_RUNNER_AISTATE_TEST_LANGUAGE="${AISTATE_TEST_LANGUAGE:-zh}"
watchLocale=(-AppleLanguages '(zh-Hans)' -AppleLocale zh_CN)
if [[ "$TEST_RUNNER_AISTATE_TEST_LANGUAGE" == en ]]; then
    watchLocale=(-AppleLanguages '(en)' -AppleLocale en_US)
fi
unset SIMCTL_CHILD_AISTATE_SIM_WATCH
start=$(date '+%Y-%m-%d %H:%M:%S')
xcodebuild "${args[@]}" -resultBundlePath "$dir/Results.xcresult" test-without-building >"$dir/ui.log" 2>&1 &
runner=$!
trap 'kill "$relay" "$runner" 2>/dev/null || true' EXIT
while kill -0 "$runner" 2>/dev/null; do
    # XCTest reinstalls the phone app between cases, removing its Watch companion.
    # Install only after the paired case has launched the phone app.
    if awk -v launch="Launch $bundle" '
        /testPairedSessionOpensAndClearsApproval.*started/ { paired=1 }
        paired && index($0, launch) { found=1 }
        END { exit !found }
    ' "$dir/ui.log"; then
        xcrun simctl install "$watch" "$data/Build/Products/Debug-watchsimulator/AIStateWatch.app"
        SIMCTL_CHILD_AISTATE_WC_ONLY=1 xcrun simctl launch --terminate-running-process "$watch" "$bundle.watchkitapp" "${watchLocale[@]}"
        break
    fi
    sleep .5
done
count=0
states=(unused "running count=2" "awaiting_approval count=1" "waiting_reply count=1" "running count=1" "completed count=1" "running count=2" "interrupted count=1")
while kill -0 "$runner" 2>/dev/null; do
    n=$(grep -c '"event":"snapshot.accepted"' "$dir/relay.log" || true)
    if (( n > count && n <= 7 )); then
        count=$n
        # On a cold boot, native WatchConnectivity can trail the phone by several seconds.
        # Check state and count so the first running snapshot cannot satisfy the second.
        if (( count == 7 )); then sleep 6; elif (( count == 4 )); then sleep 3.4; else sleep 2; fi
        xcrun simctl io "$phone" screenshot "$dir/$count-phone.png"
        for _ in {1..8}; do
            if xcrun simctl spawn "$watch" log show --start "$start" --predicate \
                'subsystem == "com.aistate.sync" AND eventMessage BEGINSWITH "WC test applied"' \
                | grep -F " ${states[$count]}" >/dev/null; then
                sleep .35
                if [[ $(grep -c '"event":"snapshot.accepted"' "$dir/relay.log") == "$count" ]]; then
                    xcrun simctl io "$watch" screenshot "$dir/$count-watch.png"
                fi
                break
            fi
            if [[ $(grep -c '"event":"snapshot.accepted"' "$dir/relay.log") != "$count" ]]; then break; fi
            sleep .25
        done
    fi
    sleep .2
done
status=0
wait "$runner" || status=$?
trap 'kill "$relay" 2>/dev/null || true' EXIT
for id in "$watch" "$phone"; do
    xcrun simctl spawn "$id" log show --info --start "$start" --predicate 'subsystem == "com.aistate.sync"' >"$dir/$id.log"
done
grep -E 'TEST (SUCCEEDED|FAILED)|Executed .* tests|error:' "$dir/ui.log" |tail -8 || true
exit "$status"
