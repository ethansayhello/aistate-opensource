import ActivityKit
import CryptoKit
import OSLog
import SwiftUI
import UIKit
import UserNotifications
import WatchConnectivity
import WidgetKit

// The App Store export re-signs the development archive for production APNs.
private struct PhonePushToken: Encodable {
    let kind: String
    let token: String
    let environment = Bundle.main.object(forInfoDictionaryKey: "AIStatePushEnvironment") as? String == "production"
        ? "production" : "sandbox"
}

@MainActor
final class PhoneModel: NSObject, ObservableObject, WCSessionDelegate {
    static let shared = PhoneModel()
    private let watchLog = Logger(subsystem: "com.aistate.sync", category: "WatchConnectivity")
    private let usage = ForegroundUsage()
    @Published private(set) var pairs: [PairedDevice] = [] {
        didSet { usage.configure(pairs, platform: "iphone") }
    }
    @Published private(set) var snapshots: [String: Received] = [:] {
        didSet { refreshVisibility() }
    }
    @Published var completionMinutes = CompletionWindow.normalized(UserDefaults.standard.integer(forKey: "completionMinutes")) {
        didSet {
            UserDefaults.standard.set(completionMinutes, forKey: "completionMinutes")
            refreshVisibility()
        }
    }
    private let visibilityTimer = VisibilityTimer()
    @Published private(set) var visibleSessions: [String: [SyncedSession]] = [:]

    private func refreshVisibility() {
        let now = SyncUI.now
        let minutes = completionMinutes
        visibleSessions = snapshots.mapValues { $0.snapshot.phoneSessions(at: now, minutes: minutes) }
        let deadlines = visibleSessions.values.flatMap { $0.compactMap { $0.phoneDeadline(minutes: minutes) } }
        visibilityTimer.schedule(deadlines, at: now) { [weak self] in
            self?.refreshVisibility()
        }
    }
    @Published private(set) var status = "尚未配对"
    @Published var code: String?
    @Published var pairing = false
    @Published var error: String?
    @Published private(set) var notificationAuthorization: UNAuthorizationStatus?
    @Published private(set) var requestingNotifications = false
    @Published var notificationError: String?
    @Published var destination: [String]?
    @Published var showApprovals = false
    @Published var notificationPreferences: NotificationPreferences =
        (try? SyncCodec.decode(NotificationPreferences.self,
            UserDefaults.standard.data(forKey: "notificationPreferences") ?? Data())) ?? NotificationPreferences()
    @Published var showPreviews = CompanionStore.showPreviews {
        didSet {
            CompanionStore.showPreviews = showPreviews
            publishWatchState()
            refreshActivityPrivacy()
        }
    }

    func preview(_ session: SyncedSession) -> TurnPreview? {
        guard showPreviews, let peer = pairs.first(where: { pair in
            visibleSessions[pair.id]?.contains(where: { $0.id == session.id }) == true
        }) else { return nil }
        return session.preview(key: SyncCrypto.key(peer.key, purpose: "watch"))
    }

    private func publishActivityAccess() {
        do { try ActivityAccess.publish(pairs) }
        catch { watchLog.error("Activity access update failed") }
    }

    private func refreshActivityPrivacy() {
        usage.configure(pairs, platform: "iphone")
        publishActivityAccess()
        WidgetCenter.shared.reloadAllTimelines()
        Task {
            for item in Activity<AIStateActivityAttributes>.activities {
                await item.update(item.content)
            }
        }
    }

    @Published var hideProject = CompanionStore.hideProject {
        didSet { CompanionStore.hideProject = hideProject; refreshActivityPrivacy() }
    }

    struct Received: Codable, Sendable {
        let sequence: Int64
        let snapshot: Snapshot
        let activity: ActivityState?
    }

    struct NotificationPreferences: Codable, Sendable {
        var language: String?
        var sound: Bool?
        var silenced: [String] = []
        var quiet = false
        var start = 22
        var end = 8
        var offset = TimeZone.current.secondsFromGMT() / 60
    }

    private struct PendingPair: Codable {
        let id: String
        let url: URL
        let identity: Credential
        let key: Data
        let join: RelayJoin
        let expires: Int64

        struct RelayJoin: Codable { let publicKey: String; let proof: String }
    }

    private var syncTask: Task<Void, Never>?
    private var pairingTask: Task<Void, Never>?
    private var watchAccessRequest: Task<Void, Never>?
    private var watchAccess: [WatchRelayAccess] = []
    private var pushWork: Task<Void, Never>?
    private var activityWork: Task<Void, Never>?
    private var trackedActivities: [String: Task<Void, Never>] = [:]
    private var pendingDiagnostics = Set<String>()
    private var tokens: [String: Data] = [:]
    private var active = false
    private var activatingWatch = false

    private override init() {
        super.init()
        do { pairs = try SyncVault.read([PairedDevice].self, key: "phone-pairs") ?? [] }
        catch { self.error = error.localizedDescription }
        publishActivityAccess()
        if let data = try? Data(contentsOf: cacheFile),
           let saved = try? SyncCodec.decode([String: Received].self, data) {
            let now = SyncUI.now
            for pair in pairs {
                guard let value = saved[pair.id] else { continue }
                let old = value.snapshot
                if now - old.sentAt <= 86_400_000 {
                    snapshots[pair.id] = value
                } else {
                    // Never revive old live tasks or activities when restoring a longer history.
                    let history = old.phoneSessions(at: now, minutes: CompletionWindow.maximum)
                        .filter { $0.state == "completed" }
                    guard !history.isEmpty else { continue }
                    let snapshot = Snapshot(version: old.version, computer: old.computer,
                        sentAt: old.sentAt, sessions: [], completedHistory: history)
                    snapshots[pair.id] = Received(sequence: value.sequence, snapshot: snapshot, activity: nil)
                }
            }
        }
        // The notification carries no data. Revalidate the shared inbox if iOS
        // still gives the companion execution time, otherwise read it on resume.
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil,
            { _, _, _, _, _ in
                Task { @MainActor in PhoneModel.shared.consumePushInbox() }
            }, PushInbox.changed as CFString, nil, .deliverImmediately)
        consumePushInbox()
        refreshVisibility()
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            activateWatch()
        }
    }

    private var cacheFile: URL {
        URL.applicationSupportDirectory.appending(path: "AIState-snapshots" + Relay.namespace + ".json")
    }

    func observeActivities() {
        if activityWork == nil {
            activityWork = Task {
                for activity in currentActivities() { track(activity) }
                for await activity in Activity<AIStateActivityAttributes>.activityUpdates {
                    for current in currentActivities(including: activity) { track(current) }
                }
            }
        }
        if pushWork == nil {
            pushWork = Task {
                for await token in Activity<AIStateActivityAttributes>.pushToStartTokenUpdates {
                    await register(token, kind: "start")
                }
            }
        }
    }

    func attach() {
        observeActivities()
        #if DAILY_QA && targetEnvironment(simulator)
        SimulatorObserver.start()
        #endif
        #if targetEnvironment(simulator) && AISTATE_STAGING
        let file = URL.documentsDirectory.appending(path: "sim-invite")
        if !pairing, pairs.isEmpty, let text = try? String(contentsOf: file, encoding: .utf8) {
            try? FileManager.default.removeItem(at: file)
            pair(text)
            return
        }
        #endif
        if let draft = try? SyncVault.read(PendingPair.self, key: "phone-pending"),
           draft.expires > SyncUI.now, !pairs.contains(where: { $0.id == draft.id }), !pairing {
            resumePair(draft)
        }
    }

    func refreshNotificationAuthorization() async {
        notificationAuthorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    func notifications() async {
        guard !requestingNotifications else { return }
        requestingNotifications = true
        defer { requestingNotifications = false }
        let app = UIApplication.shared
        if notificationAuthorization != .notDetermined {
            if notificationAuthorization != .denied { app.registerForRemoteNotifications() }
            if let url = URL(string: UIApplication.openNotificationSettingsURLString),
               await app.open(url) { return }
            notificationError = tr("无法打开通知设置，请在系统设置中查看。")
            return
        }
        notificationError = nil
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            if granted { app.registerForRemoteNotifications() }
        } catch { notificationError = error.localizedDescription }
        await refreshNotificationAuthorization()
    }

    func alertsEnabled(for event: String) -> Bool { !notificationPreferences.silenced.contains(event) }

    func toggleAlerts(for event: String, enabled: Bool) {
        var preferences = notificationPreferences
        preferences.silenced.removeAll { $0 == event }
        if !enabled { preferences.silenced.append(event) }
        notificationPreferences = preferences
    }

    func savePreferences() async {
        let persisted = try? SyncCodec.encode(notificationPreferences)
        UserDefaults.standard.set(persisted, forKey: "notificationPreferences")
        for address in Set(pairs.map(\.relay)) {
            do {
                let relay = try Relay(address.absoluteString)
                let identity = try await relay.credential(platform: "iphone")
                try await sendPreferences(relay, identity: identity)
            } catch { self.error = error.localizedDescription }
        }
    }

    private func sendPreferences(_ relay: Relay, identity: Credential) async throws {
        var preferences = notificationPreferences
        preferences.language = Language.code
        preferences.offset = TimeZone.current.secondsFromGMT() / 60
        _ = try await relay.request(Relay.ResultFlag.self, "notification-preferences", method: "PUT",
            credential: identity, body: SyncCodec.encode(preferences))
    }

    private func activateWatch() {
        guard WCSession.isSupported(), !activatingWatch,
              WCSession.default.activationState == .notActivated else { return }
        activatingWatch = true
        WCSession.default.activate()
    }

    private func consumePushInbox() {
        if importPushInbox() {
            Task {
                await reconcileActivities()
                try? await refreshCompanions()
            }
        }
    }

    private func reconcileActivities() async {
        for peer in pairs {
            await updateActivity(for: peer.id)
        }
    }

    @discardableResult
    private func importPushInbox() -> Bool {
        guard let envelopes = try? PushInbox.merge() else { return false }
        var changed = false
        for envelope in envelopes {
            if let peer = pairs.first(where: { $0.id == envelope.pair }),
               apply(envelope, from: peer.relay, persist: false) { changed = true }
        }
        return changed
    }

    func setActive(_ value: Bool) {
        if value { usage.configure(pairs, platform: "iphone") }
        usage.setActive(value)
        active = value
        if value {
            // iOS can retain notification permission across a switch of relay or a reinstall.
            if tokens["alert"] == nil {
                Task {
                    let settings = await UNUserNotificationCenter.current().notificationSettings()
                    switch settings.authorizationStatus {
                    case .authorized, .provisional, .ephemeral:
                        UIApplication.shared.registerForRemoteNotifications()
                    default: break
                    }
                }
            }
            consumePushInbox()
            refreshVisibility()
            activateWatch()
            publishWatchState()
            syncTask?.cancel()
            syncTask = Task { await monitor() }
            let peerIds = Set(pairs.map(\.id))
            Task {
                for item in Activity<AIStateActivityAttributes>.activities where !peerIds.contains(item.attributes.machine) {
                    await item.end(nil, dismissalPolicy: .immediate)
                }
                for activity in currentActivities() { track(activity) }
                // Discard a stale local view before restoring a previously ended card.
                for address in Set(pairs.map(\.relay)) {
                    if (try? await pull(address: address)) == true { try? await refreshCompanions() }
                }
                await reconcileActivities()
                await flushTokens()
            }
        } else {
            syncTask?.cancel()
            if pendingWatchRefresh != nil { publishWatchState() }
        }
    }

    func pair(_ text: String) {
        pairingTask?.cancel()
        error = nil
        code = nil
        pairing = true
        pairingTask = Task {
            do {
                let link = try PairLink(text)
                let identity = try await link.relay.credential(platform: "iphone")
                if let saved = try SyncVault.read(PendingPair.self, key: "phone-pending"),
                   saved.id == link.id, saved.url == link.relay.url, saved.expires > SyncUI.now {
                    try await finishPair(saved)
                    return
                }
                let local = P256.KeyAgreement.PrivateKey()
                let shared = try link.derive(using: local, peer: link.key)
                let proof = try SyncCrypto.seal(PairProof(device: identity.device, name: UIDevice.current.name),
                    master: shared, purpose: "join", binding: "\(link.id)|\(identity.device)")
                let pending = PendingPair(id: link.id, url: link.relay.url, identity: identity,
                    key: shared.withUnsafeBytes { Data($0) },
                    join: .init(publicKey: local.publicKey.x963Representation.base64EncodedString(), proof: proof),
                    expires: SyncUI.now + 300_000)
                try SyncVault.write(pending, key: "phone-pending")
                try await finishPair(pending)
            } catch is CancellationError {
                return
            } catch { pairingFailed(error) }
        }
    }

    private func resumePair(_ draft: PendingPair) {
        pairing = true
        pairingTask = Task {
            do { try await finishPair(draft) }
            catch is CancellationError { return }
            catch { pairingFailed(error) }
        }
    }

    func cancelPairing() {
        pairingTask?.cancel()
        pairing = false
        code = nil
    }

    private func pairingFailed(_ failure: Error) {
        error = failure.localizedDescription
        pairing = false
        code = nil
    }

    private func finishPair(_ draft: PendingPair) async throws {
        let relay = try Relay(draft.url.absoluteString)
        let identity = draft.identity
        let shared = SymmetricKey(data: draft.key)
        code = PairLink.verificationCode(id: draft.id, key: shared)
        #if targetEnvironment(simulator) && AISTATE_STAGING
        if ProcessInfo.processInfo.environment["AISTATE_SIM_PAIR"] == "1" {
            try code?.write(to: URL.documentsDirectory.appending(path: "sim-answer"), atomically: true, encoding: .utf8)
        }
        #endif
        _ = try await relay.request(Relay.ResultFlag.self, "pairings/\(draft.id)/join", method: "POST",
                                    credential: identity, body: SyncCodec.encode(draft.join))
        while SyncUI.now < draft.expires {
            let status = try await relay.request(Relay.JoinStatus.self, "pairings/\(draft.id)", credential: identity)
            if let confirmation = status.confirmation {
                let proof = try SyncCrypto.open(PairProof.self, confirmation, master: shared, purpose: "confirm",
                                                binding: "\(draft.id)|\(identity.device)")
                guard proof.device == identity.device else { throw SyncError(message: tr("配对确认的设备标识不一致")) }
                let pair = PairedDevice(id: draft.id, relay: relay.url, keyData: draft.key, name: proof.name)
                let list = pairs.filter { $0.id != pair.id } + [pair]
                try SyncVault.write(list, key: "phone-pairs")
                pairs = list
                publishActivityAccess()
                pairing = false
                code = nil
                await flushTokens()
                setActive(active)
                return
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw SyncError(message: tr("配对已过期，请重新扫描。"))
    }

    func unlink(_ pair: PairedDevice) {
        Task {
            do {
                let relay = try Relay(pair.relay.absoluteString)
                let identity = try await relay.credential(platform: "iphone")
                _ = try await relay.authenticate("peers/\(pair.id)", credential: identity)
                try await remove([pair.id])
            } catch { self.error = error.localizedDescription }
        }
    }

    private func remove(_ ids: Set<String>) async throws {
        guard !ids.isEmpty else { return }
        let kept = pairs.filter { !ids.contains($0.id) }
        try SyncVault.write(kept, key: "phone-pairs")
        pairs = kept
        publishActivityAccess()
        _ = try? PushInbox.merge()
        for id in ids {
            snapshots.removeValue(forKey: id)
            for activity in Activity<AIStateActivityAttributes>.activities where activity.attributes.machine == id {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
        try await refreshCompanions()
    }

    private func monitor() async {
        let relays = Set(pairs.map(\.relay))
        if relays.isEmpty { status = "尚未配对"; return }
        status = "正在连接云端…"
        await withTaskGroup(of: Void.self) { group in
            for address in relays { group.addTask { await self.stream(address: address) } }
        }
    }

    private func stream(address: URL) async {
        while !Task.isCancelled && active && pairs.contains(where: { $0.relay == address }) {
            do {
                let relay = try Relay(address.absoluteString)
                let credential = try await relay.credential(platform: "iphone")
                let task = try relay.socket(credential: credential, since: cursors(address))
                try await withTaskCancellationHandler {
                    task.resume()
                    defer { task.cancel(with: .goingAway, reason: nil) }
                    while !Task.isCancelled {
                        let data: Data
                        switch try await task.receive() {
                        case .data(let bytes): data = bytes
                        case .string(let text): data = Data(text.utf8)
                        @unknown default: continue
                        }
                        let inbox = try SyncCodec.decode(Relay.Inbox.self, data)
                        if try await receive(inbox, at: address) { try await refreshCompanions() }
                        status = pairs.isEmpty ? "尚未配对" : "云端同步正常"
                    }
                } onCancel: {
                    task.cancel(with: .goingAway, reason: nil)
                }
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled else { return }
                status = "云端连接中断，正在重试"
                // A proxy without upgrade support can still recover the latest snapshot over HTTPS.
                if (try? await pull(address: address)) == true { try? await refreshCompanions() }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func cursors(_ address: URL) -> [String: Int64] {
        Dictionary(uniqueKeysWithValues: pairs.filter { $0.relay == address }
            .map { ($0.id, snapshots[$0.id]?.sequence ?? -1) })
    }

    private func pull(address: URL) async throws -> Bool {
        let relay = try Relay(address.absoluteString)
        let credential = try await relay.credential(platform: "iphone")
        let cursor = String(decoding: try SyncCodec.encode(cursors(address)), as: UTF8.self)
        let inbox = try await relay.request(Relay.Inbox.self, "inbox", credential: credential, query: [
            URLQueryItem(name: "since", value: cursor)
        ])
        return try await receive(inbox, at: address)
    }

    private func receive(_ inbox: Relay.Inbox, at address: URL) async throws -> Bool {
        try Task.checkCancellation()
        try await remove(Set(cursors(address).keys).subtracting(inbox.pairs))
        for diagnostic in inbox.diagnostics ?? [] { acknowledge(diagnostic, relay: address) }
        var changed = false
        for envelope in inbox.messages where !Task.isCancelled {
            if apply(envelope, from: address) {
                changed = true
                await updateActivity(for: envelope.pair)
            }
        }
        return changed
    }

    private func apply(_ envelope: Envelope, from address: URL, persist: Bool = true) -> Bool {
        guard let peer = pairs.first(where: { $0.id == envelope.pair && $0.relay == address }),
              envelope.sequence > (snapshots[envelope.pair]?.sequence ?? -1),
              let snapshot = try? SyncCrypto.open(Snapshot.self, envelope.ct, master: peer.key,
                purpose: "snapshot", binding: envelope.binding),
              snapshot.version == 1 else { return false }
        if persist { _ = try? PushInbox.merge(envelope) }
        snapshots[envelope.pair] = Received(sequence: envelope.sequence, snapshot: snapshot, activity: envelope.activity)
        return true
    }

    func handlePush(_ info: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        if let raw = info["envelope"] as? [String: Any],
           let bytes = try? JSONSerialization.data(withJSONObject: raw),
           let envelope = try? SyncCodec.decode(Envelope.self, bytes),
           let address = pairs.first(where: { $0.id == envelope.pair })?.relay,
           apply(envelope, from: address) {
            do { try await refreshCompanions() } catch { return .failed }
            await updateActivity(for: envelope.pair)
            return .newData
        }
        return await refreshInBackground() ? .newData : .noData
    }

    private func acknowledge(_ diagnostic: LinkDiagnostic, relay address: URL) {
        guard !pendingDiagnostics.contains(diagnostic.id),
              let peer = pairs.first(where: { $0.id == diagnostic.pair && $0.relay == address }),
              let probe = try? SyncCrypto.open(LinkProbe.self, diagnostic.ct, master: peer.key,
                purpose: "diagnostic", binding: diagnostic.binding) else { return }
        pendingDiagnostics.insert(diagnostic.id)
        Task {
            defer { pendingDiagnostics.remove(diagnostic.id) }
            do {
                let relay = try Relay(address.absoluteString)
                let credential = try await relay.credential(platform: "iphone")
                let ack = try SyncCrypto.seal(probe, master: peer.key, purpose: "diagnostic-reply",
                                              binding: diagnostic.binding)
                _ = try await relay.request(Relay.ResultFlag.self, diagnostic.path, method: "PUT",
                    credential: credential, body: SyncCodec.encode(["ack": ack]))
            } catch { return }
        }
    }

    func refreshInBackground() async -> Bool {
        for activity in currentActivities() { track(activity) }
        var changed = importPushInbox()
        for relay in Set(pairs.map(\.relay)) {
            if (try? await pull(address: relay)) == true { changed = true }
        }
        await reconcileActivities()
        await flushTokens()
        try? await refreshCompanions()
        return changed
    }

    func register(_ token: Data, kind: String) async {
        #if DAILY_QA && targetEnvironment(simulator)
        if kind == "start" { return } // Local ActivityKit only, no remote start token.
        #endif
        tokens[kind] = token
        let task = UIApplication.shared.beginBackgroundTask(withName: "Register push token")
        defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
        await flushTokens()
    }

    #if AISTATE_STAGING && targetEnvironment(simulator)
    private var clearedSimulatorTokens = Set<String>()
    #endif

    private func flushTokens() async {
        for address in Set(pairs.map(\.relay)) {
            guard let relay = try? Relay(address.absoluteString),
                  let identity = try? await relay.credential(platform: "iphone") else { continue }
            #if AISTATE_STAGING && targetEnvironment(simulator)
            // The dedicated simulator bundle has no matching Apple topic on the test relay.
            if Bundle.main.bundleIdentifier == "com.aistate.staging.phone" {
                let kinds = ["alert", "start"] + pairs.filter { $0.relay == address }.map { "activity:" + $0.id }
                for kind in kinds where !clearedSimulatorTokens.contains(kind) {
                    let body = try? JSONSerialization.data(withJSONObject: ["kind": kind, "token": NSNull()] as [String: Any])
                    if let body, let _ = try? await relay.request(Relay.ResultFlag.self, "push-tokens",
                            method: "PUT", credential: identity, body: body) {
                        clearedSimulatorTokens.insert(kind)
                    }
                }
                continue
            }
            #endif
            let current = tokens.sorted { $0.key < $1.key }
            for (kind, value) in current {
                let token = value.map { String(format: "%02x", $0) }.joined()
                _ = try? await relay.request(Relay.ResultFlag.self, "push-tokens", method: "PUT",
                    credential: identity, body: SyncCodec.encode(PhonePushToken(kind: kind, token: token)))
            }
            try? await sendPreferences(relay, identity: identity)
        }
    }

    // Register directly from the observed activity. Activity.activities can lag
    // behind the creation callback, especially on a push-to-start background launch.
    private func registerActivity(_ activity: Activity<AIStateActivityAttributes>, token: Data) async {
        #if DAILY_QA && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["AISTATE_DAILY_RELAY"] != nil { return }
        #endif
        #if AISTATE_STAGING && targetEnvironment(simulator)
        if Bundle.main.bundleIdentifier == "com.aistate.staging.phone" { return }
        #endif
        let machine = activity.attributes.machine
        let task = UIApplication.shared.beginBackgroundTask(withName: "Register Live Activity")
        defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
        for delay in [0, 1, 3, 8] {
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, activity.activityState == .active || activity.activityState == .stale,
                  activity.pushToken == nil || activity.pushToken == token,
                  let peer = pairs.first(where: { $0.id == machine }) else { return }
            do {
                let relay = try Relay(peer.relay.absoluteString)
                let identity = try await relay.credential(platform: "iphone")
                let input = PhonePushToken(kind: "activity:" + machine, token: token.map { String(format: "%02x", $0) }.joined())
                _ = try await relay.request(Relay.ResultFlag.self, "push-tokens", method: "PUT",
                                            credential: identity, body: SyncCodec.encode(input))
                return
            } catch { watchLog.error("Live Activity registration failed; retry scheduled if active") }
        }
    }

    private func track(_ activity: Activity<AIStateActivityAttributes>) {
        guard trackedActivities[activity.id] == nil else { return }
        trackedActivities[activity.id] = Task {
            let updates = activity.pushTokenUpdates
            var last = activity.pushToken
            if let last { await registerActivity(activity, token: last) }
            for await token in updates {
                guard activity.activityState == .active || activity.activityState == .stale else { break }
                if last != token {
                    last = token
                    await registerActivity(activity, token: token)
                }
            }
            trackedActivities.removeValue(forKey: activity.id)
        }
    }

    private typealias Card = Activity<AIStateActivityAttributes>

    // Keep the most recent push, even when an older card still has a token.
    private func currentActivities(including incoming: Card? = nil) -> [Card] {
        var all = Card.activities
        if let incoming, !all.contains(where: { $0.id == incoming.id }) { all.append(incoming) }
        let live = all.filter { $0.activityState == .active || $0.activityState == .stale }
        return Dictionary(grouping: live, by: { $0.attributes.machine }).values.compactMap { group in
            guard let winner = group.max(by: { a, b in
                let left = a.content.state.revision ?? 0, right = b.content.state.revision ?? 0
                if left != right { return left < right }
                if (a.pushToken == nil) != (b.pushToken == nil) { return a.pushToken == nil }
                return a.id < b.id
            }) else { return nil }
            if group.count > 1, trackedActivities[winner.id] != nil, let token = winner.pushToken {
                Task { await registerActivity(winner, token: token) }
            }
            for old in group where old.id != winner.id {
                trackedActivities.removeValue(forKey: old.id)?.cancel()
                Task { await old.end(nil, dismissalPolicy: .immediate) }
            }
            return winner
        }
    }

    private func updateActivity(for machine: String) async {
        guard let received = snapshots[machine], var state = received.activity else { return }
        let current = currentActivities().first { $0.attributes.machine == machine }
        let previous = current?.content.state ?? state
        state.revision = received.sequence
        let live = ["running", "awaiting_approval", "waiting_reply"].contains(state.phase)
        guard previous.acceptsSnapshot(sequence: received.sequence, sent: received.snapshot.sentAt,
                                       now: SyncUI.now, live: live) else { return }
        // The relay ends the activity after the reuse window, even when iOS suspends us.
        let content = ActivityContent(state: state, staleDate: .now.addingTimeInterval(live ? 1800 : 300))
        if let current {
            track(current)
            if !live, state.phase == "idle" || SyncUI.now - (state.finished ?? received.snapshot.sentAt) >= 300_000 {
                await current.end(content, dismissalPolicy: .immediate)
                return
            }
            if current.content.state != state || current.activityState == .stale { await current.update(content) }
        } else if live && active && ActivityAuthorizationInfo().areActivitiesEnabled {
            if let created = try? Activity.request(attributes: AIStateActivityAttributes(machine: machine),
                                                   content: content, pushType: .token) {
                track(created)
            } else if let local = try? Activity.request(attributes: AIStateActivityAttributes(machine: machine),
                                                        content: content, pushType: nil) {
                track(local)
            }
        }
    }

    // Keep state changes and approval content ahead of frequent tool-count updates.
    private struct WatchState: Hashable {
        let machine: String
        let id: String
        let state: String
        let started: Int64?
        let approval: SyncedApproval?
    }

    private var lastWatchStates = Set<WatchState>()
    private var pendingWatchRefresh: Task<Void, Never>?

    private func publishWatchState(coalesceCounters: Bool = false) {
        let ordered = pairs.compactMap { pair -> WatchSnapshot? in
            guard let received = snapshots[pair.id] else { return nil }
            return WatchSnapshot(machine: pair.id, revision: received.sequence,
                                 computer: received.snapshot.computer, sessions: visibleSessions[pair.id] ?? [])
        }
        let states = Set(ordered.prefix(6).flatMap { item in
            item.sessions.prefix(5).map {
                WatchState(machine: item.machine, id: $0.id, state: $0.state,
                           started: $0.started, approval: $0.approval)
            }
        })
        if active && coalesceCounters && !states.isEmpty && states == lastWatchStates {
            // Fixed window, never extend it. Read current snapshots when the timer fires.
            if pendingWatchRefresh == nil {
                pendingWatchRefresh = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
                    self?.pendingWatchRefresh = nil
                    self?.publishWatchState()
                }
            }
            return
        }
        pendingWatchRefresh?.cancel()
        pendingWatchRefresh = nil
        let transition = states != lastWatchStates
        lastWatchStates = states
        sendToWatch(ordered, transition: transition)
        prepareWatchAccess()
    }

    private func refreshCompanions() async throws {
        publishWatchState(coalesceCounters: true)
        let file = cacheFile
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try SyncCodec.encode(snapshots).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        let all = pairs.flatMap { snapshots[$0.id]?.snapshot.sessions ?? [] }
        CompanionStore.saveDigest(all)
        WidgetCenter.shared.reloadAllTimelines()
        let active = Set(all.filter { $0.approval != nil }.map(\.id))
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
        let cleared = delivered.compactMap { notification -> String? in
            let request = notification.request
            let info = request.content.userInfo
            if let machine = info["machine"] as? String, let current = snapshots[machine],
               ReplyNotifications.obsolete(info, machine: machine, revision: current.sequence,
                                           sessions: current.snapshot.sessions) { return request.identifier }
            guard request.content.categoryIdentifier == "APPROVAL",
                  let id = info["focus"] as? String else { return nil }
            if let machine = info["machine"] as? String, let count = info["groupCount"] as? Int, count > 3,
               (snapshots[machine]?.snapshot.sessions.filter { $0.approval != nil }.count ?? 0) > 3 { return nil }
            guard !active.contains(id) else { return nil }
            return request.identifier
        }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: cleared)
    }

    #if DEBUG && targetEnvironment(simulator)
    private let simulatorLink = SimulatorWatchLink()
    #endif
    private var watchGeneration: Int64 = 0

    private func sendToWatch(_ snapshots: [WatchSnapshot], transition: Bool = false) {
        var remaining = 30_000
        let small = snapshots.prefix(6).map { snapshot in
            WatchSnapshot(showPreviews: showPreviews, machine: snapshot.machine, revision: snapshot.revision, computer: snapshot.computer, sessions: Array(snapshot.sessions.prefix(5)).map { item in
                let size = item.sealedPreview?.utf8.count ?? 0
                let include = showPreviews && size <= remaining
                if include { remaining -= size }
                return SyncedSession(id: item.id, instance: item.instance, tool: item.tool, project: item.project, state: item.state,
                              started: item.started, updated: item.updated, calls: item.calls,
                              lastTool: item.lastTool, approval: item.approval, timeline: [], staleAfterMinutes: item.staleAfterMinutes,
                              sealedPreview: include ? item.sealedPreview : nil)
            })
        }
        if let data = try? SyncCodec.encode(small) {
            watchGeneration = max(watchGeneration + 1, SyncUI.now)
            let generation = watchGeneration
            #if DEBUG && targetEnvironment(simulator)
            if let simulatorLink {
                simulatorLink.publish(data, generation: generation)
                return
            }
            #endif
            guard WCSession.isSupported() else { return }
            let session = WCSession.default
            guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else {
                watchLog.info("Waiting for WCSession activation or companion installation")
                return
            }
            let keys = Dictionary(uniqueKeysWithValues: pairs.map { pair in
                (pair.id, SyncCrypto.key(pair.key, purpose: "watch").withUnsafeBytes { Data($0) })
            })
            let allowed = Set(pairs.map(\.id))
            let access = watchAccess.map {
                WatchRelayAccess(relay: $0.relay, credential: $0.credential,
                                 snapshotKeys: $0.snapshotKeys.filter { allowed.contains($0.key) })
            }.filter { !$0.snapshotKeys.isEmpty }
            guard let encoded = try? SyncCodec.encode(access) else { return }
            let context: [String: Any] = ["state": data, "watchKeys": keys, "access": encoded,
                                          "generation": generation]
            defer {
                // Keep the most recent snapshot for a sleeping or disconnected watch.
                do {
                    try session.updateApplicationContext(context)
                    #if !targetEnvironment(simulator)
                    if transition && !session.isReachable && session.isComplicationEnabled &&
                        session.remainingComplicationUserInfoTransfers > 0 {
                        // A hint only. The context remains authoritative even if hints arrive late.
                        session.transferCurrentComplicationUserInfo(["generation": generation])
                    }
                    #endif
                } catch {
                    watchLog.error("Failed to queue Watch context: \(error.localizedDescription, privacy: .private)")
                }
            }
            guard session.isReachable else { return }
            let log = watchLog
            session.sendMessage(context, replyHandler: { reply in
                if reply["generation"] as? Int64 == generation {
                    #if DAILY_QA && targetEnvironment(simulator)
                    // The runner collects logs after XCTest. Early info messages can age out.
                    log.notice("Watch acknowledged snapshot \(generation, privacy: .public)")
                    #else
                    log.info("Watch acknowledged snapshot \(generation, privacy: .public)")
                    #endif
                } else {
                    log.error("Watch rejected snapshot")
                }
            }, errorHandler: { error in
                log.error("Live Watch message failed: \((error as NSError).code, privacy: .public)")
            })
        }
    }

    private func prepareWatchAccess() {
        #if DEBUG && targetEnvironment(simulator)
        if simulatorLink != nil { return }
        #endif
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled,
              watchAccessRequest == nil else { return }
        let expected = Set(pairs.map(\.id))
        let delivered = Set(watchAccess.flatMap { $0.snapshotKeys.keys })
        guard delivered != expected else { return }
        watchAccessRequest = Task {
            defer { watchAccessRequest = nil }
            var access: [WatchRelayAccess] = []
            for address in Set(pairs.map(\.relay)) {
                do {
                    let relay = try Relay(address.absoluteString)
                    let slot = "watch-access:" + address.absoluteString
                    let credential: Credential
                    if let saved = try SyncVault.read(Credential.self, key: slot) {
                        credential = saved
                    } else {
                        let identity = try await relay.credential(platform: "iphone")
                        credential = try await relay.request(Credential.self, "watch-access", method: "POST", credential: identity)
                        try SyncVault.write(credential, key: slot)
                    }
                    let keys = Dictionary(uniqueKeysWithValues: pairs.filter { $0.relay == address }.map { peer in
                        (peer.id, SyncCrypto.key(peer.key, purpose: "snapshot").withUnsafeBytes { Data($0) })
                    })
                    access.append(WatchRelayAccess(relay: address, credential: credential, snapshotKeys: keys))
                } catch {
                    continue
                }
            }
            watchAccess = access
            publishWatchState()
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        Task { @MainActor in
            self.activatingWatch = false
            if let error {
                self.watchLog.error("Watch session activation failed: \(error.localizedDescription, privacy: .private)")
            }
            if activationState == .activated {
                self.watchLog.info("Watch session activated")
                self.publishWatchState()
            }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        guard session.isReachable else { return }
        Task { @MainActor in self.publishWatchState() }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.publishWatchState() }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    func follow(_ id: String?, grouped: Bool = false, activity: Bool = false) {
        if grouped { showApprovals = true }
        else if activity { destination = SyncedSession.activityPath(id, in: visibleSessions) }
        else { destination = id.map { [$0] } ?? [] }
        Task { _ = await refreshInBackground() }
    }
}

@MainActor
final class PhoneDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let center = UNUserNotificationCenter.current()
        PhoneModel.shared.observeActivities()
        center.delegate = self
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "APPROVAL", actions: [], intentIdentifiers: []),
            UNNotificationCategory(identifier: "TASK", actions: [], intentIdentifiers: []),
            UNNotificationCategory(identifier: "TASK_ERROR", actions: [], intentIdentifiers: [])
        ])
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        PhoneModel.shared.notificationError = nil
        Task { await PhoneModel.shared.register(token, kind: "alert") }
    }
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        PhoneModel.shared.notificationError = (Language.english ? "Notification registration failed: \(error.localizedDescription)" : "通知注册失败：\(error.localizedDescription)")
    }
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any])
        async -> UIBackgroundFetchResult {
        await ReplyNotifications.clearPrevious(for: userInfo)
        if userInfo["notice"] as? String == "resolved", let focus = userInfo["focus"] as? String {
            let cleared = await UNUserNotificationCenter.current().deliveredNotifications()
                .filter { $0.request.content.categoryIdentifier == "APPROVAL" &&
                    $0.request.content.userInfo["focus"] as? String == focus }
                .map { $0.request.identifier }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: cleared)
        }
        return await PhoneModel.shared.handlePush(userInfo)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        PhoneModel.shared.follow(info["focus"] as? String, grouped: (info["groupCount"] as? Int ?? 0) > 3)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        _ = await PhoneModel.shared.refreshInBackground()
        let audible = PhoneModel.shared.notificationPreferences.sound == true && notification.request.content.sound != nil
        return audible ? [.banner, .list, .sound] : [.banner, .list]
    }
}
