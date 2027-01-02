import CryptoKit
import XCTest

private let english = ProcessInfo.processInfo.environment["AISTATE_TEST_LANGUAGE"] == "en"
private let localeArguments = ["-AppleLanguages", english ? "(en)" : "(zh-Hans)",
                               "-AppleLocale", english ? "en_US" : "zh_CN"]
private func ui(_ chinese: String, _ englishText: String) -> String {
    english ? englishText : chinese
}

final class PhoneSmokeTests: XCTestCase {
    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor
    func testDemoWithoutMac() {
        let app = XCUIApplication()
        app.launchArguments += localeArguments
        app.launch()
        let enter = app.buttons["demo.enter"]
        XCTAssertTrue(enter.waitForExistence(timeout: 10))
        enter.tap()
        XCTAssertTrue(app.navigationBars[ui("演示模式", "Demo")].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["demo-run"].exists)
        capture(app, "AIState-demo")
        app.buttons["tasks.running"].tap()
        XCTAssertFalse(app.buttons["demo-done"].exists)
        XCTAssertTrue(app.buttons["demo-run"].exists)
        app.buttons["tasks.completed"].tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", ui("整理本周更新日志", "Summarize this week’s changes"))).firstMatch.tap()
        XCTAssertTrue(app.staticTexts[ui("最终回复", "Final response")].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["tasks.all"].tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", ui("个操作待确认", "Pending approvals:"))).firstMatch.tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", ui("为搜索页适配深色模式", "Add dark mode to Search"))).firstMatch.tap()
        XCTAssertTrue(app.staticTexts[ui("演示操作，无需确认", "Demo only · No action required")].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["demo.exit"].tap()
        XCTAssertTrue(enter.waitForExistence(timeout: 5))
        enter.tap()
        app.terminate()
        app.launch()
        XCTAssertTrue(enter.waitForExistence(timeout: 10))
    }

    @MainActor
    func testEnglishDemoAndLanguagePicker() {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.buttons["demo.enter"].waitForExistence(timeout: 10))
        app.buttons["demo.enter"].tap()
        XCTAssertTrue(app.navigationBars["Demo"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["demo-run"].exists)
        app.buttons["demo.exit"].tap()
        app.buttons["Settings"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        let language = app.descendants(matching: .any)["settings.language"].firstMatch
        XCTAssertTrue(language.waitForExistence(timeout: 5))
        capture(app, "AIState-settings")
        language.tap()
        app.buttons["简体中文"].firstMatch.tap()
        XCTAssertTrue(app.buttons["设置"].firstMatch.waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["设置"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["设置"].firstMatch.tap()
        language.tap()
        app.buttons["跟随系统"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Settings"].firstMatch.waitForExistence(timeout: 5))
    }

    @MainActor
    func testUnpairedHomeOpensDeviceSetup() {
        let app = XCUIApplication()
        app.launchArguments += localeArguments
        app.launch()
        XCTAssertTrue(app.navigationBars["AIState"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["mac.download"].firstMatch.waitForExistence(timeout: 5))
        capture(app, "AIState-mac-download")
        app.buttons[ui("配对电脑", "Pair Mac")].firstMatch.tap()
        XCTAssertTrue(app.navigationBars[ui("配对电脑", "Pair Mac")].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons[ui("扫描二维码", "Scan QR Code")].exists)
        XCTAssertTrue(app.buttons[ui("连接", "Connect")].exists)
        capture(app, "AIState-pairing")
    }

    @MainActor
    func testPairedSessionOpensAndClearsApproval() async throws {
        guard let address = ProcessInfo.processInfo.environment["AISTATE_UI_RELAY"] else {
            throw XCTSkip("Start the isolated relay with scripts/test-apple-ui.sh")
        }
        let relay = try Relay(address)
        let desktop = try await relay.request(Credential.self, "devices", method: "POST",
                                              body: SyncCodec.encode(["platform": "mac"]))
        let invite = try await relay.request(Relay.Invite.self, "pairings", method: "POST", credential: desktop)
        let local = P256.KeyAgreement.PrivateKey()
        let link = PairLink(relay: relay, id: invite.pairing, key: local.publicKey.x963Representation,
                            secret: try SyncCrypto.random(32))
        let app = XCUIApplication()
        app.launchArguments += localeArguments
        let daily = ProcessInfo.processInfo.environment["AISTATE_DAILY"] == "1"
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        if daily { app.launchEnvironment["AISTATE_DAILY_RELAY"] = address }
        app.launch()
        XCTAssertTrue(app.navigationBars["AIState"].waitForExistence(timeout: 10))
        if daily {
            let allow = springboard.buttons.matching(NSPredicate(format: "label IN %@", ["允许", "Allow"])).firstMatch
            if allow.waitForExistence(timeout: 5) { allow.tap() }
        }
        app.open(link.url)
        let open = springboard.buttons.matching(NSPredicate(format: "label IN %@", ["打开", "Open"])).firstMatch
        if open.exists { open.tap() }

        var joined: Relay.JoinStatus?
        for _ in 0..<30 {
            let state = try await relay.request(Relay.JoinStatus.self, "pairings/\(link.id)", credential: desktop)
            if state.proof != nil { joined = state; break }
            try await Task.sleep(for: .milliseconds(500))
        }
        let state = try XCTUnwrap(joined, app.debugDescription)
        let phone = try XCTUnwrap(state.phone)
        let publicKey = try XCTUnwrap(state.publicKey.flatMap { Data(base64Encoded: $0) })
        let key = try link.derive(using: local, peer: publicKey)
        let pairBinding = "\(link.id)|\(phone)"
        let proof = try SyncCrypto.open(PairProof.self, XCTUnwrap(state.proof), master: key,
                                        purpose: "join", binding: pairBinding)
        XCTAssertEqual(proof.device, phone)
        let confirmation = try SyncCrypto.seal(PairProof(device: phone, name: "QA Mac"), master: key,
                                              purpose: "confirm", binding: pairBinding)
        _ = try await relay.request(Relay.ResultFlag.self, "pairings/\(link.id)/confirm", method: "POST",
                                    credential: desktop, body: SyncCodec.encode(["confirmation": confirmation]))

        let focus = "abcd1234efab5678abcd1234efab5678"
        let started = SyncUI.now
        var revision = started
        var peer = SyncOutbox.Peer()
        var previous = [SyncedSession]()
        func send(_ phase: String, _ index: Int64, approval: SyncedApproval? = nil, updated: Int64? = nil, showBackground: Bool? = nil) async throws {
            let id = UUID().uuidString
            revision = max(revision + 1, SyncUI.now)
            let sequence = revision
            let binding = "\(link.id)|\(id)|\(sequence)"
            let session = SyncedSession(id: focus, instance: nil, tool: "Codex", project: "Simulator QA",
                state: phase, started: started, updated: updated ?? sequence, calls: 2, lastTool: nil,
                approval: approval, timeline: [])
            let internalTask = showBackground != nil
            let background = SyncedSession(id: focus, instance: nil, tool: "Codex", project: "memories",
                state: phase, started: started, updated: sequence, calls: 1, lastTool: nil, approval: nil, timeline: [])
            let hidden = showBackground == false && TaskVisibility.isCodexBackground(
                source: "codex", variant: "internal", project: background.project)
            let older = SyncedSession(id: "history-test-session", instance: nil, tool: "QA", project: "History QA",
                state: "completed", started: nil, updated: started - 2 * 3_600_000, calls: 1, lastTool: nil,
                approval: nil, timeline: [])
            let newer = SyncedSession(id: "newer-session", instance: nil, tool: "Other", project: "Newest QA",
                state: "completed", started: nil, updated: started - 60_000, calls: 2, lastTool: nil,
                approval: nil, timeline: [])
            let middle = SyncedSession(id: "middle-session", instance: nil, tool: "QA", project: "Middle QA",
                state: "completed", started: nil, updated: started - 90 * 60_000, calls: 1, lastTool: nil,
                approval: nil, timeline: [])
            var sessions = hidden ? [] : [internalTask ? background : session]
            var detail: String?
            if daily && index == 1 {
                var buddy = SyncedSession(id: "workbuddy-session-qa", instance: nil, tool: "WorkBuddy",
                    project: "WorkBuddy QA", state: "running", started: started, updated: sequence,
                    calls: 1, lastTool: nil, approval: nil, timeline: [])
                let preview = TurnPreview(query: ui("检查多任务布局", "Check multitasking layout"), reply: nil)
                buddy.setPreview(preview, key: SyncCrypto.key(key, purpose: "watch"), previous: nil)
                sessions.append(buddy)
                let rows = [ActivityDetail.Row(title: ui("验证状态更新", "Verify status updates"), tool: session.tool, phase: phase, started: started),
                            ActivityDetail.Row(title: preview.query, tool: buddy.tool, phase: buddy.state, started: buddy.started)]
                let content = ActivityDetail(rows: rows, tool: session.tool, project: session.project, action: nil)
                detail = try SyncCrypto.seal(content, master: key, purpose: "activity", binding: "\(link.id)|\(focus)")
            }
            if daily && index == 2 {
                let content = ActivityDetail(taskName: ui("实时活动测试", "Live Activity test"),
                    query: ui("检查状态更新与通知", "Check updates and notifications"),
                    tool: session.tool, project: session.project, action: nil)
                detail = try SyncCrypto.seal(content, master: key, purpose: "activity", binding: "\(link.id)|\(focus)")
            }
            if daily && index == 10 {
                sessions.append(SyncedSession(id: "workbuddy-session-qa", instance: nil, tool: "WorkBuddy",
                    project: "WorkBuddy QA", state: "interrupted", started: started, updated: sequence,
                    calls: 1, lastTool: nil, approval: nil, timeline: []))
            }
            let snapshot = Snapshot(version: 1, computer: "QA Mac", sentAt: sequence, sessions: sessions,
                                    completedHistory: index == 9 ? [older, newer, middle] : nil)
            let ct = try SyncCrypto.seal(snapshot, master: key, purpose: "snapshot", binding: binding)
            let activity = daily && (index <= 3 || index >= 10) ? ActivityState(phase: SyncedSession.activityFocus(in: sessions)?.relayPhase ?? "idle", focus: focus,
                running: sessions.filter { $0.state == "running" }.count, approvals: approval == nil ? 0 : 1,
                started: started, calls: 2, detail: detail, finished: session.isLive ? nil : sequence) : nil
            let events = daily && (index <= 3 || index >= 10) ? peer.taskEvents(sessions, previous: previous,
                muted: [], enabled: true, minimumMs: 60_000) : []
            previous = sessions
            let envelope = SendEnvelope(pair: link.id, id: id, sequence: sequence, ct: ct,
                                        activity: activity, notice: nil, approvalNotices: [], taskNotices: events)
            _ = try await relay.request(Relay.Sent.self, "messages", method: "POST", credential: desktop,
                                        body: SyncCodec.encode(envelope))
        }
        func waitForWatch() async throws {
            if ProcessInfo.processInfo.environment["AISTATE_WC_ONLY"] == "1" {
                try await Task.sleep(for: .seconds(4))
            }
        }
        func captureActivity(_ name: String) async throws {
            let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.001))
            let bottom = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.85))
            top.press(forDuration: 0.1, thenDragTo: bottom)
            try await Task.sleep(for: .seconds(2))
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            self.add(shot)
            XCUIDevice.shared.press(.home)
            app.activate()
            try await Task.sleep(for: .seconds(2))
        }
        try await send("running", 1)
        let row = app.staticTexts["Simulator QA"]
        guard row.waitForExistence(timeout: 12) else { XCTFail(app.debugDescription); return }
        XCTAssertTrue(app.navigationBars[ui("配对电脑", "Pair Mac")].waitForNonExistence(timeout: 5))
        if daily {
            XCTAssertTrue(app.staticTexts[ui("检查多任务布局", "Check multitasking layout")].waitForExistence(timeout: 5))
            try await Task.sleep(for: .seconds(2))
        }
        if daily && ProcessInfo.processInfo.environment["AISTATE_CAPTURE_ACTIVITY"] == "1" {
            try await captureActivity("Activity-Multiple")
            try await send("running", 2)
            try await Task.sleep(for: .seconds(3))
            try await captureActivity("Activity-Single")
            try await send("completed", 3)
            return
        }
        app.buttons["tasks.completed"].tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        app.buttons["tasks.running"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        app.buttons["tasks.all"].tap()
        row.tap()
        let detail = app.navigationBars["Simulator QA"]
        guard detail.waitForExistence(timeout: 8) else { XCTFail(app.debugDescription); return }
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", ui("运行中", "Running"))).firstMatch.exists)
        let approval = SyncedApproval(since: started, action: "修改文件", summary: ui("QA 变更", "QA change"),
                                       reason: nil, files: ["qa.txt"], count: 1, destructive: false)
        try await waitForWatch()
        try await send("awaiting_approval", 2, approval: approval)
        let approvalCard = app.staticTexts[ui("请回到电脑上确认", "Confirm on your Mac")]
        XCTAssertTrue(approvalCard.waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons[ui("确认", "Confirm")].exists)
        try await waitForWatch()
        if daily {
            try await send("waiting_reply", 2)
            let waiting = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", ui("等待你的回复", "Waiting for reply"))).firstMatch
            XCTAssertTrue(waiting.waitForExistence(timeout: 6))
            try await waitForWatch()
            try await send("running", 2)
            XCTAssertTrue(waiting.waitForNonExistence(timeout: 6))
            // Leave room for the notification banner to retract and both screenshots to finish.
            try await Task.sleep(for: .seconds(6))
        }
        try await send("completed", 3)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", ui("已完成", "Completed")))
            .firstMatch.waitForExistence(timeout: 8))
        XCTAssertFalse(approvalCard.exists)
        try await waitForWatch()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        if daily {
            // Wait for the watchOS completion banner to clear before capturing the interrupted rows.
            try await Task.sleep(for: .seconds(12))
            try await send("running", 10)
            let interrupted = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", ui("已中断", "Interrupted"))).firstMatch
            XCTAssertTrue(interrupted.waitForExistence(timeout: 6))
            XCTAssertTrue(row.exists)
            try await waitForWatch()
            try await send("interrupted", 11)
            XCTAssertTrue(app.staticTexts["WorkBuddy QA"].waitForNonExistence(timeout: 6))
            XCTAssertTrue(interrupted.waitForExistence(timeout: 6))
            try await waitForWatch()
            try await Task.sleep(for: .seconds(5))
            row.tap()
            XCTAssertTrue(detail.waitForExistence(timeout: 5))
            app.open(try XCTUnwrap(URL(string: "aistate://session/expired-task")))
            XCTAssertTrue(detail.waitForNonExistence(timeout: 6))
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["tasks.all"].exists)
        }
        // Cross the stale deadline without another relay event, then revive the same ID.
        try await send("stale", 4, updated: SyncUI.now - 40 * 60_000 + 9_000)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", ui("可能已停止", "Possibly stopped")))
            .firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(row.waitForNonExistence(timeout: 12))
        try await waitForWatch()
        try await send("running", 5, updated: SyncUI.now)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", ui("运行中", "Running")))
            .firstMatch.waitForExistence(timeout: 5))
        try await waitForWatch()
        let memory = app.staticTexts["memories"]
        try await send("running", 6, showBackground: false)
        XCTAssertTrue(row.waitForNonExistence(timeout: 6))
        XCTAssertFalse(memory.exists)
        try await waitForWatch()
        try await send("running", 7, showBackground: true)
        XCTAssertTrue(memory.waitForExistence(timeout: 6))
        try await waitForWatch()
        try await send("running", 8, showBackground: false)
        XCTAssertTrue(memory.waitForNonExistence(timeout: 6))
        try await waitForWatch()
        if address.hasPrefix("http://127.0.0.1:"), ProcessInfo.processInfo.environment["AISTATE_TEST_FEEDBACK"] == "1" {
            func openSettings() {
                let button = app.buttons[ui("设置", "Settings")]
                XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 8))
                button.tap()
                XCTAssertTrue(app.navigationBars[ui("设置", "Settings")].waitForExistence(timeout: 5))
            }
            try await send("completed", 9, showBackground: false)
            app.buttons["tasks.completed"].tap()
            let history = app.staticTexts["History QA"]
            XCTAssertTrue(history.waitForExistence(timeout: 6))
            capture(app, "AIState-history")
            let newest = app.staticTexts["Newest QA"]
            let middle = app.staticTexts["Middle QA"]
            XCTAssertTrue(newest.exists && middle.exists)
            XCTAssertLessThan(newest.frame.minY, middle.frame.minY)
            XCTAssertLessThan(middle.frame.minY, history.frame.minY)
            openSettings()
            app.descendants(matching: .any)["history.duration"].firstMatch.tap()
            app.descendants(matching: .any)[ui("1 小时", "1 hr")].firstMatch.tap()
            app.buttons[ui("保存", "Save")].tap()
            XCTAssertTrue(history.waitForNonExistence(timeout: 5))
            openSettings()
            app.descendants(matching: .any)["history.duration"].firstMatch.tap()
            app.descendants(matching: .any)[ui("24 小时", "24 hr")].firstMatch.tap()
            app.buttons[ui("保存", "Save")].tap()
            XCTAssertTrue(history.waitForExistence(timeout: 5))
            openSettings()
            let permission = app.buttons["notifications.permission"]
            XCTAssertTrue(permission.wait(for: \.isEnabled, toEqual: true, timeout: 5))
            // Only the daily simulator grants notification access at launch.
            if daily {
                XCTAssertTrue(permission.label.contains(ui("通知设置", "Notification Settings")))
                permission.tap()
                let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
                XCTAssertTrue(settings.wait(for: .runningForeground, timeout: 6))
                app.activate()
                XCTAssertTrue(permission.wait(for: \.isHittable, toEqual: true, timeout: 5))
            }
            let unpair = app.buttons[ui("解绑…", "Unpair…")].firstMatch
            for _ in 0..<3 {
                if unpair.exists && unpair.isHittable { break }
                app.swipeUp()
            }
            unpair.tap()
            let dialog = app.alerts.firstMatch
            guard dialog.waitForExistence(timeout: 5) else { XCTFail("Missing unpair alert"); return }
            XCTAssertTrue(dialog.staticTexts["QA Mac"].exists)
            XCTAssertTrue(dialog.buttons[ui("解绑", "Unpair")].exists)
            XCTAssertEqual(dialog.frame.midX, app.frame.midX, accuracy: 12)
            XCTAssertEqual(dialog.frame.midY, app.frame.midY, accuracy: app.frame.height * 0.1)
            capture(app, "AIState-unpair")
            dialog.buttons[ui("取消", "Cancel")].tap()
            XCTAssertTrue(dialog.waitForNonExistence(timeout: 5))
            XCTAssertTrue(unpair.exists)
            let version = app.staticTexts["app.version"]
            for _ in 0..<3 {
                if version.exists && version.isHittable { break }
                app.swipeUp()
            }
            XCTAssertTrue(version.wait(for: \.isHittable, toEqual: true, timeout: 5))
            XCTAssertTrue(version.label.hasPrefix(ui("版本 ", "Version ")))
            XCTAssertFalse(version.label.contains("–"))
            capture(app, "AIState-version")
            app.buttons[ui("保存", "Save")].tap()
            openSettings()
            app.buttons[ui("产品反馈", "Feedback")].tap()
            let submit = app.buttons["feedback.submit." + address]
            guard submit.waitForExistence(timeout: 5) else { XCTFail("Expected isolated feedback service"); return }
            XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", address)).firstMatch.exists)
            capture(app, "AIState-feedback")
            XCTAssertFalse(submit.isEnabled)
            let field = app.textViews.firstMatch
            field.tap()
            field.typeText("Feedback UI test")
            XCTAssertTrue(submit.isEnabled)
            if !submit.isHittable { app.swipeUp() }
            submit.tap()
            XCTAssertTrue(app.staticTexts[ui("反馈已提交，谢谢你的建议！", "Thanks for your feedback!")].waitForExistence(timeout: 8))
        }
        _ = try await relay.authenticate("peers/\(link.id)", credential: desktop)
    }
}
