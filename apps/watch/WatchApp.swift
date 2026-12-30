import CryptoKit
import OSLog
import SwiftUI
import UserNotifications
import WatchConnectivity
import WatchKit
import WidgetKit

private typealias Palette = CompanionStyle

private struct WatchCanvas: View {
    var body: some View {
        Palette.banner.overlay(alignment: .topTrailing) {
            UnevenRoundedRectangle(bottomLeadingRadius: 22)
                .fill(Palette.blue.opacity(0.86))
                .frame(width: 92, height: 40)
        }.ignoresSafeArea()
    }
}

@MainActor
final class WatchModel: NSObject, ObservableObject, WCSessionDelegate {
    static let shared = WatchModel()
    private let watchLog = Logger(subsystem: "com.aistate.sync", category: "WatchConnectivity")
    @Published private(set) var computers: [WatchSnapshot] = [] {
        didSet { refreshVisibility() }
    }
    private let visibilityTimer = VisibilityTimer()
    @Published private(set) var visibleSessions: [String: [SyncedSession]] = [:]

    func refreshVisibility() {
        let now = SyncUI.now
        var visible: [String: [SyncedSession]] = [:]
        for computer in computers {
            visible[computer.machine] = computer.sessions.filter { $0.isVisible(at: now) }
        }
        visibleSessions = visible
        visibilityTimer.schedule(visible.values.flatMap { $0.compactMap(\.visibilityDeadline) }, at: now) { [weak self] in
            self?.refreshVisibility()
        }
    }
    @Published private(set) var showPreviews = CompanionStore.showPreviews
    private var previewKeys = (try? SyncVault.read([String: Data].self, key: "watch-notices")) ?? [:]
    func preview(_ item: SyncedSession, for machine: String) -> TurnPreview? {
        guard showPreviews, let key = previewKeys[machine] else { return nil }
        return item.preview(key: SymmetricKey(data: key))
    }

    let usage = ForegroundUsage()
    private var access: [WatchRelayAccess] = [] {
        didSet { configureUsage() }
    }
    func configureUsage() {
        usage.configure(Dictionary(access.map { ($0.relay, $0.credential) }, uniquingKeysWith: { _, last in last }))
    }
    private var cursor: [String: Int64] = [:]

    #if DEBUG && targetEnvironment(simulator)
    private let simulatorLink = SimulatorWatchLink()
    #endif

    override init() {
        super.init()
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["AISTATE_SIM_WATCH"] == "1" {
            simulatorLink?.receive = { [weak self] data, generation in
                self?.accept(["state": data, "generation": generation]) ?? false
            }
            return
        }
        #endif
        access = (try? SyncVault.read([WatchRelayAccess].self, key: "watch-relays")) ?? []
        if WCSession.isSupported() {
            let session = WCSession.default
            session.delegate = self
            if session.activationState == .activated {
                accept(session.receivedApplicationContext)
            } else {
                session.activate()
            }
        }
    }

    private var lastGeneration: Int64 = -1

    @discardableResult
    private func accept(_ context: [String: Any]) -> Bool {
        guard let data = context["state"] as? Data,
              let incoming = try? SyncCodec.decode([WatchSnapshot].self, data) else { return false }
        if let generation = context["generation"] as? Int64 {
            // Interactive and background deliveries may race or arrive out of order.
            if generation <= lastGeneration { return generation == lastGeneration }
            lastGeneration = generation
        } else if lastGeneration >= 0 { return false }

        if let data = context["access"] as? Data,
           let supplied = try? SyncCodec.decode([WatchRelayAccess].self, data) {
            try? SyncVault.write(supplied, key: "watch-relays")
            access = supplied
        }
        if let keys = context["watchKeys"] as? [String: Data] {
            previewKeys = keys
            try? SyncVault.write(keys, key: "watch-notices")
        }
        if let flag = incoming.first?.showPreviews {
            showPreviews = flag
            CompanionStore.showPreviews = flag
        }
        let permitted = Set(incoming.map(\.machine)).union(access.flatMap { $0.snapshotKeys.keys })
        var merged = computers.filter { permitted.contains($0.machine) }
        for item in incoming where item.revision > (cursor[item.machine] ?? -1) ||
            (item.revision == cursor[item.machine] && item.sessions.contains(where: { $0.sealedPreview != nil }) &&
                merged.first(where: { $0.machine == item.machine })?.sessions.allSatisfy({ $0.sealedPreview == nil }) == true) {
            cursor[item.machine] = item.revision
            merged.removeAll { $0.machine == item.machine }
            merged.append(item)
        }
        cursor = cursor.filter { permitted.contains($0.key) }
        computers = merged
        updateSummary()
        return true
    }

    func drainConnectivity() async {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        for _ in 0..<80 {
            if session.activationState == .activated {
                accept(session.receivedApplicationContext)
                if !session.hasContentPending { break }
            }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
        await Task.yield()
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        guard let generation = userInfo["generation"] as? Int64 else { return }
        Task { @MainActor in
            accept(session.receivedApplicationContext)
            if generation > lastGeneration { await refresh() }
        }
    }

    private func apply(_ envelope: Envelope, keys: [String: Data]) -> Bool {
        guard envelope.sequence > (cursor[envelope.pair] ?? -1),
              let key = keys[envelope.pair],
              let snapshot = try? SyncCrypto.openDerived(Snapshot.self, envelope.ct, key: SymmetricKey(data: key),
                  purpose: "snapshot", binding: envelope.binding), snapshot.version == 1 else { return false }
        cursor[envelope.pair] = envelope.sequence
        computers.removeAll { $0.machine == envelope.pair }
        computers.append(WatchSnapshot(machine: envelope.pair, revision: envelope.sequence, computer: snapshot.computer,
                                       sessions: Array(snapshot.sessions.filter { $0.isVisible(at: SyncUI.now) }.prefix(12))))
        return true
    }

    // A mirrored long look may arrive before the phone gets background time.
    func consumeNotification(_ info: [AnyHashable: Any]) {
        Task { await ReplyNotifications.clearPrevious(for: info) }
        guard let machine = info["machine"] as? String else { return }
        if let raw = info["envelope"] as? [String: Any],
           let bytes = try? JSONSerialization.data(withJSONObject: raw),
           let envelope = try? SyncCodec.decode(Envelope.self, bytes),
           envelope.pair == machine {
            if envelope.sequence <= (cursor[machine] ?? -1) { return }
            for config in access where apply(envelope, keys: config.snapshotKeys) {
                updateSummary()
                return
            }
        }
        Task { await refresh() }
    }

    func refresh() async {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["AISTATE_WC_ONLY"] == "1" { return }
        #endif
        if access.isEmpty && lastGeneration < 0 {
            access = (try? SyncVault.read([WatchRelayAccess].self, key: "watch-relays")) ?? []
        }
        for config in access {
            do {
                let relay = try Relay(config.relay.absoluteString)
                let cursorJSON = String(decoding: try SyncCodec.encode(cursor), as: UTF8.self)
                let inbox = try await relay.request(Relay.Inbox.self, "inbox", credential: config.credential,
                    query: [URLQueryItem(name: "since", value: cursorJSON)])
                guard access.contains(where: {
                    $0.credential.device == config.credential.device && $0.snapshotKeys == config.snapshotKeys
                }) else { continue }
                let revoked = Set(config.snapshotKeys.keys).subtracting(inbox.pairs)
                computers.removeAll { revoked.contains($0.machine) }
                for envelope in inbox.messages {
                    _ = apply(envelope, keys: config.snapshotKeys)
                }
            } catch {
                watchLog.error("Watch relay refresh failed: \(error.localizedDescription, privacy: .private)")
                continue
            }
        }
        updateSummary()
    }

    private func updateSummary() {
        CompanionStore.saveDigest(computers.flatMap(\.sessions))
        WidgetCenter.shared.reloadAllTimelines()
        let active = Set(computers.flatMap(\.sessions).filter { $0.approval != nil }.map(\.id))
        Task {
            let notifications = await UNUserNotificationCenter.current().deliveredNotifications()
            let cleared = notifications.filter {
                let content = $0.request.content
                let info = content.userInfo
                if let machine = info["machine"] as? String,
                   let current = computers.first(where: { $0.machine == machine }),
                   ReplyNotifications.obsolete(info, machine: machine, revision: current.revision,
                                               sessions: current.sessions) { return true }
                guard content.categoryIdentifier == "APPROVAL", let focus = info["focus"] as? String else { return false }
                if let count = info["groupCount"] as? Int, count > 3,
                   let machine = info["machine"] as? String {
                    return (computers.first { $0.machine == machine }?.sessions.filter { $0.approval != nil }.count ?? 0) <= 3
                }
                return !active.contains(focus)
            }.map { $0.request.identifier }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: cleared)
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        let context = activationState == .activated ? session.receivedApplicationContext : nil
        Task { @MainActor in
            if let error {
                self.watchLog.error("Watch session activation failed: \(error.localizedDescription, privacy: .private)")
            }
            if let context {
                self.watchLog.info("Watch session activated")
                accept(context)
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                             replyHandler: @escaping ([String: Any]) -> Void) {
        Task { @MainActor in
            guard let generation = message["generation"] as? Int64, accept(message) else {
                replyHandler(["accepted": false])
                return
            }
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.environment["AISTATE_WC_ONLY"] == "1" {
                let phase = self.visibleSessions.values.first?.first?.state ?? "empty"
                let count = self.visibleSessions.values.first?.count ?? 0
                self.watchLog.notice("WC test applied \(generation, privacy: .public) \(phase, privacy: .public) count=\(count, privacy: .public)")
            }
            #endif
            self.watchLog.info("Received live iPhone snapshot \(generation, privacy: .public)")
            replyHandler(["generation": generation])
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in
            if accept(applicationContext) {
                self.watchLog.info("Received Watch application context")
            }
        }
    }
}

@main
struct AIStateWatchApp: App {
    @AppStorage(Language.key, store: Language.defaults) private var language = "auto"
    @WKApplicationDelegateAdaptor(WatchNotifications.self) private var delegate
    @StateObject private var model = WatchModel.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 5) {
                            RobotMark(size: 30).background(.white, in: RoundedRectangle(cornerRadius: 12))
                            Text("AIState").font(.headline.bold())
                        }
                        .padding(.horizontal, 6).padding(.top, 14)
                        if model.computers.isEmpty {
                            VStack(spacing: 8) {
                                RobotMark(size: 60)
                                Text(tr("等待 iPhone 同步")).font(.headline)
                                Text(tr("在 iPhone 的 AIState 中选择「配对电脑」，配对后自动同步。")).font(.caption).foregroundStyle(Palette.muted)
                            }.multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(8).companionCard()
                        }
                        ForEach(model.computers, id: \.machine) { computer in
                            Label(computer.computer, systemImage: "laptopcomputer")
                                .font(.caption2.bold()).foregroundStyle(Palette.blue).lineLimit(1)
                                .padding(.horizontal, 8)
                            let sessions = model.visibleSessions[computer.machine] ?? []
                            if sessions.isEmpty { Text(tr("暂无任务")).font(.caption).padding(8) }
                            ForEach(sessions) { session in
                                NavigationLink {
                                    WatchDetail(model: model, machine: computer.machine, id: session.id)
                                } label: {
                                    WatchTaskRow(session: session, preview: model.preview(session, for: computer.machine))
                                }.buttonStyle(TaskButtonStyle())
                            }
                        }
                        LanguagePicker()
                            .font(.caption)
                            .tint(Palette.blue)
                            .buttonStyle(.borderedProminent)
                    }.padding(.horizontal, 7).padding(.bottom, 14)
                }
                .foregroundStyle(Palette.ink)
                .background(WatchCanvas())
                .refreshable { await model.refresh() }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    model.configureUsage()
                    model.usage.setActive(phase == .active)
                }
                .task(id: scenePhase) {
                    guard scenePhase == .active else { return }
                    model.refreshVisibility()
                    await model.refresh()
                }
            }
            .id(language)
            .environment(\.locale, Language.locale(language))
        }
        .backgroundTask(.watchConnectivity) { await model.drainConnectivity() }
        WKNotificationScene(controller: TaskNotificationController.self, category: "TASK")
        WKNotificationScene(controller: TaskNotificationController.self, category: "TASK_ERROR")
        WKNotificationScene(controller: ApprovalNotificationController.self, category: "APPROVAL")
    }
}

final class TaskNotificationController: WKUserNotificationHostingController<Text> {
    private var message = ""
    override class var isInteractive: Bool { false }
    override var body: Text { Text(message) }
    override func didReceive(_ notification: UNNotification) {
        let content = notification.request.content
        switch content.userInfo["notice"] as? String {
        case "completed": message = tr("任务已完成")
        case "error": message = tr("任务遇到错误")
        case "waiting_reply": message = tr("任务在等待你的回复")
        case "stale": message = tr("任务可能已停止")
        default: message = content.body
        }
        WatchModel.shared.consumeNotification(content.userInfo)
    }
}

final class ApprovalNotificationController: WKUserNotificationHostingController<ApprovalLongLook> {
    private var preview: WatchApprovalPreview?
    private var groupCount: Int?
    override class var isInteractive: Bool { false }

    override var body: ApprovalLongLook { ApprovalLongLook(preview: preview, groupCount: groupCount) }

    override func didReceive(_ notification: UNNotification) {
        let info = notification.request.content.userInfo
        WatchModel.shared.consumeNotification(info)
        groupCount = info["groupCount"] as? Int
        guard let machine = info["machine"] as? String, let focus = info["focus"] as? String,
              let encrypted = info["preview"] as? String,
              let keys = try? SyncVault.read([String: Data].self, key: "watch-notices"),
              let key = keys[machine] else { return }
        preview = try? SyncCrypto.open(WatchApprovalPreview.self, encrypted, master: SymmetricKey(data: key),
                                       purpose: "notice", binding: "\(machine)|\(focus)")
    }
}

struct ApprovalLongLook: View {
    let preview: WatchApprovalPreview?
    let groupCount: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let count = groupCount, count > 3 { Text((Language.english ? "Pending approvals: \(count)" : "\(count) 个操作待确认")).font(.headline) }
            if let preview {
                Text(preview.project ?? preview.tool).font(.headline)
                Text(preview.tool).font(.caption).foregroundStyle(.secondary)
                Text(preview.approval.action.map(tr) ?? tr("待确认"))
                    .foregroundStyle(preview.approval.destructive ? Color.red : Color.orange)
                if let summary = preview.approval.summary { Text(approvalText(summary)).font(.caption) }
                ForEach(Array(preview.approval.files.enumerated()), id: \.offset) { _, file in
                    Text(file).font(.caption2)
                }
            }
            Text(tr("请回到电脑上确认")).font(.footnote.bold())
        }
    }
}

@MainActor
final class WatchNotifications: NSObject, WKApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching() {
        UNUserNotificationCenter.current().delegate = self
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        WatchModel.shared.consumeNotification(notification.request.content.userInfo)
        let kind = notification.request.content.userInfo["notice"] as? String
        let haptic: WKHapticType?
        switch kind {
        case "approval": haptic = .notification
        case "error", "stale": haptic = .failure
        case "completed": haptic = .success
        default: haptic = nil
        }
        if notification.request.content.sound != nil, let haptic { WKInterfaceDevice.current().play(haptic) }
        return [.banner, .list]
    }
}

private struct WatchTaskRow: View {
    let session: SyncedSession
    let preview: TurnPreview?
    var body: some View {
        let phase = Palette.appearance(session.state)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: phase.icon).font(.caption2.bold())
                Text(session.label).font(.caption2.bold())
                    .minimumScaleFactor(0.85).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 2)
                Text(session.tool).font(.caption2).foregroundStyle(Palette.muted)
                    .lineLimit(1).minimumScaleFactor(0.8).layoutPriority(1)
            }.foregroundStyle(phase.tint)
            Text(preview?.query ?? session.project ?? session.tool).font(.callout.weight(.semibold))
                .foregroundStyle(Palette.ink).lineLimit(2).truncationMode(.tail).privacySensitive()
        }.padding(.horizontal, 9).padding(.vertical, 7).companionCard(15)
    }
}

private struct WatchDetail: View {
    @ObservedObject var model: WatchModel
    let machine: String
    let id: String
    var body: some View {
        if let item = model.visibleSessions[machine]?.first(where: { $0.id == id }) {
            WatchContent(preview: model.preview(item, for: machine), session: item)
        } else { Text(tr("任务已结束")) }
    }
}

private struct WatchContent: View {
    let preview: TurnPreview?
    let session: SyncedSession
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 5) {
                    RobotMark(size: 32)
                    PhaseLabel(state: session.state)
                }
                Text(preview?.query ?? session.project ?? session.tool).font(.headline).privacySensitive()
                if let reply = preview?.reply {
                    Text(tr("最终回复")).font(.caption.bold()).foregroundStyle(Palette.blue)
                    Text(reply.excerpt(720)).font(.caption).privacySensitive()
                }
                Text(session.tool).font(.caption).foregroundStyle(Palette.muted)
                if let request = session.approval {
                    Text(tr("请回到电脑上确认")).font(.caption.bold()).foregroundStyle(Palette.appearance("awaiting_approval").tint)
                    Text(request.action.map(tr) ?? tr("待确认")).foregroundStyle(request.destructive ? Color.red : Palette.ink)
                    if let summary = request.summary { Text(approvalText(summary)) }
                    ForEach(Array(request.files.enumerated()), id: \.offset) { _, file in
                        Text(file).font(.caption2)
                    }
                } else {
                    Text((Language.english ? "Tool calls: \(session.calls)" : "工具调用 \(session.calls) 次"))
                    if let start = session.started, session.state == "running" {
                        Text(SyncUI.date(start), style: .timer).monospacedDigit()
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(12).companionCard().padding(6)
        }
        .foregroundStyle(Palette.ink)
        .background(WatchCanvas())
    }
}
