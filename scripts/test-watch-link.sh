#!/bin/bash
# Run the encrypted simulator-only transport on an already paired QA phone.
set -euo pipefail
: "${1:?Supply the iPhone simulator UUID}" "${2:?Supply the Watch simulator UUID}"
phone=$1
watch=$2
bundle="${AISTATE_BUNDLE_PREFIX:-com.aistate}.phone"
if [[ "${3:-}" == "--native" ]]; then
    xcrun simctl launch --terminate-running-process "$watch" "$bundle.watchkitapp"
    xcrun simctl launch --terminate-running-process "$phone" "$bundle"
    exit
fi
umask 077
a="$(xcrun simctl get_app_container "$phone" "$bundle" data)/tmp/aistate-wc-test.key"
b="$(xcrun simctl get_app_container "$watch" "$bundle.watchkitapp" data)/tmp/aistate-wc-test.key"
trap 'for file in "$a" "$b"; do if [[ -f "$file" ]]; then unlink "$file"; fi; done' EXIT
openssl rand 32 >"$a"
install -m 600 "$a" "$b"
export SIMCTL_CHILD_AISTATE_SIM_WATCH=1
xcrun simctl launch --terminate-running-process "$watch" "$bundle.watchkitapp"
sleep 2
xcrun simctl launch --terminate-running-process "$phone" "$bundle"
for i in {1..20}; do
    if [[ ! -e "$a" && ! -e "$b" ]]; then break; fi
    sleep 0.5
done
[[ ! -e "$a" && ! -e "$b" ]] || { echo "Both apps require Debug simulator builds." >&2; exit 1; }
sleep 3
for id in "$watch" "$phone"; do
    xcrun simctl spawn "$id" log show --last 25s --predicate 'subsystem == "com.aistate.sync" AND category == "SimulatorWatchLink"' | tail -5
done
