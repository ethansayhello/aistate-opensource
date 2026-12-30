#!/bin/bash
# Read-only checks. Never echo the contents of local settings.
set -eu
cd "$(dirname "$0")/.."
mode=${1:-}
case "$mode" in
  ""|--mac-only|--simulators|--prerequisites) ;;
  *) echo "Usage: bash scripts/doctor.sh [--mac-only|--simulators]" >&2; exit 2 ;;
esac
if [[ -x .toolchain/cargo/bin/cargo ]] && ! command -v cargo >/dev/null; then
  . scripts/dev-env.sh
fi
errors=0
check() {
  local hint=$1
  shift
  if "$@" >/dev/null 2>&1; then
    echo "OK  $hint"
  else
    echo "FAIL  $hint" >&2
    errors=1
  fi
}
check "Git" git --version
check "Python 3.9+" python3 -c 'import sys; sys.exit(sys.version_info < (3,9))'
check "Rust 1.85+ (install stable Rust)" python3 -c 'import subprocess,sys; sys.exit(tuple(map(int,subprocess.check_output(["rustc","--version"],text=True).split()[1].split(".")[:2])) < (1,85))'
check "Cargo" cargo --version
check "Xcode (select Xcode in Settings > Locations)" xcodebuild -version
check "macOS SDK" xcrun --sdk macosx --show-sdk-path
check "Swift" xcrun swiftc --version
if [[ "$mode" != --mac-only ]]; then
  check "Node.js 20+ (or use --mac-only)" node -e 'process.exit(Number(process.versions.node.split(".")[0]) < 20 ? 1 : 0)'
  check "npm" npm --version
  if [[ "$mode" != --prerequisites ]]; then
    check "Relay dependencies (bash scripts/setup.sh)" node -e 'require("./server/node_modules/ws")'
  fi
fi
if [[ "$mode" == --simulators ]]; then
  check "ripgrep" rg --version
  check "iPhone simulator SDK" xcrun --sdk iphonesimulator --show-sdk-path
  check "Watch simulator SDK" xcrun --sdk watchsimulator --show-sdk-path
  check "Dedicated iPhone + Watch pair (see docs/quick-start.en.md)" python3 - <<'PY'
import json, subprocess, sys
def devices(kind):
    return json.loads(subprocess.check_output(["xcrun", "simctl", "list", kind, "-j"]))[kind]
available = {d["udid"] for group in devices("devices").values() for d in group if d["isAvailable"]}
names = {("AIState WC 26 Phone", "AIState WC 26 Watch"), ("AIState QA iPhone", "AIState QA Watch")}
sys.exit(not any((p["phone"]["name"], p["watch"]["name"]) in names and
                 {p["phone"]["udid"], p["watch"]["udid"]} <= available
                 for p in devices("pairs").values()))
PY
fi
python3 -B scripts/project_config.py --check || errors=1
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  check "Private files ignored by Git" git check-ignore -q .env.local.json
  check "Signing file ignored by Git" git check-ignore -q .env.macos-signing
fi
exit "$errors"
