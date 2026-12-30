# AIState technical design

[简体中文](../AIState技术方案.md) · [Requirements](requirements.en.md) · [Source guide](files.en.md)

**Historical design v0.2 · December 23, 2026.** This English overview covers the design for requirements v0.3. It records proposals and early observations. For deployment use the [current configuration guide](configuration.en.md).

## 1–2. Decisions and integration research

A small Rust executable receives hook input synchronously. In phase one it records the event locally and returns without deciding permissions. The persistent desktop process takes responsibility for network work. This keeps a slow or offline relay out of the coding tool's critical path.

| Integration | Design implication |
| --- | --- |
| Codex desktop and CLI | Check trust after changing hook definitions. Keep commands stable to avoid unnecessary reapproval |
| CodeBuddy IDE and CLI | Both can read the same settings file, but event support varies by interface. Avoid duplicate installation |
| WorkBuddy | Check its actual configuration and event sequence separately. Similar input formats do not guarantee identical behavior |
| iOS and watchOS | System budgets and settings affect remote starts, updates, alert routing and Smart Stack visibility. Verify on physical devices |

Treat hook availability, timeout limits and decision support as separate capabilities. The proposal reserved future permission handling behind adapter-specific checks.

## 3–4. Architecture and technology

| Layer | Historical proposal | Source in this repository |
| --- | --- | --- |
| Desktop | Tauri 2 with Rust and a web interface | [Native macOS client](../apps/macos/) and [Rust CLI](../crates/aistate-cli/) |
| Collection | Compiled helper and adapters | [Hook](../crates/aistate-hook/) and [core](../crates/aistate-core/) |
| Relay | Rust, axum, PostgreSQL and Redis | [Node.js relay](../server/relay.mjs) with file-backed state |
| Mobile | Native SwiftUI clients and extensions | [Phone](../apps/ios/), [watch](../apps/watch/) and [shared Swift code](../apps/shared/) |

Follow the current source when choosing dependencies. The proposed desktop database and cloud stack are historical choices.

## 5. Desktop design

- **Processes and paths.** Keep instance configuration, hook binaries, event queues, runtime markers and diagnostic captures separate. Resolve platform-specific paths centrally. Use stable commands and quote paths correctly.
- **Installation.** Inspect existing configuration, back it up, lock it and replace it atomically. Verify the result and preserve unrelated entries. Identify owned hooks during repair and removal. Distinguish installed, trusted and verified states.
- **Collection.** Read standard input, normalize tool-specific fields, limit sensitive text and append to a local queue. Keep optional raw capture isolated. Wake the reader promptly and retain a polling fallback. Checkpoint progress for recovery.
- **Adapters and state.** Partition by instance and session. Correlate tool use and permission events where identifiers exist. Treat resumed work, cancellation and terminal events as reasons to clear stale alerts. Preserve the parent task across subagent stops.
- **Operation summaries.** Identify command execution, writes, moves and deletions. Show affected files where possible. Follow the tool's risk assessment and respect privacy settings.
- **Proposals.** The original design considered SQLite for local state, a local authorization broker for future decisions and Windows-specific tray integration, path handling, credential storage, locking and signing.

## 6–7. Relay and security

The relay registers and pairs devices, tracks connections, routes envelopes, stores recoverable snapshots and sends APNs updates. Authenticate each device, separate routing metadata from encrypted bodies and revoke grants on unpairing.

The design uses a one-time pairing secret, a human-readable comparison code, P-256 key agreement, HKDF and AES-GCM. Keep long-lived credentials in platform secure storage. Restrict the watch to read access. A proposed future decision path would bind a signature to the exact pending request and reject replay or a second resolution.

The early design assumed minimal server visibility. **Current administrators can read session titles.** Review [current metadata, previews and local storage](../README.en.md#privacy-and-security) before deployment.

## 8–9. Phone and watch

Use a foreground connection for fresh state and recover snapshots when returning to the app. The notification extension can process encrypted updates independently of the main process. Live Activities need separate start and update tokens. Prioritize state changes, throttle routine counters and render elapsed time locally. Fall back to a limited display if private content cannot be read.

The watch receives phone snapshots through WatchConnectivity and can use a read-only grant. Smart Stack, complications, mirrored alerts and foreground lists have independent refresh behavior. An updated list alone cannot prove an alert appeared.

## 10–11. Messages and flows

| Flow | Expected behavior |
| --- | --- |
| Pairing | Exchange an invitation, compare codes, confirm on Mac and establish device credentials |
| Snapshot | Deliver the latest state, reject obsolete updates and reconcile after reconnect |
| Command requires approval | Record the operation, notify the phone and watch, leave the tool's prompt in control and withdraw reminders after resolution |
| Interrupted turn | Clear outstanding alerts and reflect the terminal event |
| Network outage | Queue locally and reconnect with current state and still-relevant reminders |
| Future signed decision | Validate the device, request and freshness, resolve once and return the result to the original hook |

See [original message definitions](../AIState技术方案.md#10-消息类型加密内容) for the draft and [SyncProtocol.swift](../apps/shared/SyncProtocol.swift) for the implementation.

## 12–13. Reliability and requirements changes

The proposed P95 budgets were 50 ms for local hooks and three seconds for notification latency. Measure each segment separately. Bound queues, deduplicate retries, prioritize terminal events and plan for system activity limits. Tool timeouts constrain any future blocking approval mechanism. Preserve the original desktop prompt when capabilities are uncertain.

## 14. Feasibility checks

The first checks cover actual hook payloads, trust, permission outcomes, timeout limits and differences between tool variants. Next verify push-to-start, extension decryption, watch presentation, notification withdrawal, hook overhead and end-to-end latency. Defer interactive watch decisions and tool-specific allow/deny experiments until a separate authorization phase.

### Codex desktop observations

In the December 23 run, desktop and CLI shared `~/.codex/hooks.json`. The tool needed trust after installation. The observed approval path produced `PreToolUse → PermissionRequest → PostToolUse`. Denial could lead straight to `Stop`. A permission request lacked `tool_use_id`, so the adapter could not rely on that ID alone. A sandbox attempt could precede escalation. Plain command output did not reliably identify the exit status.

An asynchronous question returned an acknowledgment quickly. Keep the waiting state until an answer or terminal event. A normal stop invalidates the question. See the [sanitized fixtures](../crates/aistate-core/tests/fixtures/) and [replay test](../crates/aistate-core/tests/codex_real_replay.rs).

## 15–17. Testing, risks and schedule

Test parsing and state transitions with fixtures, restore unrelated hooks byte for byte, check concurrent writers, simulate reconnects and verify actual device presentation separately. Track trust changes and tool upgrades. Redact diagnostic samples. Test notification budgets, missing keys and delayed or absent follow-up events.

The estimate assigned one or two engineers each to desktop and Apple clients, plus half to one full-time role for product and QA. The proposed 13 weeks covered feasibility, desktop, relay and phone, watch, then beta. The first feasibility checks would determine supported tools and hook formats. See [acceptance results](acceptance.en.md) for measured outcomes.
