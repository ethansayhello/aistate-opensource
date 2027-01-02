import AppKit
import CoreImage.CIFilterBuiltins
import CryptoKit
import SwiftUI

@MainActor
final class DesktopSync: ObservableObject {
    @Published private(set) var peers: [PairedDevice] = []
    @Published private(set) var invite: PairLink?
    @Published private(set) var code: String?
    @Published private(set) var phoneName: String?
    @Published private(set) var syncFailure: String?
    @Published private(set) var connected = false
    @Published private(set) var reconnecting = false
    var cloudStatus: String {
        if peers.isEmpty { return "尚未配对" }
        if let syncFailure { return syncFailure }
        if reconnecting { return tr("连接中断，正在重试") }
        return connected ? "云端同步正常" : "正在连接云端…"
    }
    @Published var error: String?
    private static let cloudAddress = Relay.defaultAddress
    @AppStorage("syncCompletionSeconds") var completionSeconds =
        (UserDefaults.standard.object(forKey: "syncCompletionMinutes") as? Int ?? 1) * 60
    @AppStorage("syncTaskNotices") var taskNotices = true
    @AppStorage("syncQuietHours") var quietHours = false
    @AppStorage("syncQuietStart") var quietStart = 22
    @AppStorage("syncQuietEnd") var quietEnd = 8
    @AppStorage("syncReminderMinutes") var reminderMinutes = 5
    @Published private var mutedTools = Set(UserDefaults.standard.stringArray(forKey: "syncMutedTools") ?? [])

    private var streamWorker: Task<Void, Never>?
    private var connection: URLSessionWebSocketTask?

    private func connectDesktop() {
        guard streamWorker == nil, peers.contains(where: { $0.relay.absoluteString == Self.cloudAddress }) else { return }
        do {
            let relay = try Relay(Self.cloudAddress)
            streamWorker = Task {
                var delay = 1
                while !Task.isCancelled {
                    do {
                        let identity = try await relay.credential(platform: "mac")
                        try Task.checkCancellation()
                        let slot = "desktop-key:" + identity.device
                        let secret: Data
                        if let saved = try SyncVault.read(Data.self, key: slot) {
                            secret = saved
                        } else {
                            secret = try SyncCrypto.random(32)
                            try SyncVault.write(secret, key: slot)
                        }
                        let socket = try relay.socket(credential: identity, since: [:], desktop: true)
                        connection = socket
                        defer { socket.cancel(with: .goingAway, reason: nil) }
                        socket.resume()
                        var sequence = try await receiveSequence(socket)
                        try Task.checkCancellation()
                        delay = 1
                        reconnecting = false
                        connected = true
                        var sent: [SyncedSession]?
                        var sentTools: [ToolSummary]?
                        var refreshed = Date.distantPast
                        var ping = Date()
                        while !Task.isCancelled {
                            guard socket.state == .running else { throw URLError(.networkConnectionLost) }
                            if hasDashboard {
                                let sessions = syncedSessions(for: identity.device, previous: sent ?? [])
                                if sessions != sent || sentTools != toolSummaries || Date().timeIntervalSince(refreshed) >= 900 {
                                    let snapshot = Snapshot(version: 1, computer: Host.current().localizedName ?? "Mac",
                                                            sentAt: SyncUI.now, sessions: sessions)
                                    guard sequence < Int64.max else { throw URLError(.badServerResponse) }
                                    sequence = max(sequence + 1, snapshot.sentAt)
                                    let ct = try SyncCrypto.seal(snapshot, master: SymmetricKey(data: secret),
                                        purpose: "desktop", binding: "\(identity.device)|\(sequence)")
                                    let latest = sessions.max { $0.updated < $1.updated }
                                    let tools = toolSummaries
                                    let frame = DesktopFrame(tasks: sessions.map(AdminTask.init), tools: tools, sequence: sequence, ct: ct, phase: latest?.relayPhase ?? "idle",
                                        running: sessions.filter { $0.state == "running" }.count)
                                    try await socket.send(.data(SyncCodec.encode(frame)))
                                    guard try await receiveSequence(socket) == sequence else {
                                        throw SyncError(message: tr("同步回执序号不匹配"))
                                    }
                                    try Task.checkCancellation()
                                    sent = sessions
                                    sentTools = tools
                                    refreshed = Date()
                                }
                            }
                            if Date().timeIntervalSince(ping) >= 15 {
                                let watchdog = Task {
                                    try await Task.sleep(for: .seconds(15))
                                    socket.cancel(with: .goingAway, reason: nil)
                                }
                                socket.sendPing { error in
                                    watchdog.cancel()
                                    if error != nil { socket.cancel(with: .goingAway, reason: nil) }
                                }
                                ping = Date()
                            }
                            try await Task.sleep(for: .milliseconds(500))
                        }
                    } catch {
                        guard !Task.isCancelled else { return }
                        connected = false
                        reconnecting = true
                        try? await Task.sleep(for: .seconds(delay))
                        delay = min(60, delay * 2)
                    }
                }
            }
        } catch { self.error = error.localizedDescription }
    }

    private struct ToolSummary: Encodable, Equatable {
        let tool: String
        let group: String
        let phase: String
        let running: Int
        let updated: Int64?
    }
    private var toolSummaries: [ToolSummary] = []

    private struct DesktopFrame: Encodable {
        let tasks: [AdminTask]
        let tools: [ToolSummary]
        let sequence: Int64
        let ct: String
        let phase: String
        let running: Int
    }

    private func receiveSequence(_ socket: URLSessionWebSocketTask) async throws -> Int64 {
        let timeout = Task {
            try await Task.sleep(for: .seconds(20))
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { timeout.cancel() }
        guard case .string(let text) = try await socket.receive() else { throw URLError(.badServerResponse) }
        return try SyncCodec.decode(Relay.Sent.self, Data(text.utf8)).sequence
    }

    private func stopStream() {
        streamWorker?.cancel()
        streamWorker = nil
        connected = false
        reconnecting = false
        connection?.cancel(with: .goingAway, reason: nil)
        connection = nil
    }

    private var pairingTask: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var publishSignal: AsyncStream<Void>.Continuation?
    private var retryTimer: Task<Void, Never>?
    private var identity: Credential?
    private var shared: SymmetricKey?
    private var phoneId: String?
    private var latest: [TaskSession] = []
    private var completedHistory: [TaskSession] = []
    private var hiddenBackgroundIDs: [[String]] = []
    private var staleAfterMinutes = 30
    private var hasDashboard = false
    private let spool = SyncOutboxFile.standard
    private var outbox = SyncOutbox()
    private var outboxAvailable = false
    private var observed: [String: Snapshot] = [:]
    private var history: [Array<String>: [SessionUpdate]] = [:]
    private var turnStarts: [[String]: Int64] = [:]
    private var checked = Date.distantPast

    func start() {
        UserDefaults.standard.removeObject(forKey: "desktopStream")
        UserDefaults.standard.removeObject(forKey: "relayAddress")
        do {
            peers = try SyncVault.read([PairedDevice].self, key: "desktop-pairs") ?? []
            outbox = try spool.read()
            outboxAvailable = true
            connectDesktop()
        }
        catch { self.error = error.localizedDescription }
        #if AISTATE_STAGING
        if let folder = ProcessInfo.processInfo.environment["AISTATE_SIM_PAIR_DIR"], peers.isEmpty {
            Task { await pairSimulator(in: URL(fileURLWithPath: folder, isDirectory: true)) }
        }
        #endif
        // One writer per outbox. A change during an upload schedules one more pass.
        let (signals, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        publishSignal = signal
        worker = Task { [weak self] in
            for await _ in signals {
                guard let self, !Task.isCancelled else { return }
                await publish()
            }
        }
        retryTimer = Task {
            while !Task.isCancelled {
                signal.yield(())
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func stop() {
        stopStream()
        retryTimer?.cancel()
        publishSignal?.finish()
        publishSignal = nil
        worker?.cancel()
        pairingTask?.cancel()
    }

    func update(_ sessions: [TaskSession], tools: [ToolInstance], visible: [TaskSession], staleAfterMinutes: Int,
                showCodexBackground: Bool) {
        hasDashboard = true
        hiddenBackgroundIDs = showCodexBackground ? [] : sessions.filter(\.isCodexBackground).map(\.id)
        latest = visible
        let current = Set(visible.prefix(40).map(\.id))
        let cutoff = SyncUI.now - Int64(CompletionWindow.maximum) * 60_000
        completedHistory = sessions.filter {
            $0.state == .completed && $0.statusTimeMs > cutoff && !current.contains($0.id) &&
                (showCodexBackground || !$0.isCodexBackground)
        }.sorted { $0.statusTimeMs > $1.statusTimeMs }
        // Only bounded operational metadata goes outside the encrypted snapshot.
        toolSummaries = tools.prefix(40).map { instance in
            let tasks = visible.filter { $0.instanceId == instance.id }
            return ToolSummary(tool: instance.tool, group: instance.enabled ? instance.group.rawValue : "disabled",
                               phase: tasks.first.map { $0.state == .interrupted ? "idle" : $0.state.rawValue } ?? "idle",
                               running: tasks.filter { $0.state.rawValue == "running" }.count,
                               updated: tasks.map(\.lastEventAtMs).max())
        }
        self.staleAfterMinutes = staleAfterMinutes
        // Preserve history even when a session leaves the visible list.
        let active = Set(sessions.map(\.id))
        history = history.filter { active.contains($0.key) }
        turnStarts = turnStarts.filter { active.contains($0.key) }
        for session in sessions {
            if let start = session.turnStartedAtMs { turnStarts[session.id] = start }
            let event = SessionUpdate(at: session.lastEventAtMs, state: session.state.rawValue, tool: session.lastTool)
            if history[session.id]?.last != event {
                history[session.id] = Array((history[session.id, default: []] + [event]).suffix(8))
            }
        }
        let before = outbox.highWater
        for peer in peers {
            do { try stageSnapshot(for: peer) }
            catch { self.error = error.localizedDescription }
        }
        if outbox.highWater != before { publishSignal?.yield(()) }
    }

    #if AISTATE_STAGING
    // Local simulator driver returns the independently derived verification code.
    private func pairSimulator(in folder: URL) async {
        beginPairing()
        var sent: String?
        for _ in 0..<120 {
            try? await Task.sleep(for: .seconds(1))
            if let invite, sent == nil {
                sent = invite.id
                do { try invite.url.absoluteString.write(to: folder.appending(path: "invite"), atomically: true, encoding: .utf8) }
                catch { cancelPairing(); return }
            }
            guard let sent else { continue }
            guard invite?.id == sent else { return }
            if let code, let answer = try? String(contentsOf: folder.appending(path: "answer"), encoding: .utf8) {
                if answer == code { confirm() } else { cancelPairing() }
                return
            }
        }
        if let sent, invite?.id == sent { cancelPairing() }
    }
    #endif

    func beginPairing() {
        cancelPairing()
        error = nil
        pairingTask = Task {
            do {
                let relay = try Relay(Self.cloudAddress)
                let identity = try await relay.credential(platform: "mac")
                let draft = try await relay.request(Relay.Invite.self, "pairings", method: "POST", credential: identity)
                let privateKey = P256.KeyAgreement.PrivateKey()
                let link = PairLink(relay: relay, id: draft.pairing, key: privateKey.publicKey.x963Representation,
                                    secret: try SyncCrypto.random(32))
                try Task.checkCancellation()
                self.identity = identity
                invite = link
                while SyncUI.now < draft.expiry {
                    let joined = try await relay.request(Relay.JoinStatus.self, "pairings/\(link.id)", credential: identity)
                    try Task.checkCancellation()
                    if let phone = joined.phone, let pub = joined.publicKey.flatMap({ Data(base64Encoded: $0) }),
                       let proof = joined.proof {
                        let shared = try link.derive(using: privateKey, peer: pub)
                        let payload = try SyncCrypto.open(PairProof.self, proof, master: shared, purpose: "join",
                                                          binding: "\(link.id)|\(phone)")
                        guard payload.device == phone else { throw SyncError(message: tr("配对设备标识不匹配")) }
                        self.shared = shared
                        phoneId = phone
                        phoneName = payload.name
                        code = link.verificationCode(key: shared)
                        return
                    }
                    try await Task.sleep(for: .seconds(1))
                }
                throw SyncError(message: tr("二维码已过期，请重新生成。"))
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
                cancelPairing()
            }
        }
    }

    func confirm() {
        guard let invite, let shared, let identity, let phoneId else { return }
        pairingTask = Task {
            do {
                let device = PairedDevice(id: invite.id, relay: invite.relay.url,
                    keyData: shared.withUnsafeBytes { Data($0) }, name: phoneName ?? "iPhone")
                let payload = PairProof(device: phoneId, name: Host.current().localizedName ?? "Mac")
                let confirmation = try SyncCrypto.seal(payload, master: shared, purpose: "confirm",
                                                        binding: "\(invite.id)|\(phoneId)")
                let prepared = peers.filter { $0.id != device.id } + [device]
                try SyncVault.write(prepared, key: "desktop-pairs")
                _ = try await invite.relay.request(Relay.ResultFlag.self, "pairings/\(invite.id)/confirm",
                    method: "POST", credential: identity, body: SyncCodec.encode(["confirmation": confirmation]))
                peers = prepared
                connectDesktop()
                checked = .distantPast
                cancelPairing()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func cancelPairing() {
        pairingTask?.cancel()
        pairingTask = nil
        invite = nil
        code = nil
        shared = nil
        phoneName = nil
        phoneId = nil
    }

    func remove(_ peer: PairedDevice) {
        Task {
            do {
                let relay = try Relay(peer.relay.absoluteString)
                let identity = try await relay.credential(platform: "mac")
                _ = try await relay.authenticate("peers/\(peer.id)", credential: identity)
                try replacePeers(peers.filter { $0.id != peer.id })
            } catch { self.error = error.localizedDescription }
        }
    }

    private func replacePeers(_ list: [PairedDevice]) throws {
        try SyncVault.write(list, key: "desktop-pairs")
        peers = list
        if !list.contains(where: { $0.relay.absoluteString == Self.cloudAddress }) { stopStream() }
        let ids = Set(list.map(\.id))
        observed = observed.filter { ids.contains($0.key) }
        var next = outbox
        next.peers = next.peers.filter { ids.contains($0.key) }
        try persist(next)
    }

    private func publish() async {
        guard !peers.isEmpty else { syncFailure = nil; return }
        guard hasDashboard else { return }
        var failed = 0
        if Date().timeIntervalSince(checked) > 30 {
            checked = .now
            for address in Set(peers.map(\.relay)) {
                do {
                    let relay = try Relay(address.absoluteString)
                    let credential = try await relay.credential(platform: "mac")
                    let allowed = try await relay.request(Relay.Peers.self, "peers", credential: credential)
                    let active = peers.filter { $0.relay != address || allowed.pairs.contains($0.id) }
                    if active.count != peers.count { try replacePeers(active) }
                } catch is CancellationError { return }
                catch { continue }
            }
        }
        for peer in peers {
            do {
                try Task.checkCancellation()
                try await sendSnapshot(to: peer)
            } catch is CancellationError { return }
            catch { failed += 1 }
        }
        syncFailure = failed > 0 ? (Language.english ? "Devices disconnected: \(failed). Retrying…" : "\(failed) 台设备同步中断，正在重试") : nil
    }

    func notifies(_ tool: ToolInstance) -> Bool { !mutedTools.contains(tool.id) }

    func setNotifies(_ flag: Bool, tool: ToolInstance) {
        if flag { mutedTools.remove(tool.id) } else { mutedTools.insert(tool.id) }
        UserDefaults.standard.set(mutedTools.sorted(), forKey: "syncMutedTools")
    }

    func diagnosePhone(_ peer: PairedDevice, didSend: () -> Void) async throws {
        let relay = try Relay(peer.relay.absoluteString)
        let credential = try await relay.credential(platform: "mac")
        let id = UUID().uuidString.lowercased()
        let probe = LinkProbe(nonce: try SyncCrypto.random(32).base64EncodedString())
        let binding = "\(peer.id)|\(id)"
        let ct = try SyncCrypto.seal(probe, master: peer.key, purpose: "diagnostic", binding: binding)
        let endpoint = LinkDiagnostic(pair: peer.id, id: id, ct: ct)
        _ = try await relay.request(Relay.ResultFlag.self, endpoint.path, method: "POST",
                                    credential: credential, body: SyncCodec.encode(["ct": ct]))
        didSend()
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(25)
        while clock.now < deadline {
            let response = try await relay.request(Relay.DiagnosticResult.self, endpoint.path, credential: credential)
            if let ack = response.ack {
                let decoded = try SyncCrypto.open(LinkProbe.self, ack, master: peer.key,
                    purpose: "diagnostic-reply", binding: binding)
                guard decoded == probe else { throw SyncError(message: tr("iPhone 的测试回执与本次探测不一致")) }
                return
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw SyncError(message: tr("25 秒内未收到 iPhone 回执。请在 iPhone 前台打开 AIState 后重试。"))
    }

    private func persist(_ next: SyncOutbox) throws {
        guard outboxAvailable else { throw SyncError(message: tr("无法读取本地同步队列")) }
        try spool.write(next)
        outbox = next
    }

    private func syncedSessions(for id: String, previous: [SyncedSession]) -> [SyncedSession] {
        Array(latest.prefix(40)).map { session in
            SyncedSession(id: SyncCrypto.opaque([id] + session.id),
                instance: SyncCrypto.opaque([id, session.instanceId]), tool: session.toolName,
                project: session.displayTitle, state: session.state.rawValue,
                started: session.turnStartedAtMs ?? session.completedDurationMs.map { session.statusTimeMs - $0 }
                    ?? turnStarts[session.id] ?? previous.first(where: {
                    $0.id == SyncCrypto.opaque([id] + session.id) && $0.state == session.state.rawValue
                })?.started,
                updated: session.statusTimeMs, calls: session.toolCalls, lastTool: session.lastTool,
                approval: session.approval.map {
                    SyncedApproval(since: $0.sinceMs, action: $0.action, summary: $0.summary, reason: $0.reason,
                                   files: $0.files, count: $0.fileCount, destructive: $0.destructive)
                }, timeline: history[session.id] ?? [],
                staleAfterMinutes: session.state == .stale ? staleAfterMinutes : nil)
        }
    }

    private func stageSnapshot(for peer: PairedDevice) throws {
        var local = outbox.peers[peer.id] ?? SyncOutbox.Peer()
        let hidden = Set(hiddenBackgroundIDs.map { SyncCrypto.opaque([peer.id] + $0) })
        let previous = observed[peer.id] ?? local.latest.flatMap { envelope in
            try? SyncCrypto.open(Snapshot.self, envelope.ct, master: peer.key, purpose: "snapshot", binding: envelope.binding)
        }
        var sessions = syncedSessions(for: peer.id, previous: previous?.sessions ?? [])
        let previewKey = SyncCrypto.key(peer.key, purpose: "watch")
        var allowance = 48_000
        for index in sessions.indices {
            guard let preview = latest[index].preview else { continue }
            let old = previous?.sessions.first { $0.id == sessions[index].id }
            sessions[index].setPreview(preview, key: previewKey, previous: old)
            let bytes = sessions[index].sealedPreview?.utf8.count ?? 0
            if bytes <= allowance { allowance -= bytes } else { sessions[index].sealedPreview = nil }
        }
        var snapshot = Snapshot(version: 1, computer: Host.current().localizedName ?? "Mac",
                                sentAt: SyncUI.now, sessions: sessions)
        // Reserve space for live updates and notices. Historical rows participate
        // only in the encrypted phone snapshot, never in the activity or alerts.
        if !completedHistory.isEmpty {
            var budget = min(96_000, 154_000 - (try SyncCodec.encode(snapshot)).count)
            var archive = [SyncedSession]()
            let old = (previous?.sessions ?? []) + (previous?.completedHistory ?? [])
            for source in completedHistory {
                let id = SyncCrypto.opaque([peer.id] + source.id)
                var item = SyncedSession(id: id, instance: SyncCrypto.opaque([peer.id, source.instanceId]),
                    tool: source.toolName, project: source.displayTitle, state: "completed",
                    started: source.turnStartedAtMs, updated: source.statusTimeMs, calls: source.toolCalls,
                    lastTool: source.lastTool, approval: nil, timeline: [])
                if let preview = source.preview {
                    item.setPreview(preview, key: previewKey, previous: old.first { $0.id == id })
                }
                let size = try SyncCodec.encode(item).count + 1
                guard size <= budget else { break }
                budget -= size
                archive.append(item)
            }
            if !archive.isEmpty { snapshot.completedHistory = archive }
        }
        let previousSessions = previous?.sessions ?? []
        let queued = local.notices.count
        local.notices.removeAll { $0.type != "resolved" && hidden.contains($0.focus) }
        let same = previousSessions == sessions && previous?.completedHistory == snapshot.completedHistory
            && previous?.computer == snapshot.computer && queued == local.notices.count
        let refreshDue = previous.map { SyncUI.now - $0.sentAt > 15 * 60_000 } ?? true
        let muted = Set(latest.filter { mutedTools.contains($0.instanceId) }
            .map { SyncCrypto.opaque([peer.id] + $0.id) })
        let approvals = notices(for: peer, muted: muted, sessions: sessions, previous: previousSessions,
                                reminders: local.reminders)
        let events = local.taskEvents(sessions, previous: previousSessions, muted: muted,
                                      enabled: taskNotices && !isQuiet && previous != nil,
                                      minimumMs: Int64(completionSeconds) * 1000)
        let requiresSequence = local.latest.map { $0.sequence <= local.acknowledged && !local.notices.isEmpty } ?? true
        if same && !refreshDue && approvals.isEmpty && events.isEmpty && !requiresSequence { return }
        // Capture the source before queuing. The session may be gone when a retry is delivered.
        var tools = [String: NoticeTool]()
        for (item, source) in zip(sessions, latest) {
            tools[item.id] = NoticeTool(source: source.source ?? item.tool)
        }
        let pending = (approvals + events).map { notice in
            var result = notice
            if let count = notice.groupCount, notice.type == "approval" {
                let sources = sessions.filter { $0.approval != nil && !muted.contains($0.id) }.compactMap { tools[$0.id] }
                result.tool = sources.count == count && Set(sources).count == 1 ? sources.first : nil
            } else if !["resolved", "reply_resolved"].contains(notice.type) {
                result.tool = tools[notice.focus]
            }
            return result
        }
        local.append(pending, at: snapshot.sentAt)
        var next = outbox
        let sequence = max(SyncUI.now, outbox.highWater + 1)
        next.highWater = sequence
        let message = UUID().uuidString.lowercased()
        let binding = "\(peer.id)|\(message)|\(sequence)"
        let sealed = try SyncCrypto.seal(snapshot, master: peer.key, purpose: "snapshot", binding: binding)
        let live = sessions.filter(\.isLive)
        let important = SyncedSession.activityFocus(in: sessions)
        let focus = important?.id ?? SyncCrypto.opaque(peer.id + "|idle")
        let names = Dictionary(uniqueKeysWithValues: zip(sessions, latest).compactMap { item, source -> (String, String)? in
            guard let name = source.sessionTitle, name != source.project else { return nil }
            return (item.id, name)
        })
        let detail = try important.map { session in
            let query = session.preview(key: previewKey)?.query.excerpt(210)
            var content = ActivityDetail(query: query, tool: session.tool, project: session.project?.excerpt(live.count > 1 ? 96 : 250),
                                         action: session.approval?.action?.excerpt(100))
            content.taskName = names[session.id]?.excerpt(96)
            func seal() throws -> String {
                try SyncCrypto.seal(content, master: peer.key, purpose: "activity", binding: "\(peer.id)|\(focus)")
            }
            if live.count > 1 {
                content.more = max(0, live.count - 2)
                for size in [96, 48, 24] {
                    content.rows = live.prefix(2).map { item in
                        let title = item.preview(key: previewKey)?.query ?? names[item.id] ?? item.tool
                        return ActivityDetail.Row(title: title.excerpt(size), tool: item.tool.excerpt(20), phase: item.state,
                                                  taskName: names[item.id]?.excerpt(size), started: item.started)
                    }
                    content.query = query?.excerpt(size)
                    content.taskName = names[session.id]?.excerpt(size)
                    let encrypted = try seal()
                    if encrypted.count <= 1200 { return encrypted }
                }
                content.rows = nil
                content.more = nil
            }
            let encrypted = try seal()
            if encrypted.count <= 1200 { return encrypted }
            // Preserve the headings if JSON escaping pushes the payload over budget.
            content = ActivityDetail(taskName: names[session.id]?.excerpt(48), query: query?.excerpt(72),
                                     tool: session.tool.excerpt(20), project: session.project?.excerpt(48),
                                     action: session.approval?.action?.excerpt(32))
            return try seal()
        }
        let active = !live.isEmpty
        let activity = ActivityState(phase: important?.relayPhase ?? "idle", focus: focus,
            running: sessions.count(where: { $0.state == "running" }),
            approvals: sessions.count(where: { $0.approval != nil }),
            started: important?.started, calls: important?.calls ?? 0,
            detail: detail.flatMap { $0.count <= 1200 ? $0 : nil },
            finished: active ? nil : important?.updated)
        local.latest = Envelope(pair: peer.id, id: message, sequence: sequence, ct: sealed, activity: activity)
        next.peers[peer.id] = local
        try persist(next)
        observed[peer.id] = snapshot
    }

    private func sendSnapshot(to peer: PairedDevice) async throws {
        try stageSnapshot(for: peer)
        guard let local = outbox.peers[peer.id], let latest = local.latest,
              latest.sequence > local.acknowledged else { return }
        let batch = local.batch.filter { SyncUI.now - ($0.createdAt ?? 0) < SyncOutbox.retention }
        let approvals = batch.filter { $0.type == "approval" || $0.type == "resolved" }
        // The same turn can fan out to multiple phones. Never expose its local IDs.
        let tasks = zip(observed[peer.id]?.sessions ?? [], self.latest).map { synced, source in
            var task = AdminTask(synced)
            if let start = synced.started, synced.id == SyncCrypto.opaque([peer.id] + source.id) {
                task.run = SyncCrypto.opaque(["run"] + source.id + [String(start)])
            }
            return task
        }
        let message = SendEnvelope(tasks: tasks,
            pair: peer.id, id: latest.id, sequence: latest.sequence, ct: latest.ct,
            activity: latest.activity, notice: nil, approvalNotices: approvals,
            taskNotices: batch.filter { $0.type != "approval" && $0.type != "resolved" })
        let relay = try Relay(peer.relay.absoluteString)
        let credential = try await relay.credential(platform: "mac")
        let result = try await relay.request(Relay.Sent.self, "messages", method: "POST", credential: credential,
                                              body: SyncCodec.encode(message))
        guard var current = outbox.peers[peer.id] else { return }
        // The bridge can stage a newer snapshot while HTTPS is in flight.
        let accepted = result.sequence == message.sequence ? Set(batch.compactMap(\.identifier)) : []
        current.acknowledge(sequence: result.sequence, identifiers: accepted)
        current.notices.removeAll { SyncUI.now - ($0.createdAt ?? 0) >= SyncOutbox.retention }
        var next = outbox
        next.highWater = max(next.highWater, result.sequence)
        next.peers[peer.id] = current
        try persist(next)
    }

    private func notices(for peer: PairedDevice, muted: Set<String>, sessions: [SyncedSession],
                         previous: [SyncedSession], reminders: [String: Int64]) -> [SyncNotice] {
        let current = sessions.filter { $0.approval != nil && !muted.contains($0.id) }
        let old = previous.filter { $0.approval != nil && !muted.contains($0.id) }
        let byID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        let group = SyncCrypto.opaque(peer.id + "|approval-group")
        let grouped = current.count > 3
        let wasGrouped = old.count > 3 || reminders[group] != nil
        var removed = old.filter { byID[$0.id] == nil }.map { SyncNotice(type: "resolved", focus: $0.id) }
        if !grouped && wasGrouped { removed.append(SyncNotice(type: "resolved", focus: group, groupCount: old.count)) }
        if grouped && !wasGrouped {
            removed += old.filter { byID[$0.id] != nil }.map { SyncNotice(type: "resolved", focus: $0.id) }
        }
        guard !isQuiet else { return removed }
        let interval = Int64(reminderMinutes) * 60_000
        if grouped {
            if old.count != current.count || SyncUI.now - (reminders[group] ?? 0) >= interval {
                return removed + [SyncNotice(type: "approval", focus: group, groupCount: current.count)]
            }
            return removed
        }
        let approvals = current.filter { session in
            let former = old.first { $0.id == session.id }?.approval
            return session.approval != former || wasGrouped
                || SyncUI.now - (reminders[session.id] ?? 0) >= interval
        }
        let watchKey = SyncCrypto.key(peer.key, purpose: "watch")
        return removed + approvals.compactMap { session in
            guard let approval = session.approval else { return nil }
            let preview = WatchApprovalPreview(tool: session.tool, project: session.project, approval: approval)
            let encrypted = try? SyncCrypto.seal(preview, master: watchKey, purpose: "notice",
                                                  binding: "\(peer.id)|\(session.id)")
            return SyncNotice(type: "approval", focus: session.id, encryptedPreview: encrypted)
        }
    }

    private var isQuiet: Bool {
        let hour = Calendar.current.component(.hour, from: .now)
        guard quietHours else { return false }
        if quietStart < quietEnd { return (quietStart..<quietEnd).contains(hour) }
        return hour >= quietStart || hour < quietEnd
    }
}

private extension SyncCrypto {
    static func opaque(_ fields: [String]) -> String {
        opaque(fields.map { "\($0.utf8.count):\($0)" }.joined())
    }
}

struct DesktopDevicesView: View {
    @ObservedObject var sync: DesktopSync
    let tools: [ToolInstance]
    @State private var removing: PairedDevice?

    var body: some View {
        Section(tr("设备管理")) {
            HStack {
                let healthy = sync.connected && sync.syncFailure == nil
                Label(tr(sync.cloudStatus), systemImage: healthy ? "checkmark.icloud.fill" : "icloud")
                    .foregroundStyle(healthy ? Color.green : Color.secondary)
                Spacer()
                if sync.invite == nil {
                    Button { sync.beginPairing() } label: {
                        Label(tr("添加设备"), systemImage: "qrcode")
                    }.buttonStyle(.borderedProminent)
                }
            }
            if let link = sync.invite {
                HStack(alignment: .top) {
                    QRImage(code: link.url.absoluteString)
                        .frame(width: 150, height: 150)
                        .accessibilityLabel(tr("iPhone 配对二维码"))
                    VStack(alignment: .leading, spacing: 8) {
                        Text(tr("在 iPhone 的 AIState 中选择「配对电脑」并扫码"))
                        Button(tr("复制配对链接")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(link.url.absoluteString, forType: .string) }
                        if let code = sync.code {
                            Text(code).font(.title.monospacedDigit())
                            Text((Language.english ? "Continue if the code matches the one on \(sync.phoneName ?? "iPhone")." : "和 \(sync.phoneName ?? "iPhone") 上的数字一致时继续。"))
                            Button(tr("数字一致，确认配对")) { sync.confirm() }.buttonStyle(.borderedProminent)
                        }
                        Button(tr("取消配对")) { sync.cancelPairing() }
                    }
                }
            }
            ForEach(sync.peers) { peer in
                HStack {
                    Label(peer.name, systemImage: "iphone")
                    Spacer()
                    Button(tr("解绑…")) { removing = peer }.accessibilityLabel(tr("解绑 ") + peer.name)
                }
            }
            if let error = sync.error { Text(error).foregroundStyle(.red) }
        }
        .confirmationDialog(tr("解绑此设备？"), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { peer in
            Button(tr("解绑"), role: .destructive) { sync.remove(peer) }
        } message: { peer in
            Text((Language.english ? "\(peer.name) and its paired Apple Watch will stop receiving tasks from this Mac." : "解绑后，\(peer.name) 和与它配对的 Apple Watch 将停止接收这台 Mac 的任务。"))
        }
        Section(tr("手机与手表提醒")) {
            Toggle(tr("完成、出错和等待回复时通知"), isOn: $sync.taskNotices)
            Toggle(tr("免打扰时段"), isOn: $sync.quietHours)
            if sync.quietHours {
                Picker(tr("开始时间"), selection: $sync.quietStart) {
                    ForEach(0..<24) { hour in Text(String(format: "%02d:00", hour)).tag(hour) }
                }
                Picker(tr("结束时间"), selection: $sync.quietEnd) {
                    ForEach(0..<24) { hour in Text(String(format: "%02d:00", hour)).tag(hour) }
                }
            }
            Stepper((Language.english ? "Repeat approval alerts every \(sync.reminderMinutes) min" : "每 \(sync.reminderMinutes) 分钟再次提醒待确认"),
                    value: $sync.reminderMinutes, in: 1...30)
            Stepper((Language.english ? "Notify on completion after at least \(sync.completionSeconds) seconds" : "至少运行 \(sync.completionSeconds) 秒才通知完成"),
                    value: $sync.completionSeconds, in: 0...1800, step: 5)
            ForEach(tools) { tool in
                Toggle((Language.english ? "\(tool.name) notifications" : "\(tool.name) 的通知"), isOn: Binding(
                    get: { sync.notifies(tool) }, set: { sync.setNotifies($0, tool: tool) }
                ))
            }
        }
    }
}

private struct QRImage: View {
    let code: String
    private var image: CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(code.utf8)
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }

    var body: some View {
        if let image {
            Image(decorative: image, scale: 1).resizable().interpolation(.none)
                .scaledToFit().padding(8).background(.white)
        }
    }
}
