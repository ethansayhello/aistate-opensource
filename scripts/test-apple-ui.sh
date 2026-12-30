#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [ "$#" -ne 1 ]; then
  echo "Usage: bash scripts/test-apple-ui.sh <dedicated iPhone simulator UUID>" >&2
  exit 2
fi
project="$(python3 scripts/generate-apple-project.py)"
mkdir -p target/apple
work="$(mktemp -d "$PWD/target/apple/ui-test.XXXXXX")"
port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
export TEST_RUNNER_AISTATE_UI_RELAY="http://127.0.0.1:$port"
export TEST_RUNNER_AISTATE_TEST_FEEDBACK=1
node server/admin.mjs init "$work/relay.json.admin" >/dev/null
PORT="$port" AISTATE_RELAY_DATA="$work/relay.json" node server/relay.mjs > "$work/relay.log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true' EXIT
for i in {1..20}; do
  if curl -fsS "$TEST_RUNNER_AISTATE_UI_RELAY/health" >/dev/null 2>&1; then
    kill -0 "$pid"
    break
  fi
  sleep 0.2
done
curl -fsS "$TEST_RUNNER_AISTATE_UI_RELAY/health" >/dev/null
echo "Test results: $work/Results.xcresult"
xcodebuild -project "$project" -scheme AIStatePhone -destination "platform=iOS Simulator,id=$1" \
  -derivedDataPath "$PWD/target/apple/PhoneUITest" -resultBundlePath "$work/Results.xcresult" \
  -parallel-testing-enabled NO CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- test
