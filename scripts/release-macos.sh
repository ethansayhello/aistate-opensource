#!/bin/bash
# Build an isolated arm64 distribution. Never replace the user's running app or signing preference.
set -euo pipefail
cd "$(dirname "$0")/.."
host=$(python3 scripts/project_config.py)
: "${host:?Set AISTATE_RELAY_HOST to the relay hostname or IPv4 address}"
team=$(python3 scripts/project_config.py AISTATE_APPLE_TEAM)
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || { echo "Set AISTATE_APPLE_TEAM" >&2; exit 2; }
profile=$(python3 scripts/project_config.py AISTATE_NOTARY_PROFILE)
mode="${1:---release}"
if [[ "$mode" == --release ]]; then
    : "${profile:?Set AISTATE_NOTARY_PROFILE}"
fi
case "$mode" in --release|--check|--sign-only) ;; *) exit 2 ;; esac
[[ $(uname -m) == arm64 ]] || { echo "This release targets Apple silicon." >&2; exit 1; }
identity="$(security find-identity -p codesigning -v | awk -v team="($team)" '/"Developer ID Application:/ && index($0,team) {print $2;exit}')"
if [[ "$mode" != --check && -z "$identity" ]]; then
    echo "Missing Developer ID Application for $team" >&2
    exit 1
fi
out="$PWD/target/distribution"
mkdir -p "$out"
work=$(mktemp -d "$out/stage.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
AISTATE_DISTRIBUTION=1 AISTATE_DAILY=1 bash scripts/build-macos.sh --build-only
mkdir "$work/image"
app="$work/image/AIState.app"
ditto --norsrc --noextattr target/macos/daily/AIState.app "$app"
chmod -R a+rX "$app"
chmod 755 "$app/Contents/MacOS/"{AIStateDesktop,aistate,aistate-hook}
ln -s /Applications "$work/image/Applications"
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")
name="AIState-$version-arm64.dmg"
if [[ "$mode" == --check ]]; then
    identity=-
    name="LOCAL-ONLY-$name"
    stamp=--timestamp=none
else
    stamp=--timestamp
fi
for part in "$app/Contents/MacOS/aistate-hook" "$app/Contents/MacOS/aistate" "$app"; do
    codesign --force --options runtime "$stamp" --sign "$identity" "$part"
done
codesign --verify --deep --strict "$app"
dmg="$work/$name"
hdiutil create -volname AIState -srcfolder "$work/image" -format UDZO -fs HFS+ "$dmg"
if [[ "$mode" != --check ]]; then
    codesign --force --timestamp --sign "$identity" "$dmg"
    codesign --verify --strict "$dmg"
    cp "$dmg" "$out/pending-$name"
fi
if [[ "$mode" == --sign-only ]]; then echo "$out/pending-$name"; exit 0; fi
if [[ "$mode" == --release ]]; then
    xcrun notarytool submit "$out/pending-$name" --keychain-profile "$profile" --wait --output-format json >"$out/notary.json"
    [[ $(plutil -extract status raw "$out/notary.json") == Accepted ]] || { cat "$out/notary.json"; exit 1; }
    xcrun stapler staple "$dmg"
    xcrun stapler validate "$dmg"
    spctl -a -t open --context context:primary-signature -vv "$dmg"
fi
hdiutil verify "$dmg"
mkdir "$work/mount"
hdiutil attach -readonly -nobrowse -mountpoint "$work/mount" "$dmg"
trap 'hdiutil detach "$work/mount" && rm -rf "$work"' EXIT
test "$(readlink "$work/mount/Applications")" = /Applications
codesign --verify --deep --strict "$work/mount/AIState.app"
if [[ "$mode" == --release ]]; then
    spctl -a -t execute -vv "$work/mount/AIState.app"
fi
mv "$dmg" "$out/$name"
(cd "$out" && shasum -a 256 "$name" | tee "$name.sha256")

# Keep versioned archives, and offer fixed names for GitHub's latest/download links.
if [[ "$mode" == --release ]]; then
    (
        cd "$out"
        cp "$name" AIState-arm64.dmg
        shasum -a 256 AIState-arm64.dmg > AIState-arm64.dmg.sha256
        shasum -a 256 -c AIState-arm64.dmg.sha256
    )
fi
