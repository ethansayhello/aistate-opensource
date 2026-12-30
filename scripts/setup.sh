#!/bin/bash
# Prepare dependencies without modifying system tools, hooks or existing settings.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
init=--init
mode=--prerequisites
for arg in "$@"; do
  case "$arg" in
    --mac-only) mode=--mac-only ;;
    --external) init=--init-external ;;
    *) echo "Usage: bash scripts/setup.sh [--mac-only] [--external]" >&2; exit 2 ;;
  esac
done
bash scripts/doctor.sh "$mode"
if [[ -x .toolchain/cargo/bin/cargo ]] && ! command -v cargo >/dev/null; then
  . scripts/dev-env.sh
fi
python3 -B scripts/project_config.py "$init"
cargo fetch --locked --target "$(rustc -vV | awk '/^host:/ {print $2}')"
if [[ "$mode" != --mac-only ]]; then
  npm ci --prefix server --ignore-scripts --no-audit --no-fund
fi
echo "Ready. Run: bash scripts/build-macos.sh"
