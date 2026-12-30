#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
project="$(python3 scripts/generate-apple-project.py)"
if [ "${AISTATE_APPLE_DEVICE:-0}" = 1 ]; then
  xcodebuild -project "$project" -scheme AIStatePhone -destination 'generic/platform=iOS' \
    -derivedDataPath "$PWD/target/apple/Device" "$@" build
else
  xcodebuild -project "$project" -scheme AIStatePhone -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$PWD/target/apple/Simulator" CODE_SIGNING_ALLOWED=NO "$@" build
fi
