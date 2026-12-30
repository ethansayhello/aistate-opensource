#!/bin/bash
# Pair the local development Mac with a fresh, isolated simulator install.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
phone=${1:?phone simulator UDID} watch=${2:?watch simulator UDID}
root="$PWD/target/test-env"
mkdir -p "$root"
export AISTATE_ENV=test AISTATE_BUNDLE_PREFIX=com.aistate.staging
bundle="$AISTATE_BUNDLE_PREFIX.phone"
project=$(python3 scripts/generate-apple-project.py)
data="$root/BuildData"
xcodebuild -project "$project" -scheme AIStatePhone -configuration Debug -destination "platform=iOS Simulator,id=$phone" \
    -derivedDataPath "$data" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- build >"$root/build.log" 2>&1
xcrun simctl install "$phone" "$data/Build/Products/Debug-iphonesimulator/AIStatePhone.app"
xcrun simctl install "$watch" "$data/Build/Products/Debug-watchsimulator/AIStateWatch.app"
docs="$(xcrun simctl get_app_container "$phone" "$bundle" data)/Documents"
mkdir -p "$docs"
if [[ "${PAIR_SIMULATOR:-0}" == 1 ]]; then
    dir=$(mktemp -d "$root/pair.XXXXXXXX")
    trap 'rm -f "$dir/invite" "$dir/answer" "$docs/sim-invite" "$docs/sim-answer"; rmdir "$dir"' EXIT
    rm -f "$docs/sim-answer"
    export AISTATE_SIM_PAIR_DIR="$dir"
    bash scripts/build-macos.sh
    for _ in {1..40}; do [[ -s $dir/invite ]] && break; sleep 1; done
    mv "$dir/invite" "$docs/sim-invite"
fi
xcrun simctl launch --terminate-running-process "$watch" "$bundle.watchkitapp"
SIMCTL_CHILD_AISTATE_SIM_PAIR=${PAIR_SIMULATOR:-0} xcrun simctl launch --terminate-running-process "$phone" "$bundle"
if [[ "${PAIR_SIMULATOR:-0}" == 1 ]]; then
    for _ in {1..40}; do [[ -s $docs/sim-answer ]] && break; sleep 1; done
    mv "$docs/sim-answer" "$dir/answer"
fi
sleep 12
xcrun simctl io "$phone" screenshot "$root/phone.png"
xcrun simctl io "$watch" screenshot "$root/watch.png"
