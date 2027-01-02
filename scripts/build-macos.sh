#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ $# -gt 1 || ( $# -eq 1 && "${1:-}" != "--build-only" ) ]]; then
  echo "Usage: bash scripts/build-macos.sh [--build-only]" >&2
  exit 2
fi

if [ -d .toolchain ] && ! command -v cargo >/dev/null; then
  . scripts/dev-env.sh
fi

# Keep the same designated requirement across local rebuilds. Never source this file.
identity=-
host=""
if [[ "${AISTATE_DAILY:-}" != 1 || "${AISTATE_DISTRIBUTION:-}" == 1 ]]; then
  host=$(python3 scripts/project_config.py)
fi
if [[ "${1:-}" != "--build-only" || "${AISTATE_DAILY:-}" != 1 ]]; then
  identity=$(python3 scripts/project_config.py AISTATE_SIGN_IDENTITY)
  if [[ -n "$identity" && -z "${AISTATE_SIGN_IDENTITY:-}" ]] && ! security find-identity -v -p codesigning | grep -F " $identity " >/dev/null; then
    echo "Check signing/.env.macos-signing or set AISTATE_SIGN_IDENTITY." >&2
    exit 1
  fi
  identity="${identity:--}"
fi

# A normal rebuild must keep the locally selected pairing namespace.
relay_env="${AISTATE_ENV:-}"
if [[ "${AISTATE_DAILY:-}" == 1 ]]; then
  relay_env=production # Daily uses the isolated loopback host. Distribution uses the root URL.
elif [[ -z "$relay_env" ]]; then
  relay_env=$(python3 scripts/project_config.py AISTATE_MAC_ENV)
fi
case "${relay_env:-test}" in
  test) environment=AISTATE_STAGING ;;
  production) environment=PRODUCTION ;;
  *) echo 'AISTATE_ENV must be test or production' >&2; exit 2 ;;
esac
if [[ -z "$host" ]]; then echo "Mac sync: local"; else echo "Mac sync: ${relay_env:-test}"; fi

cargo build --workspace --release --locked
app="$PWD/target/macos/AIState.app"
if [[ "${1:-}" == "--build-only" && "${AISTATE_DAILY:-}" == "1" ]]; then
  app="$PWD/target/macos/daily/AIState.app"
fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp apps/macos/Info.plist "$app/Contents/Info.plist"
plutil -insert AIStateRelayHost -string "$host" "$app/Contents/Info.plist"
cp target/release/aistate target/release/aistate-hook "$app/Contents/MacOS/"

logo="$PWD/assets/branding/aistate-logo-robot.png"
sips -z 512 512 "$logo" --out "$app/Contents/Resources/AIStateLogo.png" >/dev/null
icon_work="$(mktemp -d "$PWD/target/macos/icon.XXXXXX")"
trap 'rm -rf "$icon_work"' EXIT
iconset="$icon_work/AIState.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$logo" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  pixels=$((size * 2))
  sips -z "$pixels" "$pixels" "$logo" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AIState.icns"

sdk="$(xcrun --sdk macosx --show-sdk-path)"
arch="$(uname -m)"
xcrun --sdk macosx swiftc -D "$environment" -O -parse-as-library -target "$arch-apple-macosx13.0" \
  -sdk "$sdk" -module-cache-path "$PWD/target/macos/module-cache" \
  apps/shared/Language.swift apps/shared/LanguagePicker.swift apps/shared/SyncProtocol.swift apps/shared/FeedbackView.swift apps/macos/*.swift -o "$app/Contents/MacOS/AIStateDesktop"

codesign --force --sign "$identity" "$app/Contents/MacOS/aistate-hook"
codesign --force --sign "$identity" "$app/Contents/MacOS/aistate"
codesign --force --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
if [[ "${1:-}" != "--build-only" ]]; then
  # Stop matching clients across installs only after the new bundle passes verification.
  xcrun swift -module-cache-path "$PWD/target/macos/module-cache" scripts/restart-macos.swift "$app"
fi
printf '%s\n' "$app"
