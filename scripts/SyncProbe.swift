import CryptoKit
import Foundation

/// Verifies that the Apple client protocol and a live local relay interoperate.
@main
enum SyncProbe {
    @MainActor
    static func testVisibility() async throws {
        precondition(TaskVisibility.isCodexBackground(source: "codex", variant: nil, project: "memories"))
        precondition(TaskVisibility.isCodexBackground(source: "codex", variant: "internal", project: "nested"))
        precondition(!TaskVisibility.isCodexBackground(source: "codex", variant: "workspace", project: "memories"))
        precondition(!TaskVisibility.isCodexBackground(source: "workbuddy", variant: nil, project: "memories"))
        precondition(!TaskVisibility.isCodexBackground(source: "codex", variant: nil, project: "aistate"))
        let start: Int64 = 1_700_000_000_000
        let card = ActivityState(phase: "completed", focus: "task", running: 0, approvals: 0,
                                 started: start, calls: 1, detail: nil, revision: 12)
        let decodedCard = try SyncCodec.decode(ActivityState.self, SyncCodec.encode(card))
        precondition(!decodedCard.acceptsSnapshot(sequence: 11, sent: start, now: start + 1000, live: true))
        precondition(!decodedCard.acceptsSnapshot(sequence: 12, sent: start, now: start + 240_000, live: true))
        precondition(decodedCard.acceptsSnapshot(sequence: 13, sent: start, now: start + 1000, live: true))
        precondition(decodedCard.acceptsSnapshot(sequence: 13, sent: start, now: start + 310_000, live: false))
        precondition(!decodedCard.acceptsSnapshot(sequence: 11, sent: start, now: start + 310_000, live: false))
        func session(_ state: String, threshold: Int? = nil) -> SyncedSession {
            SyncedSession(id: "same-task", instance: nil, tool: "Codex", project: "test", state: state,
                started: start - 100_000, updated: start, calls: 1, lastTool: nil,
                approval: nil, timeline: [], staleAfterMinutes: threshold)
        }
        var peer = SyncOutbox.Peer()
        func transition(_ from: String, _ to: String, enabled: Bool = true) -> [String] {
            let events = peer.taskEvents([session(to)], previous: [session(from)], muted: [],
                                         enabled: enabled, minimumMs: 120_000)
            peer.append(events, at: start)
            return events.map(\.type)
        }
        precondition(transition("running", "completed").isEmpty)
        precondition(transition("running", "waiting_reply") == ["waiting_reply"])
        peer = try SyncCodec.decode(SyncOutbox.Peer.self, SyncCodec.encode(peer))
        precondition(peer.notices.first?.tool == .codex)
        precondition(NoticeTool(source: "Private alias") == nil)
        precondition(transition("waiting_reply", "running") == ["reply_resolved"])
        precondition(peer.notices.map(\.type) == ["reply_resolved"])
        precondition(transition("running", "completed") == ["completed"])
        precondition(transition("completed", "completed").isEmpty)
        precondition(transition("running", "completed").isEmpty)
        precondition(transition("running", "waiting_reply") == ["waiting_reply"])
        precondition(transition("waiting_reply", "completed", enabled: false) == ["reply_resolved"])
        for (state, threshold, minutes) in [("completed", nil, 5), ("interrupted", nil, 5), ("error", nil, 30),
                                            ("stale", nil, 40), ("stale", 2, 12), ("stale", 1440, 1450)] {
            let record = session(state, threshold: threshold)
            let decoded = try SyncCodec.decode(SyncedSession.self, SyncCodec.encode(record))
            let end = start + Int64(minutes) * 60_000
            precondition(decoded.isVisible(at: end - 1))
            precondition(!decoded.isVisible(at: end))
            precondition(!decoded.isVisible(at: end + 1))
        }
        precondition(transition("waiting_reply", "interrupted") == ["reply_resolved"])
        precondition(transition("running", "interrupted").isEmpty)
        precondition(SyncedSession.activityFocus(in: [session("interrupted"), session("running")])?.state == "running")
        precondition(SyncedSession.activityFocus(in: [session("interrupted")])?.relayPhase == "idle")
        for state in ["interrupted", "idle"] {
            precondition(SyncedSession.activityPath("same-task", in: ["mac": [session(state)]]).isEmpty)
        }
        precondition(SyncedSession.activityPath("missing", in: ["mac": [session("running")]]).isEmpty)
        precondition(SyncedSession.activityPath("same-task", in: ["mac": [session("running")]]) == ["same-task"])
        precondition(!session("idle").isVisible(at: start))
        for state in ["running", "awaiting_approval", "waiting_reply"] {
            precondition(session(state).isVisible(at: start + 7 * 86_400_000))
        }
        let history = Snapshot(version: 1, computer: "Test", sentAt: start, sessions: [],
                               completedHistory: [session("completed")])
        let restored = try SyncCodec.decode(Snapshot.self, SyncCodec.encode(history))
        precondition(CompletionWindow.normalized(0) == 1440)
        for minutes in CompletionWindow.options {
            let end = start + Int64(minutes) * 60_000
            precondition(restored.phoneSessions(at: end - 1, minutes: minutes).count == 1)
            precondition(restored.phoneSessions(at: end, minutes: minutes).isEmpty)
        }
        let resumed = Snapshot(version: 1, computer: "Test", sentAt: start, sessions: [session("running")],
                               completedHistory: [session("completed")])
        precondition(resumed.phoneSessions(at: start, minutes: 1440) == [session("running")])
        let digest = CompanionDigest(sessions: [session("completed"), session("error")], now: start)
        precondition(digest.completed == 1 && digest.errors == 1)
        precondition(digest.at(start + 300_000).completed == 0)
        precondition(digest.at(start + 300_000).errors == 1)
        precondition(digest.at(start + 1_800_000).errors == 0)
        let timer = VisibilityTimer()
        var refreshes = 0
        let now = SyncUI.now
        timer.schedule([now + 20], at: now) { refreshes += 100 }
        timer.schedule([now - 10, now + 40], at: now) { refreshes += 1 }
        try await Task.sleep(for: .milliseconds(180))
        precondition(refreshes == 1)
        print("Visibility boundaries, old snapshots, custom thresholds, widget expiry and timer rescheduling passed")
    }

    @MainActor
    static func testUsage(_ relay: Relay, _ clients: [Credential]) async throws {
        let meters = clients.map { identity in
            let meter = ForegroundUsage()
            meter.configure([relay.url: identity])
            meter.setActive(true)
            meter.setActive(true)
            return meter
        }
        try await Task.sleep(for: .milliseconds(300))
        for meter in meters { meter.setActive(false) }
        struct Store: Decodable {
            struct Day: Decodable { let users: [String:Int]; let launches: [String:Int]?; let ms: [String:Int] }
            let days: [String:Day]
        }
        let file = URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent("relay.json.usage")
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(100))
            guard let bytes = try? Data(contentsOf: file),
                  let store = try? JSONDecoder().decode(Store.self, from: bytes) else { continue }
            let users = Set(store.days.values.flatMap { $0.users.keys })
            let sums = ["mac","iphone","watch"].map { platform in
                store.days.values.reduce(0) { $0 + ($1.ms[platform] ?? 0) }
            }
            let launches = store.days.values.flatMap { $0.launches ?? [:] }
            let merged = Set(launches.map { $0.key }) == users && launches.reduce(0) { $0 | $1.value } == 3
            if merged && users.count == 1 && sums.allSatisfy({ $0 > 0 }) {
                print("Foreground intervals from all three clients counted as one paired user")
                return
            }
        }
        throw SyncError(message: "Missing cross-device foreground statistics")
    }

    static func main() async throws {
        try await testVisibility()
        let relay = try Relay(CommandLine.arguments[1])
        try testOutbox(directory: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true))
        func register(_ role: String) async throws -> Credential {
            try await relay.request(Credential.self, "devices", method: "POST",
                                    body: SyncCodec.encode(["platform": role]))
        }
        let desktop = try await register("mac")
        let phone = try await register("iphone")
        for identity in [desktop, phone] {
            let data = try SyncCodec.encode(["anonymousID": UUID().uuidString])
            for _ in 0..<2 {
                _ = try await relay.request(Relay.ResultFlag.self, "usage/launch", method: "POST",
                                            credential: identity, body: data)
            }
        }
        let invite = try await relay.request(Relay.Invite.self, "pairings", method: "POST", credential: desktop)
        let macKey = P256.KeyAgreement.PrivateKey()
        let link = PairLink(relay: relay, id: invite.pairing, key: macKey.publicKey.x963Representation,
                            secret: try SyncCrypto.random(32))
        let scanned = try PairLink(link.url.absoluteString)
        let phoneKey = P256.KeyAgreement.PrivateKey()
        let phoneShare = try scanned.derive(using: phoneKey, peer: scanned.key)
        let identity = "\(scanned.id)|\(phone.device)"
        let join = try SyncCrypto.seal(PairProof(device: phone.device, name: "iPhone test"),
                                      master: phoneShare, purpose: "join", binding: identity)
        let body = Relay.JoinBody(publicKey: phoneKey.publicKey.x963Representation.base64EncodedString(), proof: join)
        _ = try await relay.request(Relay.ResultFlag.self, "pairings/\(invite.pairing)/join", method: "POST",
                                    credential: phone, body: SyncCodec.encode(body))
        let state = try await relay.request(Relay.JoinStatus.self, "pairings/\(invite.pairing)", credential: desktop)
        let desktopShare = try link.derive(using: macKey, peer: Data(base64Encoded: state.publicKey!)!)
        let proof = try SyncCrypto.open(PairProof.self, state.proof!, master: desktopShare, purpose: "join", binding: identity)
        precondition(proof.device == phone.device && proof.name == "iPhone test")
        precondition(scanned.verificationCode(key: phoneShare) == link.verificationCode(key: desktopShare))
        let confirmation = try SyncCrypto.seal(PairProof(device: phone.device, name: "Mac test"),
                                              master: desktopShare, purpose: "confirm", binding: identity)
        _ = try await relay.request(Relay.ResultFlag.self, "pairings/\(invite.pairing)/confirm", method: "POST",
                                    credential: desktop, body: SyncCodec.encode(["confirmation": confirmation]))
        let confirm = try await relay.request(Relay.JoinStatus.self, "pairings/\(invite.pairing)", credential: phone)
        let clear = try SyncCrypto.open(PairProof.self, confirm.confirmation!, master: phoneShare,
                                        purpose: "confirm", binding: identity)
        precondition(clear.name == "Mac test")
        let seq = SyncUI.now
        let id = UUID().uuidString
        let binding = "\(invite.pairing)|\(id)|\(seq)"
        let snapshot = Snapshot(version: 1, computer: "Private Mac", sentAt: seq, sessions: [])
        let seal = try SyncCrypto.seal(snapshot, master: desktopShare, purpose: "snapshot", binding: binding)
        let envelope = SendEnvelope(pair: invite.pairing, id: id, sequence: seq, ct: seal,
                                    activity: nil, notice: nil, approvalNotices: [])
        _ = try await relay.request(Relay.Sent.self, "messages", method: "POST", credential: desktop,
                                    body: SyncCodec.encode(envelope))
        let inbox = try await relay.request(Relay.Inbox.self, "inbox", credential: phone)
        precondition(inbox.messages.count == 1)
        let socket = try relay.socket(credential: phone, since: [:])
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }
        let frame: Data
        switch try await socket.receive() {
        case .string(let text): frame = Data(text.utf8)
        case .data(let data): frame = data
        @unknown default: fatalError("Unexpected WebSocket frame")
        }
        let streamed = try SyncCodec.decode(Relay.Inbox.self, frame)
        precondition(streamed.messages.first?.ct == inbox.messages.first?.ct)
        let encrypted = inbox.messages[0]
        let plain = try SyncCrypto.open(Snapshot.self, encrypted.ct, master: phoneShare,
                                        purpose: "snapshot", binding: encrypted.binding)
        precondition(plain.computer == "Private Mac")
        let watch = try await relay.request(Credential.self, "watch-access", method: "POST", credential: phone)
        #if !AISTATE_STAGING
        // Only the isolated local runner owns the relay statistics file.
        try await testUsage(relay, [desktop, phone, watch])
        #endif
        let watchInbox = try await relay.request(Relay.Inbox.self, "inbox", credential: watch)
        let watchEnvelope = watchInbox.messages[0]
        let readOnlyKey = SyncCrypto.key(phoneShare, purpose: "snapshot")
        let watchSnapshot = try SyncCrypto.openDerived(Snapshot.self, watchEnvelope.ct, key: readOnlyKey,
                                                      purpose: "snapshot", binding: watchEnvelope.binding)
        precondition(watchSnapshot.computer == "Private Mac")
        let modified = try? SyncCrypto.open(Snapshot.self, encrypted.ct, master: phoneShare,
                                            purpose: "snapshot", binding: encrypted.binding + "-wrong")
        precondition(modified == nil)
        // Exercise the same Apple WebSocket path across repeated state changes.
        var samples: [Double] = []
        for index in 1...30 {
            let id = UUID().uuidString
            let next = seq + Int64(index)
            let binding = "\(invite.pairing)|\(id)|\(next)"
            let seal = try SyncCrypto.seal(snapshot, master: desktopShare, purpose: "snapshot", binding: binding)
            let update = SendEnvelope(pair: invite.pairing, id: id, sequence: next, ct: seal,
                                      activity: nil, notice: nil, approvalNotices: [])
            let start = ContinuousClock.now
            _ = try await relay.request(Relay.Sent.self, "messages", method: "POST", credential: desktop,
                                        body: SyncCodec.encode(update))
            let bytes: Data
            switch try await socket.receive() {
            case .data(let data): bytes = data
            case .string(let text): bytes = Data(text.utf8)
            @unknown default: fatalError("Unexpected WebSocket frame")
            }
            let frame = try SyncCodec.decode(Relay.Inbox.self, bytes)
            precondition(frame.messages.first?.sequence == next)
            let elapsed = start.duration(to: .now).components
            samples.append(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
        }
        let p95 = samples.sorted()[28]
        print(String(format: "Relay POST-to-WebSocket P95 %.2f ms (n=%d)", p95, samples.count))
        precondition(p95 < 3000)
        let probe = LinkProbe(nonce: UUID().uuidString)
        let requestID = UUID().uuidString.lowercased()
        let check = LinkDiagnostic(pair: invite.pairing, id: requestID, ct: "")
        let request = try SyncCrypto.seal(probe, master: desktopShare, purpose: "diagnostic", binding: check.binding)
        _ = try await relay.request(Relay.ResultFlag.self, check.path, method: "POST", credential: desktop,
                                   body: SyncCodec.encode(["ct": request]))
        let testInbox = try await relay.request(Relay.Inbox.self, "inbox", credential: phone)
        let checkOnPhone = testInbox.diagnostics![0]
        let decoded = try SyncCrypto.open(LinkProbe.self, checkOnPhone.ct, master: phoneShare,
                                         purpose: "diagnostic", binding: checkOnPhone.binding)
        let ack = try SyncCrypto.seal(decoded, master: phoneShare, purpose: "diagnostic-reply", binding: check.binding)
        _ = try await relay.request(Relay.ResultFlag.self, check.path, method: "PUT", credential: phone,
                                   body: SyncCodec.encode(["ack": ack]))
        let receipt = try await relay.request(Relay.DiagnosticResult.self, check.path, credential: desktop)
        let verified = try SyncCrypto.open(LinkProbe.self, receipt.ack!, master: desktopShare,
                                          purpose: "diagnostic-reply", binding: check.binding)
        precondition(verified == probe)
        _ = try await relay.authenticate("peers/\(invite.pairing)", credential: phone)
        let unpaired = try await relay.request(Relay.Inbox.self, "inbox", credential: phone)
        precondition(unpaired.messages.isEmpty)
        print("Apple pairing, authenticated encryption, WebSocket delivery, diagnostic acknowledgement and unpairing passed")
    }

    private static func testOutbox(directory: URL) throws {
        let store = SyncOutboxFile(url: directory.appending(path: "outbox-under-test.json"))
        var queue = try store.read()
        var peer = SyncOutbox.Peer()
        let clock = SyncUI.now
        let focus = UUID().uuidString
        peer.append([
            SyncNotice(type: "approval", focus: focus),
            SyncNotice(type: "completed", focus: "another-session"),
            SyncNotice(type: "error", focus: "third-session")
        ], at: clock)
        queue.highWater = clock
        queue.peers["test-peer"] = peer
        try store.write(queue)
        let restarted = try store.read()
        precondition(restarted.highWater == clock)
        peer = restarted.peers["test-peer"]!
        let batch = peer.batch
        // A later closure supersedes an offline approval, while other events survive.
        peer.append([SyncNotice(type: "resolved", focus: focus)], at: clock + 300_000)
        precondition(peer.notices.map(\.type) == ["completed", "error", "resolved"])
        peer.acknowledge(sequence: clock, identifiers: Set(batch.compactMap(\.identifier)))
        precondition(peer.notices.map(\.type) == ["resolved"])
        peer.append([], at: clock + 300_000 + SyncOutbox.retention + 1)
        precondition(peer.notices.isEmpty)
        print("Desktop outbox reload, approval supersession, acknowledgement and retention passed")
    }

}
