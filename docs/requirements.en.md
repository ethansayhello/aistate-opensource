# AIState product requirements

[简体中文](../AIState需求文档.md) · [Design](design.en.md) · [Acceptance results](acceptance.en.md)

**Historical requirements v0.3 · December 23, 2026.** This English overview follows the original sections. The targets below describe what the team intended to test. For supported OS versions, preview defaults, metadata visibility and current features, use the [current README](../README.en.md).

## 1–2. Goals and scenarios

Developers often leave a Mac running a long refactor or several coding sessions. They need to know when work is ready to review, when a tool needs attention and which project is affected. A glance at the phone or watch should answer those questions without exposing full conversation history.

| Scenario | Expected experience |
| --- | --- |
| Codex finishes a refactor | See completion on the watch and return to review |
| WorkBuddy requests permission to run a command | See the tool, project and operation, then respond in the original tool |
| A tool asks to delete files | See the affected paths and count where privacy settings permit |
| An assistant asks a conversational question | Receive a reply reminder without permission buttons |
| Multiple tools run concurrently | Distinguish running, blocked and failed sessions by tool and instance |
| A developer leaves the desk | Check time and progress from the Lock Screen or Smart Stack |
| One integration becomes distracting | Pause that instance independently and resume later |

The proposed targets were P95 event-to-phone latency at most three seconds on a healthy network, P95 hook overhead at most 50 ms and delivery of at least 99% of critical notifications. The desired reduction in mean approval wait was at least 30% with reminders and 50% with future remote decisions.

## 3–4. Scope and architecture

Phase one observes tasks and sends reminders. The original tool owns every decision. The desktop collects local events, normalizes them by instance and session, then sends encrypted snapshots through a relay. The phone renders progress and passes updates to an optional watch. Local monitoring remains useful without a phone.

Remote decisions, a Windows tray client, Android, additional tools and direct LAN transport were later proposals. The plan excludes controlling entire coding sessions from the watch.

## 5. Functional requirements

### 5.1 Desktop

1. Show configured instances with tool type, name, folder, collection switch and verification state. Distinguish an installed hook awaiting its first task from one verified by actual events.
2. Let users choose Codex, WorkBuddy or CodeBuddy, accept a default directory or browse for another, and name each instance. Normalize paths and reject missing, inaccessible or duplicate locations. Warn when identifying files are missing and allow explicit confirmation.
3. Expose setup steps, hook trust instructions, diagnostics and repair in instance details. Keep an unavailable removable directory recoverable. Distinguish a simulated check from first use.
4. Back up configuration before writing. Preserve unrelated hooks and user edits, identify owned entries, lock concurrent changes and restore cleanly on removal. Keep the command stable across upgrades.
5. Write events locally and return immediately, even for approval requests. A disabled instance stops reporting. Collection failures must leave the original tool usable.
6. Merge events into sessions. Show status, tool, project, elapsed time, calls and pending operations in the menu bar. Clear obsolete reminders after progress, interruption or closure. Separate portable event logic from OS-specific signing, startup, storage and user interface code.

### 5.2 Relay

Register devices, pair them, authenticate connections, route encrypted state and trigger notifications. Handle disconnects, obsolete updates, duplicates and revocation. A reconnect should deliver the newest useful state without replaying every intermediate alert.

### 5.3 iPhone

List tasks by tool and instance. Open session details from a notification or Live Activity after unlocking. Show what needs approval and direct the user back to the computer. Offer notification preferences, quiet periods and privacy controls. The original proposal kept operation summaries off the Lock Screen.

### 5.4 Apple Watch

Use Smart Stack for ongoing work, complications for the most urgent status and a watch list for detail. Show a relevant alert when attention is needed and withdraw resolved alerts. Support users without a watch and respect system notification routing.

### 5.5 Proposed remote decisions

A later phase would let a paired device allow or deny one operation when the tool supports it. Denial would return control to the tool without terminating the entire session. Respect tool policy, identify the exact request, authenticate the deciding device, reject replay and fall back to the desktop on timeout. Questions remain conversational.

## 6. State model

| Input | Proposed transition or action |
| --- | --- |
| `SessionStart` | Idle |
| `UserPromptSubmit` | Running, start or update the activity |
| `PreToolUse` / `PostToolUse` | Update calls and latest tool. A failed call alone need not terminate the turn |
| `PermissionRequest` or equivalent alert | Awaiting approval, highlight and notify |
| Progress after local action | Clear the pending reminder and resume running |
| Question | Indicate that a reply is needed without approval controls |
| `Stop` | Complete or report abnormal termination. Apply the short-task notification threshold |
| `SubagentStop` | Leave the parent session unchanged |
| `SessionEnd` | Withdraw pending reminders and move to history |
| Extended silence while running | Flag a possible stop. Do not expire a pending approval solely due to silence |

## 7–8. Operational constraints and draft data

The plan targeted at most 80 MB resident desktop memory, near-zero idle CPU and push-driven watch updates. Resume reading from a durable offset after restart. Buffer offline work and discard superseded states. Back up hook files and keep pairing keys in secure OS storage.

The original privacy design favored metadata and optional approval summaries. Today's builds can preview requests and final replies. Read the [current privacy boundaries](../README.en.md#privacy-and-security) before pairing.

The [original data examples](../AIState需求文档.md#8-数据结构草案) cover line-delimited hook events, pre-encryption snapshots, notification messages, local tool configuration and proposed signed decisions. Use the [shared protocol](../apps/shared/SyncProtocol.swift) for current formats.

## 9–10. Planning and risks

The first estimate allocated two weeks to feasibility, three to Mac integration, four to relay and phone, two to watch and two to beta testing. Later estimates set aside four to five weeks for remote approval. Platform support and release dates remained open.

Key risks include trust resets, conflicting writes, disconnected disks, incomplete tool events, incompatible hook formats, notification budgets and Lock Screen exposure. Validate each tool version, offer repair and privacy controls, and provide app views when system surfaces are unavailable.

## 11. Phase-one acceptance checklist

1. Add each tool with defaults, verify real events and restore the original configuration on removal.
2. Check running status within three seconds, Lock Screen details and deep linking.
3. Verify a prompt approval alert, read-only operation card and normal desktop prompt.
4. With the phone locked, check watch reminders and automatic withdrawal after handling.
5. Check Smart Stack without opening the watch app.
6. Check recurring reminders, interruption cleanup, file deletion details and separate reply reminders.
7. Pause and resume one integration without affecting others.
8. Verify completion alerts and the configured short-task threshold.
9. Reconnect after five minutes offline and check final state without duplicates.
10. Confirm the coding tool works when collection fails or the desktop app exits.
11. Inspect transport and compare exposed fields with the applicable privacy rules.
12. Check that the complication prioritizes the most urgent state.
13. Exercise invalid, unreadable, duplicate and unexpected directories.
14. Verify two instances of one tool remain distinguishable on the phone.
