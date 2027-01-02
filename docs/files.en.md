# AIState file guide

[English README](../README.en.md) · [简体中文](../README.md)

Use this index to find the code behind a feature, the tests that exercise it and the settings that affect it. Paths are relative to the repository root. Generated builds and private local settings are excluded.

## Repository and documentation

| File | Purpose |
| --- | --- |
| [`.env.local.example.json`](../.env.local.example.json) | Blank client settings for new checkouts |
| [`docs/quick-start.md`](quick-start.md) · [English](quick-start.en.md) | First build and simulator walkthrough |
| [`.editorconfig`](../.editorconfig) | Editor defaults for whitespace, encoding and line endings |
| [`.github/workflows/test.yml`](../.github/workflows/test.yml) | Continuous integration jobs and test commands |
| [`.gitignore`](../.gitignore) | Exclusions for build files, credentials, private state and local tools |
| [`AGENTS.md`](../AGENTS.md) · [English](../AGENTS.en.md) | Project instructions for coding assistants |
| [`AIState技术方案.md`](../AIState技术方案.md) · [English](../docs/design.en.md) | Historical architecture proposal and feasibility findings |
| [`AIState需求文档.md`](../AIState需求文档.md) · [English](../docs/requirements.en.md) | Product requirements, phase boundaries and acceptance criteria |
| [`CONTRIBUTING.md`](../CONTRIBUTING.md) · [English](../CONTRIBUTING.en.md) | Contribution workflow and coding conventions |
| [`Cargo.lock`](../Cargo.lock) | Exact Rust dependency versions and checksums |
| [`Cargo.toml`](../Cargo.toml) | Rust workspace members and shared package settings |
| [`LICENSE`](../LICENSE) | MIT terms for reuse and distribution |
| [`README.md`](../README.md) · [English](../README.en.md) | Installation, pairing, self-hosting and troubleshooting |
| [`SECURITY.md`](../SECURITY.md) · [English](../SECURITY.en.md) | Private vulnerability reporting and publication checks |
| [`THIRD_PARTY.md`](../THIRD_PARTY.md) · [English](../THIRD_PARTY.en.md) | Dependency licenses, artwork and trademark guidance |
| [`docs/configuration.md`](../docs/configuration.md) · [English](../docs/configuration.en.md) | Client settings, server upgrades, staging and certificate monitoring |
| [`一期验收记录.md`](../一期验收记录.md) · [English](../docs/acceptance.en.md) | Historical local checks and physical-device follow-up |
| [`docs/files.en.md`](files.en.md) | This source and documentation index |

## README screenshots

| File | Purpose |
| --- | --- |
| [`continuity.jpg`](screenshots/continuity.jpg) · [`continuity-en.jpg`](screenshots/continuity-en.jpg) | Mac menu bar, iPhone Live Activity and Apple Watch notification (Chinese and English) |
| [`iphone-home.jpg`](screenshots/iphone-home.jpg) · [`iphone-home-en.jpg`](screenshots/iphone-home-en.jpg) | Task overview across tools (Chinese and English) |
| [`iphone-approve.jpg`](screenshots/iphone-approve.jpg) · [`iphone-approve-en.jpg`](screenshots/iphone-approve-en.jpg) | Operation awaiting approval on the Mac (Chinese and English) |
| [`iphone-done.jpg`](screenshots/iphone-done.jpg) · [`iphone-done-en.jpg`](screenshots/iphone-done-en.jpg) | Completed task and final response (Chinese and English) |

## Apple clients and extensions

| File | Purpose |
| --- | --- |
| [`apps/ios-notifications/NotificationService.swift`](../apps/ios-notifications/NotificationService.swift) | Verify incoming notification content and update the shared phone inbox |
| [`apps/ios-tests/PhoneSmokeTests.swift`](../apps/ios-tests/PhoneSmokeTests.swift) | Exercise the phone UI and pairing flow |
| [`apps/ios-tests/SimulatorObserver.swift`](../apps/ios-tests/SimulatorObserver.swift) | Observe simulator state for automated assertions |
| [`apps/ios-widgets/PhoneWidgets.swift`](../apps/ios-widgets/PhoneWidgets.swift) | Render iPhone widgets and Live Activities |
| [`apps/ios/PhoneApp.swift`](../apps/ios/PhoneApp.swift) | Phone entry point, navigation and views |
| [`apps/ios/PhoneModel.swift`](../apps/ios/PhoneModel.swift) | Manage phone pairing, tasks, connectivity and activity updates |
| [`apps/ios/PushInbox.swift`](../apps/ios/PushInbox.swift) | Share pending push updates between the extension and app |
| [`apps/macos/App.swift`](../apps/macos/App.swift) | Start the menu bar app and manage windows |
| [`apps/macos/Bridge.swift`](../apps/macos/Bridge.swift) | Connect the native Mac UI to the desktop helper |
| [`apps/macos/Connections.swift`](../apps/macos/Connections.swift) | Manage connected tool instances |
| [`apps/macos/DesktopFeedbackForm.swift`](../apps/macos/DesktopFeedbackForm.swift) | Collect Mac feedback and optional contact details |
| [`apps/macos/DesktopInstance.swift`](../apps/macos/DesktopInstance.swift) | Enforce one desktop client per user across installations |
| [`apps/macos/DesktopStyle.swift`](../apps/macos/DesktopStyle.swift) | Shared styling for Mac windows and controls |
| [`apps/macos/Info.plist`](../apps/macos/Info.plist) | Mac bundle metadata and application settings |
| [`apps/macos/StatusPanel.swift`](../apps/macos/StatusPanel.swift) | Render menu bar task cards and collection status |
| [`apps/macos/SyncOutbox.swift`](../apps/macos/SyncOutbox.swift) | Persist outbound sync messages across disconnects |
| [`apps/macos/SyncSettings.swift`](../apps/macos/SyncSettings.swift) | Manage paired devices and sync preferences |
| [`apps/macos/TaskTitle.swift`](../apps/macos/TaskTitle.swift) | Resolve readable titles from tool session metadata |
| [`apps/macos/ToolSetup.swift`](../apps/macos/ToolSetup.swift) | Guide users through configuration and hook setup |
| [`apps/macos/TurnReader.swift`](../apps/macos/TurnReader.swift) | Read the current request and final response from local transcripts |
| [`apps/shared/ActivityCard.swift`](../apps/shared/ActivityCard.swift) | Render individual and concurrent tasks in Live Activities |
| [`apps/shared/CompanionState.swift`](../apps/shared/CompanionState.swift) | Share companion task state and presentation logic |
| [`apps/shared/CompanionStyle.swift`](../apps/shared/CompanionStyle.swift) | Common visual styles for phone and watch |
| [`apps/shared/DigestWidget.swift`](../apps/shared/DigestWidget.swift) | Shared task summary widget presentation |
| [`apps/shared/FeedbackView.swift`](../apps/shared/FeedbackView.swift) | Feedback form for companion clients |
| [`apps/shared/Language.swift`](../apps/shared/Language.swift) | Language selection and localized strings |
| [`apps/shared/LanguagePicker.swift`](../apps/shared/LanguagePicker.swift) | Reusable language selection control |
| [`apps/shared/SimulatorWatchLink.swift`](../apps/shared/SimulatorWatchLink.swift) | Simulator-only transport for isolated watch diagnostics |
| [`apps/shared/SyncProtocol.swift`](../apps/shared/SyncProtocol.swift) | Device pairing, encrypted messages and shared sync types |
| [`apps/watch-widgets/WatchWidgets.swift`](../apps/watch-widgets/WatchWidgets.swift) | Watch complications and widget views |
| [`apps/watch/WatchApp.swift`](../apps/watch/WatchApp.swift) | Watch task list, details and synchronization |

## Client artwork

| File | Purpose |
| --- | --- |
| [`assets/activity/CodeBuddy.png`](../assets/activity/CodeBuddy.png) | CodeBuddy activity icon |
| [`assets/activity/Codex.png`](../assets/activity/Codex.png) | Codex activity icon |
| [`assets/activity/WorkBuddy.png`](../assets/activity/WorkBuddy.png) | WorkBuddy activity icon |
| [`assets/branding/aistate-logo-robot.png`](../assets/branding/aistate-logo-robot.png) | AIState robot artwork for the clients |

## Command line

| File | Purpose |
| --- | --- |
| [`crates/aistate-cli/Cargo.toml`](../crates/aistate-cli/Cargo.toml) | CLI package dependencies and build settings |
| [`crates/aistate-cli/src/codex_approval.rs`](../crates/aistate-cli/src/codex_approval.rs) | Interpret Codex approval state on the desktop |
| [`crates/aistate-cli/src/desktop.rs`](../crates/aistate-cli/src/desktop.rs) | Run the desktop collector and provide task data to the Mac app |
| [`crates/aistate-cli/src/main.rs`](../crates/aistate-cli/src/main.rs) | Parse and dispatch command-line operations |
| [`crates/aistate-cli/src/output.rs`](../crates/aistate-cli/src/output.rs) | Format command output |

## Core library and fixtures

| File | Purpose |
| --- | --- |
| [`crates/aistate-core/Cargo.toml`](../crates/aistate-core/Cargo.toml) | Core library dependencies and build settings |
| [`crates/aistate-core/src/adapters/claude_like.rs`](../crates/aistate-core/src/adapters/claude_like.rs) | Normalize hook payloads from WorkBuddy and CodeBuddy |
| [`crates/aistate-core/src/adapters/codex.rs`](../crates/aistate-core/src/adapters/codex.rs) | Convert Codex hook events to the shared model |
| [`crates/aistate-core/src/adapters/common.rs`](../crates/aistate-core/src/adapters/common.rs) | Shared parsing and field extraction helpers |
| [`crates/aistate-core/src/adapters/mod.rs`](../crates/aistate-core/src/adapters/mod.rs) | Select the adapter for each tool |
| [`crates/aistate-core/src/adapters/tests.rs`](../crates/aistate-core/src/adapters/tests.rs) | Exercise adapter input variations |
| [`crates/aistate-core/src/codex_process.rs`](../crates/aistate-core/src/codex_process.rs) | Identify Codex processes and lifecycle information |
| [`crates/aistate-core/src/event.rs`](../crates/aistate-core/src/event.rs) | Define normalized event data |
| [`crates/aistate-core/src/installer.rs`](../crates/aistate-core/src/installer.rs) | Install, inspect and remove managed hooks |
| [`crates/aistate-core/src/instances.rs`](../crates/aistate-core/src/instances.rs) | Manage tool instances and their configuration directories |
| [`crates/aistate-core/src/lib.rs`](../crates/aistate-core/src/lib.rs) | Export the core Rust modules |
| [`crates/aistate-core/src/paths.rs`](../crates/aistate-core/src/paths.rs) | Resolve application data and configuration paths |
| [`crates/aistate-core/src/spool.rs`](../crates/aistate-core/src/spool.rs) | Store and consume queued local events |
| [`crates/aistate-core/src/state.rs`](../crates/aistate-core/src/state.rs) | Reduce events into per-session task state |
| [`crates/aistate-core/src/summary.rs`](../crates/aistate-core/src/summary.rs) | Build bounded descriptions of requested operations |
| [`crates/aistate-core/src/util.rs`](../crates/aistate-core/src/util.rs) | Shared low-level Rust utilities |
| [`crates/aistate-core/tests/codex_real_replay.rs`](../crates/aistate-core/tests/codex_real_replay.rs) | Replay sanitized desktop events against the state model |
| [`crates/aistate-core/tests/fixtures/codex_desktop_real.jsonl`](../crates/aistate-core/tests/fixtures/codex_desktop_real.jsonl) | Sanitized Codex desktop event stream for replay |
| [`crates/aistate-core/tests/fixtures/codex_permission_request_raw.json`](../crates/aistate-core/tests/fixtures/codex_permission_request_raw.json) | Sample permission request payload for parser tests |

## Hook executable

| File | Purpose |
| --- | --- |
| [`crates/aistate-hook/Cargo.toml`](../crates/aistate-hook/Cargo.toml) | Hook executable dependencies and build settings |
| [`crates/aistate-hook/src/codex_review.rs`](../crates/aistate-hook/src/codex_review.rs) | Handle Codex review events in the hook process |
| [`crates/aistate-hook/src/main.rs`](../crates/aistate-hook/src/main.rs) | Read hook input and enqueue local events |
| [`crates/aistate-hook/tests/hook.rs`](../crates/aistate-hook/tests/hook.rs) | Test the hook executable as a subprocess |

## Build and test tools

| File | Purpose |
| --- | --- |
| [`scripts/PreviewProbe.swift`](../scripts/PreviewProbe.swift) | Check preview extraction for the supported tools |
| [`scripts/SyncProbe.swift`](../scripts/SyncProbe.swift) | Exercise pairing, encrypted sync and device revocation |
| [`scripts/TaskTitleProbe.swift`](../scripts/TaskTitleProbe.swift) | Verify session title resolution |
| [`scripts/apple-icons.swift`](../scripts/apple-icons.swift) | Generate Apple app icons from branding assets |
| [`scripts/build-apple.sh`](../scripts/build-apple.sh) | Build phone and watch targets |
| [`scripts/build-macos.sh`](../scripts/build-macos.sh) | Build and optionally restart the local Mac application |
| [`scripts/check-secrets.py`](../scripts/check-secrets.py) | Scan the working tree, Git index or reachable history for sensitive patterns |
| [`scripts/test-check-secrets.py`](../scripts/test-check-secrets.py) | Verify staged checks and local exclusions in disposable repositories |
| [`scripts/daily-ui.sh`](../scripts/daily-ui.sh) | Internal UI runner for the dedicated daily simulator pair |
| [`scripts/dev-env.sh`](../scripts/dev-env.sh) | Select the checkout-local Rust toolchain |
| [`scripts/e2e.sh`](../scripts/e2e.sh) | Verify hook installation and configuration restoration end to end |
| [`scripts/generate-apple-project.py`](../scripts/generate-apple-project.py) | Generate the Xcode project and target settings |
| [`scripts/probe-staging.sh`](../scripts/probe-staging.sh) | Check staging transport and pairing with temporary devices |
| [`scripts/test-project-config.py`](../scripts/test-project-config.py) | Check external configuration discovery, signing and isolation with temporary files |
| [`scripts/setup.sh`](../scripts/setup.sh) | Initialize settings and fetch locked dependencies |
| [`scripts/doctor.sh`](../scripts/doctor.sh) | Check the toolchain, local settings and optional simulator pair |
| [`scripts/project_config.py`](../scripts/project_config.py) | Load allowlisted client build settings from JSON or environment |
| [`scripts/release-macos.sh`](../scripts/release-macos.sh) | Package, sign and notarize the Mac disk image |
| [`scripts/restart-macos.swift`](../scripts/restart-macos.swift) | Restart the Mac app built from the current checkout |
| [`scripts/simulator-relay.mjs`](../scripts/simulator-relay.mjs) | Support isolated simulator sync and notification tests |
| [`scripts/test-apple-ui.sh`](../scripts/test-apple-ui.sh) | Run iPhone UI tests and collect XCTest results |
| [`scripts/test-daily.py`](../scripts/test-daily.py) | Orchestrate the isolated daily regression and produce reports |
| [`scripts/test-desktop.py`](../scripts/test-desktop.py) | Check desktop collection and tool configuration behavior |
| [`scripts/test-staging.sh`](../scripts/test-staging.sh) | Exercise the staging environment with paired simulators |
| [`scripts/test-sync.sh`](../scripts/test-sync.sh) | Run protocol, outbox and local relay checks |
| [`scripts/test-watch-link.sh`](../scripts/test-watch-link.sh) | Configure the simulator watch debug link or restore native sync |
| [`scripts/test-watch-native.sh`](../scripts/test-watch-native.sh) | Verify native WatchConnectivity delivery and receipts |

## Server and deployment

| File | Purpose |
| --- | --- |
| [`server/admin.mjs`](../server/admin.mjs) | Initialize administrator credentials and serve authenticated console routes |
| [`server/admin.test.mjs`](../server/admin.test.mjs) | Test administrator authentication and console APIs |
| [`server/admin/app.js`](../server/admin/app.js) | Load and render console data and handle user actions |
| [`server/admin/index.html`](../server/admin/index.html) | Structure the Chinese-language administration console |
| [`server/admin/robot.png`](../server/admin/robot.png) | Robot artwork for the administration console |
| [`server/admin/style.css`](../server/admin/style.css) | Layout and styling for the console |
| [`server/apns.mjs`](../server/apns.mjs) | Build and send Apple push requests |
| [`server/certificates.mjs`](../server/certificates.mjs) | Collect and evaluate certificate and renewal status |
| [`server/certificates.test.mjs`](../server/certificates.test.mjs) | Test certificate checks and warning conditions |
| [`server/deploy/aistate-cert-watch.service`](../server/deploy/aistate-cert-watch.service) | Run the certificate collector under systemd |
| [`server/deploy/aistate-cert-watch.timer`](../server/deploy/aistate-cert-watch.timer) | Schedule recurring certificate checks |
| [`server/deploy/aistate-test.service`](../server/deploy/aistate-test.service) | Run the isolated staging relay under systemd |
| [`server/deploy/test-location.inc`](../server/deploy/test-location.inc) | Route HTTPS and WebSocket traffic to the staging instance in Nginx |
| [`server/package-lock.json`](../server/package-lock.json) | Pin Node dependencies and integrity hashes |
| [`server/package.json`](../server/package.json) | Define Node dependencies and test commands |
| [`server/relay.mjs`](../server/relay.mjs) | Serve device registration, pairing, task sync and push routing |
| [`server/relay.test.mjs`](../server/relay.test.mjs) | Exercise relay behavior and notification rules |
| [`server/staging-admin.test.mjs`](../server/staging-admin.test.mjs) | Verify isolation of staging administration |
| [`server/usage.mjs`](../server/usage.mjs) | Aggregate pseudonymous activity, duration and push statistics |
