<p align="center">
  <img src="assets/branding/aistate-logo-robot.png" width="112" alt="AIState terminal robot">
</p>

<h1 align="center">AIState</h1>

<p align="center">Track AI coding tasks on your Mac, iPhone Lock Screen and Apple Watch.</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT License"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-333333" alt="macOS 13+">
  <img src="https://img.shields.io/badge/iOS-18%2B-3264CE" alt="iOS 18+">
  <img src="https://img.shields.io/badge/watchOS-11%2B-17775B" alt="watchOS 11+">
</p>

<p align="center">
  <a href="https://github.com/ethansayhello/aistate-opensource/releases/latest/download/AIState-arm64.dmg"><strong>↓ Download for Mac</strong></a> ·
  <a href="https://github.com/ethansayhello/aistate-opensource/releases/latest/download/AIState-arm64.dmg.sha256">Verify SHA-256</a> ·
  <a href="https://github.com/ethansayhello/aistate-opensource/releases">All releases</a>
  <br>
  <sub>Apple silicon · macOS 13+ · Signed and notarized</sub>
</p>

The official download connects to the AIState hosted service. To use your own relay, build from source.

[简体中文](README.md) · **English** · [File guide](docs/files.en.md) · [Configuration](docs/configuration.en.md) · [Contributing](CONTRIBUTING.en.md) · [Security](SECURITY.en.md)

**AIState** listens to local hooks from Codex, WorkBuddy and CodeBuddy. See which sessions are running, waiting for input or finished. Preview the latest request and final response. Return to the original tool to answer questions or approve operations. AIState has read-only access to task progress.

## Across your devices

![Mac menu bar, iPhone Lock Screen Live Activity and Apple Watch completion alert](docs/screenshots/continuity-en.jpg)

## Choose a setup

| Goal | What you need | First step |
| --- | --- | --- |
| Check progress, elapsed time and tool calls locally | macOS 13+ and a supported tool | [Build the menu bar app](#quick-start) |
| Explore the phone UI without pairing | iOS 18+ or a simulator | [Build the phone app](#apple-clients) and try demo mode |
| Receive updates away from your desk | Mac, iPhone and a reachable HTTPS relay | [Self-host the relay](#self-hosting) and [pair devices](#pairing) |
| See alerts, complications and Smart Stack updates | Optional paired Apple Watch running watchOS 11+ | [Install the watch app](#apple-clients) |
| Inspect service health, devices, task events and push receipts | Optional Chinese-language admin console | [Initialize an account](#administration) |

The repository includes the clients, collection tools, relay, push gateway and console. Supply your own infrastructure, signing identities and push credentials.

## Quick start

See the [first-run guide](docs/quick-start.en.md) for prerequisites and simulator tests. For Mac only, install Git, Python 3.9+, stable Rust 1.85+ with Cargo and Xcode. Skip the first two commands if you already have the source. For relay and simulator development, install Node.js 20+ and npm, then omit `--mac-only`.

```bash
git clone https://github.com/ethansayhello/aistate-opensource.git
cd aistate-opensource
bash scripts/setup.sh --mac-only
bash scripts/doctor.sh --mac-only
bash scripts/build-macos.sh
```

The script asks running AIState clients to quit across installation paths, including Applications, and launches `target/macos/AIState.app`. Pass `--build-only` for a headless build. Local monitoring works without a relay, phone or APNs.

1. Click the robot in the menu bar, open connections and settings, then add an AI tool.
2. Choose a tool and verify its configuration directory. AIState backs up the configuration before adding hooks.
3. Follow the tool's trust prompts. For example, review Codex hooks with `/hooks`.
4. Run a simple task. Check that the menu bar shows running, then completed. A verified connection means AIState received an actual work event.

### Command line

The CLI and menu bar share configuration. Skip `add` if you already connected the tool. To build only the Rust workspace, run `cargo build --workspace --release --locked`.

```bash
export PATH="$PWD/target/release:$PATH"
aistate tools
aistate add codex
aistate show codex
aistate watch
```

Press Ctrl+C to stop watching. Select an instance by display name, ID or unique ID prefix.

| Command | Purpose |
| --- | --- |
| `aistate list` / `aistate status` | List integrations or sessions |
| `aistate add workbuddy --dir ~/.workbuddy-ai --name "WorkBuddy Office"` | Register a named configuration |
| `aistate off codex` / `aistate on codex` | Pause or resume collection while keeping hooks |
| `aistate check` / `aistate reinstall codex` | Diagnose or repair hooks |
| `aistate move codex --dir <directory>` | Change the configuration path |
| `aistate summary off` | Disable approval summaries |
| `aistate remove codex` | Remove only entries added by AIState |
| `aistate paths` / `aistate --help` | Inspect storage paths or command help |

**Use ordinary removal by default.** The `--restore-backup` option overwrites the entire file and can discard later edits.

### Mac distribution

Set `AISTATE_APPLE_TEAM` and `AISTATE_RELAY_HOST`. On Apple silicon, run `bash scripts/release-macos.sh --check` to check packaging, mounting and signature structure. Keep `LOCAL-ONLY-` files private.

For distribution, install a Developer ID Application identity with its private key and set `AISTATE_NOTARY_PROFILE` to a local notarytool Keychain profile. Run `bash scripts/release-macos.sh` to sign the app and both helpers with the hardened runtime, notarize the DMG and staple its ticket. Distribute the verified DMG and matching `.sha256` from `target/distribution/`.

## Apple clients

Use Xcode with iOS 18 and watchOS 11 SDKs or later. For hardware builds, register the devices, set your Apple team in [local configuration](docs/configuration.en.md), and replace the sample bundle prefix.

```bash
export AISTATE_BUNDLE_PREFIX="com.example.aistate"
python3 scripts/generate-apple-project.py
open target/apple/AIState.xcodeproj
```

Review signing, App Groups, Keychain sharing and push capabilities for each target. Run `AIStatePhone` on iPhone and optionally `AIStateWatch` on its paired watch. The example phone bundle ID is `com.example.aistate.phone`. Regenerate after changing the team or prefix. Generation overwrites manual project edits.

**Demo mode** on the unpaired phone lets you filter sample tasks, read final responses and inspect pending operations. It creates no pairing, watch sync or notifications. Exit the demo to return to pairing.

## Pairing

Configure the [relay](#self-hosting) and rebuild all clients for the same environment first.

```mermaid
flowchart LR
    Tools["Codex / WorkBuddy / CodeBuddy"] -->|Hooks| Mac
    Mac -->|HTTPS / WSS| Relay
    Relay -->|HTTPS / WSS| iPhone
    Relay -->|APNs| iPhone
    iPhone -->|WatchConnectivity| Watch["Apple Watch"]
    Relay -->|Read-only HTTPS| Watch
```

1. In Mac settings, open device management and add a device.
2. On iPhone, choose to pair a computer and scan the QR code. Confirm on the Mac only if the six digits match.
3. Open AIState on the paired watch if you use one. The phone grants read access without a second scan.
4. Run a task. Check foreground lists before testing Lock Screen Live Activities and notifications. Configure events and quiet hours on iPhone.

After a disconnect the Mac reconnects, sends the latest snapshot and retries relevant alerts. Removing the last paired device stops cross-device sync.

### On your iPhone

Check progress across tools, review an operation that needs approval and read the final reply. Approve operations in the original tool on your Mac.

| Task overview | Approval request | Final reply |
| :---: | :---: | :---: |
| ![Task overview](docs/screenshots/iphone-home-en.jpg) | ![Approval request](docs/screenshots/iphone-approve-en.jpg) | ![Final reply](docs/screenshots/iphone-done-en.jpg) |

### Display preferences

- **Temporary Codex sessions.** Background tasks are hidden by default across devices. The Mac observes an immediate first request without a title, session file or execution evidence for up to 16 seconds. Normal activity, tool calls, approvals, questions or completion release the hold. Interrupted temporary sessions generate no alerts during that window. Enable background tasks under task status in Mac settings to bypass this heuristic.
- **Language.** Each client defaults to its system language, using English outside Chinese locales. Choose Simplified Chinese or English in Mac or phone settings, or below the watch list. Original task content stays unchanged. Notifications use the phone's reported language, falling back to Chinese for older clients. Mirrored activities follow the phone.
- **Completed tasks.** In the phone's task list settings, choose 5 or 30 minutes, 1, 6, 12 or 24 hours (default), or 3 or 7 days. All and Completed sort finished tasks by completion time, newest first across tools and computers. A shorter window only hides entries. Expanding it restores available records. The Mac prioritizes recent sessions from the last seven days within snapshot capacity, keeping the latest state per session. This preference leaves other devices, notifications and Live Activities unchanged.

## Privacy and security

Review the relay address and preview settings before pairing. Previews default to on. Redaction can miss sensitive text.

| Control | Effect |
| --- | --- |
| Disable encrypted request and reply sync on Mac | Stop sharing message bodies |
| Disable request and final reply display on iPhone | Hide previews on phone and watch while allowing Mac collection |
| Hide requests and task names on the Lock Screen | Keep in-app previews private on the Lock Screen |
| Disable an individual tool on Mac | Pause its collection |

The Mac encrypts the current request and final reply with pairing keys, limiting previews to 480 and 1,800 UTF-8 bytes respectively. Only the request appears on the Lock Screen. Read the final reply in task details.

The relay sees session titles (up to 96 characters), tool type, phase, running count and call count. Administrators can read titles. Keep sensitive information out of them. The latest encrypted snapshot expires after 24 hours.

Pairing uses a one-time secret and P-256 key agreement. Credentials live in Keychain. The watch has separate read-only key material and a revocable token. The Lock Screen extension reads derived keys via an App Group. Hiding content or unpairing removes the corresponding keys.

Local state lives under `~/.aistate/` or `AISTATE_HOME`. See `config/instances.json`, `spool/` and `run/` for instances, queued events and runtime markers. Debug capture with `aistate capture codex on` writes raw prompts and commands to `capture/`. Run `aistate capture codex off` immediately afterwards and secure or delete the samples.

## Self-hosting

From the project root, use Node.js 20+ and npm.

```bash
npm ci --prefix server --ignore-scripts
node server/relay.mjs
```

In another terminal run `curl -fsS http://127.0.0.1:8787/health`. Without APNs, expect `{"ok":true,"apns":false}`. Foreground sync and reconnect tests can run without push. The root returns 404. Device, pairing, sync, feedback and usage APIs live under `/v1/`.

### Public deployment

Run a single process with durable storage outside the build tree. Expose only a trusted HTTPS reverse proxy. Preserve paths and support long-lived WebSocket upgrades at `/v1/ws` and `/v1/desktop/ws`. Clients permit HTTP only on loopback. A phone's loopback points to itself.

Set `AISTATE_RELAY_HOST` before building. For a root-only deployment set `AISTATE_ENV=production`. Rebuild and pair again. See [configuration and migration](docs/configuration.en.md).

| Server environment | Meaning |
| --- | --- |
| `HOST` / `PORT` | Defaults to `127.0.0.1` / `8787` |
| `AISTATE_RELAY_DATA` | Defaults to `target/relay/data.json` relative to the working directory |
| `TRUST_PROXY` | Set to `1` only when a trusted proxy replaces incoming client address headers |
| `AISTATE_LOG_SNAPSHOTS` | Set to `1` to log sequence, phase and running count |
| `APNS_TEAM_ID` / `APNS_KEY_ID` | Apple team and push key identifiers |
| `APNS_KEY_FILE` | Path to the private key readable by the service account. Never commit the key |
| `APNS_TOPIC` | Main phone bundle ID including `.phone` |
| `APNS_ENV` | Sandbox fallback for legacy clients. Modern clients route by token environment, with sandbox for Debug and production for App Store builds |

### Administration

The relay reads the adjacent `.admin` account file at startup. Without it the console is disabled. For an existing account, follow [migration](docs/configuration.en.md#account-migration). For a fresh install, stop the relay and run as the service account.

```bash
umask 077
export AISTATE_RELAY_DATA="${AISTATE_RELAY_DATA:-$PWD/target/relay/data.json}"
private_dir="${AISTATE_LOCAL_DIR:-$PWD/../aistate-local}/development"
mkdir -p "$(dirname "$AISTATE_RELAY_DATA")" "$private_dir"
(set -C; node server/admin.mjs init "${AISTATE_RELAY_DATA}.admin" > "$private_dir/admin-activation.txt") &&
  node server/relay.mjs
```

There are no shared default credentials. Open the [local console](http://127.0.0.1:8787/admin/). Read the generated `username`, temporary `password` and activation `code` from the private file. Save the username in a password manager, choose a new password of at least 12 characters and delete the activation file. Sessions last up to eight hours or 30 days with remembered login. Changing the password revokes old sessions.

Use HTTPS, restrict allowed hosts and overwrite `X-Real-IP` at the proxy. The console retains the last 500 events in memory until restart. Connect and disconnect events update online status only. A watch grant indicates permission to read.

### Usage statistics

The console shows platform usage, trends and 30 days of daily figures in Beijing time, starting when collection begins.

- Mac and iPhone create random per-service installation UUIDs in Keychain. The relay authenticates reports and hashes identifiers. Confirming a pairing merges identities across retained history. The optional watch uses the phone identity. Unpairing stops paired time without splitting historical identities. Shared devices, replacement and Keychain resets affect estimates.
- The funnel starts with distinct Mac launches by user over 30 calendar days, then paired users and those active today in that cohort. Daily rows also include standalone foreground users. DAU counts all users active on any client during a valid Mac–iPhone pairing. MAU counts distinct users this calendar month to date.
- Active time includes foreground phone and watch use and active Mac panels or settings. Clients attempt reports every 30 seconds and on leaving the foreground. Overlapping intervals count once per device and add across devices. Suspension, offline use and older clients can undercount.
- A pushed task counts once per turn across retries, state changes and phones. Visible notifications accepted by Apple and failed attempts are separate metrics. Acceptance does not prove delivery. Silent refreshes and Live Activities are excluded.
- The adjacent `.usage` file stores hashes, timing boundaries and aggregates for up to 60 calendar days, without task bodies. Access requires admin sign-in.

### Feedback

Submit a message and optional contact details from Mac connections and settings or iPhone settings. Choose the destination if multiple services are paired. The phone prefers its paired service and otherwise uses the build-time host.

The console lists submissions newest first. HTTPS protects transport. The server stores readable submissions separately in `<data-file>.admin.feedback` without task content or logs. Restrict access to files and backups. Archive entries at the 5,000-record limit to resume submissions. Feedback requires an enabled console.

## Development and testing

Start with [contributor checks](CONTRIBUTING.en.md). For the daily suite install Xcode, iOS and watchOS runtimes, Rust, Python, Node.js 20+, npm and ripgrep. Create a compatible simulator pair in Xcode named `AIState QA iPhone` and `AIState QA Watch`. The suite prefers `AIState WC 26 Phone` and `AIState WC 26 Watch` if present. iOS 26.2 and watchOS 26.2 have been tested.

```bash
xcrun simctl list pairs
npm ci --prefix server --ignore-scripts
python3 scripts/test-daily.py
AISTATE_TEST_LANGUAGE=en python3 scripts/test-daily.py
cat "target/daily/$(cat target/daily/latest.txt)/report.md"
```

Each run uses a temporary local relay, isolated app identifiers and fresh Keychain groups. It checks hooks, sanitized replay, encrypted sync, pairing, task history, feedback, native WatchConnectivity receipts, ActivityKit reuse and notification cleanup. It injects notifications with `simctl push` without calling a model. It uninstalls test apps and shuts down simulators it started. Inspect the report, results JSON, screenshots, XCTest results and logs. Failures return nonzero. Keep logs and containers private.

### Focused checks

See [CI](.github/workflows/test.yml) and the [file guide](docs/files.en.md). If using the local Rust toolchain, source `. scripts/dev-env.sh` first.

```bash
cargo test --locked --workspace
bash scripts/build-macos.sh --build-only
bash scripts/e2e.sh
python3 scripts/test-desktop.py
npm ci --prefix server --ignore-scripts
npm test --prefix server
bash scripts/test-sync.sh
bash scripts/build-apple.sh
```

- `bash scripts/test-apple-ui.sh <phone-UUID>` installs or restarts the test app and writes `target/apple/ui-test.*/Results.xcresult`.
- `bash scripts/test-watch-native.sh <phone-UUID> <watch-UUID>` checks running, approval and completion states and receipts on a booted pair.
- `bash scripts/test-watch-link.sh <phone-UUID> <watch-UUID>` checks encrypted simulator rendering with paired Debug apps. Append `--native` to restore native transport. This test cannot establish WatchConnectivity activation.
- For staging, see [configuration](docs/configuration.en.md#staging). For signed builds use `AISTATE_APPLE_DEVICE=1 bash scripts/build-apple.sh` after configuring signing.

Before release, check real tasks on physical devices. Verify foreground lists, then background both apps, lock the phone and wear the unlocked watch. Check Live Activities, Smart Stack, alerts and lists after reopening. Time two short tasks to verify card reuse. APNs HTTP 200 confirms acceptance only.

### Troubleshooting

**Why is a finished card still visible?** One Live Activity per Mac can remain for five minutes for reuse. It shows up to two tasks plus an overflow count. Finished tasks should stop showing as running. Compare the Mac panel with the foreground phone list. The phone refreshes snapshots, removes duplicates and ignores older states. A remote start shows a refresh warning after 60 seconds without updates. The relay retries once after 90 seconds without an update token if work continues.

**Why did only my phone alert?** Check notification permissions, Focus, wrist placement and lock state. Inspect Smart Stack and the app independently. When reachable, the phone sends the latest watch snapshot and checks receipts. It retries on reconnection.

**Reply or approval?** A reply answers a question. Approval authorizes an operation. Codex questions expire when the turn ends. Automatic reviews preserve task state and the original tool's permission policy.

**Repeated Keychain prompts?** Default local builds use ad hoc signing. Set `AISTATE_SIGN_IDENTITY` or put one certificate fingerprint from `security find-identity -v -p codesigning` in the local `.env.macos-signing` file. Distribution and notarization require separate setup.

## Project documents

Read the historical [requirements](docs/requirements.en.md), [technical design](docs/design.en.md) and [acceptance results](docs/acceptance.en.md) for context. For current operations follow this guide and the [configuration guide](docs/configuration.en.md).

Report bugs with versions, reproduction steps, expected and observed behavior. Include device state and timestamps for sync issues. Redact credentials, QR codes, identifiers and task text. See [contributing](CONTRIBUTING.en.md) and report vulnerabilities [privately](SECURITY.en.md).

## License

The [MIT license](LICENSE) permits commercial use, modification and redistribution. Retain copyright and permission notices with copies or substantial portions. See [third-party notices](THIRD_PARTY.en.md) for dependencies, icons and trademarks.
