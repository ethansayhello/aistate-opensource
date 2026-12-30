# Phase-one acceptance record

[简体中文](../一期验收记录.md) · [Acceptance criteria](requirements.en.md#11-phase-one-acceptance-checklist) · [Current test commands](../README.en.md#development-and-testing)

These results describe specific historical runs. They do not certify the current build.

## December 23, 2026 · Local checks

The initial run used isolated tool configurations, a loopback relay and Swift protocol clients for phone and watch.

| Check | Observation | Evidence |
| --- | --- | --- |
| Rust | 81 tests passed, formatting and Clippy passed | `cargo test --locked --workspace --offline` |
| Desktop | Directory validation, pause and removal passed. Simulated probes for all three tools reached running without writing to the real verification queue | `scripts/e2e.sh` and `scripts/test-desktop.py` |
| Release hook | P95 of 1,000 calls per tool including process launch, stdin and enqueue was 6.97 ms for Codex, 6.60 ms for CodeBuddy and 6.54 ms for WorkBuddy | Isolated local queue, target 50 ms |
| Durable outbox | Recovered pending notifications, replaced resolved offline requests with withdrawals, removed acknowledged and expired items | `scripts/test-sync.sh` |
| Pairing | Swift clients exchanged encrypted diagnostics, unpaired devices and tested read-only watch grants and revocation | `scripts/test-sync.sh` |
| WebSocket | P95 2.14 ms over 30 sends to frame receipt | Loopback only |
| Push generation | Mock delivery covered deduplication, merging four pending requests and event muting | `server/relay.test.mjs` |
| Apple builds | Local Mac signature verified. Phone, watch and both widget targets built | Mac and Apple build scripts |
| iPhone simulator | Two UI checks passed, covering pairing, sheet dismissal, details, pending cards and withdrawal | iOS 27.3 (24C64), `scripts/test-apple-ui.sh` |
| Watch simulator | Installed and launched. System pairing appeared connected, but task count stayed at zero with `WCSession has not been activated` | watchOS 27.3 (24S308) |

### Limits of the initial run

- The local environment lacked a valid Apple signing identity, configured entitlements and push credentials.
- CoreSimulator 1215.3 reported an app conduit connection failure (NSCocoaErrorDomain 4099). Activation checks, sync on installation changes and logging were added. Phone UI checks still passed, but the watch continued waiting for sync.
- Public HTTPS/WSS, remote Lock Screen start, Dynamic Island navigation, Smart Stack, complications, notification withdrawal, three-second P95 and 99% delivery still needed device tests. watchOS controls background haptics.
- Real CodeBuddy and WorkBuddy approval sequences and maximum hook timeouts remained open. CLI diagnostics and encrypted receipts passed, but the isolated Mac GUI preview did not return a result.

## December 26, 2026 · Physical devices

The follow-up used a signed iPhone 14 Pro and Apple Watch Series 9 with a public relay. The phone was locked and the watch worn, unlocked and showing its face. Times below are Beijing time. Three Python tests in the real Codex PhoneRun task passed in 65.004 seconds. Three relay tests passed.

| Time | First run |
| --- | --- |
| 21:18:34.231 | Running count rose from one to two. Silent refresh was throttled. APNs accepted an activity update but the phone background summary stayed at one |
| 21:19:46.654 | Mac recorded completion with the other conversation still active |
| 21:19:46.899 | Relay accepted the final snapshot. Count returned to one |
| 21:19:47.403 | APNs accepted the notification and activity update |
| 21:19:47.407–415 | The phone extension verified and persisted the encrypted payload, about 761 ms after Mac completion including clock skew |
| 21:20:00–06 | Locked phone cache showed completion. Watch expiry minus five minutes matched the Mac event. A debug timeout prevented exact timing |

Only the phone visibly showed the first alert. The Lock Screen stayed at one. The team switched from passive to ordinary soundless completion notifications and moved the running count into the activity title.

### Second run

At 21:23:19 a second real Codex task began. All three tests passed. While it ran, the phone app cache lacked this task and the watch summary stayed at one. The observer saw the Lock Screen count rise to two and return to one.

Mac completion was recorded at 21:24:42.719. APNs accepted the alert at 21:24:43.258. The extension received it at 21:24:43.376 and persisted it at 21:24:43.386, approximately 667 ms after completion. At 21:24:55 the locked phone's cached completion matched the Mac. Both devices showed the alert. A retried watch read confirmed the expiry matched completion plus five minutes.

These observations establish neither simultaneous presentation nor an exact watch latency. Two runs cannot establish P95 or delivery rate. A visible alert can invoke the extension while intermediate running-state changes take a different path.
