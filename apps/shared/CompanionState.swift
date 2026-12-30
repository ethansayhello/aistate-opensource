import Foundation

#if os(iOS)
import ActivityKit
import CryptoKit

// A locked Live Activity renderer may be unable to query the app's keychain.
// Share only the activity subkey, protected by iOS Data Protection. Never write
// a pairing secret, session key, title or request to the shared file.
enum ActivityAccess {
    private static var location: URL? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "AIStateAppGroup") as? String else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appendingPathComponent("Library/Caches/ActivityAccess" + Relay.namespace, isDirectory: true)
    }

    static func publish(_ peers: [PairedDevice]) throws {
        guard var dir = location else { throw SyncError(message: tr("实时活动共享容器不可用")) }
        let file = dir.appendingPathComponent("keys")
        let fm = FileManager.default
        if peers.isEmpty || CompanionStore.hideProject {
            if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
            return
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
        var keys = [String: Data]()
        for peer in peers {
            keys[peer.id] = SyncCrypto.key(peer.key, purpose: "activity").withUnsafeBytes { Data($0) }
        }
        try SyncCodec.encode(keys).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func read(machine: String, state: ActivityState) -> ActivityDetail? {
        guard let text = state.detail else { return nil }
        let binding = machine + "|" + state.focus
        if !CompanionStore.hideProject, let file = location?.appendingPathComponent("keys"),
           let data = try? Data(contentsOf: file),
           let keys = try? SyncCodec.decode([String: Data].self, data), let key = keys[machine], key.count == 32,
           let result = try? SyncCrypto.openDerived(ActivityDetail.self, text, key: SymmetricKey(data: key),
                                                    purpose: "activity", binding: binding) {
            return result
        }
        guard let pairs = try? SyncVault.read([PairedDevice].self, key: "phone-pairs"),
              let peer = pairs.first(where: { $0.id == machine }) else { return nil }
        return try? SyncCrypto.open(ActivityDetail.self, text, master: peer.key, purpose: "activity", binding: binding)
    }
}


struct AIStateActivityAttributes: ActivityAttributes {
    typealias ContentState = ActivityState
    let machine: String
}
#endif

struct CompanionDigest: Codable, Sendable {
    var running = 0
    var approvals = 0
    var errors = 0
    var completed = 0

    // Store only deadlines so widgets can expire counts while the app sleeps.
    var errorDeadlines: [Int64]?
    var completedDeadlines: [Int64]?

    init() {}

    init(sessions: [SyncedSession], now: Int64 = SyncUI.now) {
        let sessions = sessions.filter { $0.isVisible(at: now) }
        running = sessions.filter { $0.state == "running" }.count
        approvals = sessions.filter { $0.approval != nil }.count
        errorDeadlines = sessions.filter { $0.state == "error" }.compactMap(\.visibilityDeadline)
        completedDeadlines = sessions.filter { $0.state == "completed" }.compactMap(\.visibilityDeadline)
        errors = errorDeadlines?.count ?? 0
        completed = completedDeadlines?.count ?? 0
    }

    func at(_ now: Int64) -> Self {
        var result = self
        if let errorDeadlines { result.errors = errorDeadlines.filter { $0 > now }.count }
        if let completedDeadlines { result.completed = completedDeadlines.filter { $0 > now }.count }
        return result
    }

    var headline: String {
        if approvals > 0 { return (Language.english ? "\(approvals) pending" : "\(approvals) 项待确认") }
        if errors > 0 { return (Language.english ? "\(errors) failed" : "\(errors) 项出错") }
        if running > 0 { return (Language.english ? "\(running) running" : "\(running) 项运行中") }
        return tr("当前空闲")
    }

    var symbol: String {
        if approvals > 0 { return "exclamationmark.circle.fill" }
        if errors > 0 { return "xmark.circle.fill" }
        if running > 0 { return "bolt.circle.fill" }
        return "checkmark.circle"
    }
}

enum CompanionStore {
    static var defaults: UserDefaults {
        if let group = Bundle.main.object(forInfoDictionaryKey: "AIStateAppGroup") as? String,
           let defaults = UserDefaults(suiteName: group) { return defaults }
        return .standard
    }

    static var digest: CompanionDigest {
        guard let data = defaults.data(forKey: "digest" + Relay.namespace),
              let digest = try? SyncCodec.decode(CompanionDigest.self, data) else { return CompanionDigest() }
        return digest
    }

    static var showPreviews: Bool {
        get { defaults.object(forKey: "showPreviews") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "showPreviews") }
    }

    static var hideProject: Bool {
        get { defaults.bool(forKey: "hideProject") }
        set { defaults.set(newValue, forKey: "hideProject") }
    }

    static func saveDigest(_ sessions: [SyncedSession]) {
        defaults.set(try? SyncCodec.encode(CompanionDigest(sessions: sessions)), forKey: "digest" + Relay.namespace)
    }
}

struct WatchRelayAccess: Codable, Sendable {
    let relay: URL
    let credential: Credential
    let snapshotKeys: [String: Data]
}

struct WatchSnapshot: Codable, Sendable {
    var showPreviews: Bool? = nil
    let machine: String
    let revision: Int64
    let computer: String
    let sessions: [SyncedSession]
}

#if os(iOS) || os(watchOS)
import UserNotifications

enum ReplyNotifications {
    // An old background delivery must never dismiss a newer question.
    static func obsolete(_ info: [AnyHashable: Any], machine: String, revision: Int64,
                         sessions: [SyncedSession]) -> Bool {
        guard info["notice"] as? String == "waiting_reply",
              info["machine"] as? String == machine, let focus = info["focus"] as? String,
              (info["revision"] as? NSNumber)?.int64Value ?? -1 <= revision else { return false }
        return sessions.first { $0.id == focus }.map { $0.state != "waiting_reply" } ?? false
    }

    static func clearPrevious(for event: [AnyHashable: Any]) async {
        guard let kind = event["notice"] as? String,
              ["reply_resolved", "completed", "error"].contains(kind),
              let machine = event["machine"] as? String, let focus = event["focus"] as? String,
              let revision = event["revision"] as? NSNumber else { return }
        let center = UNUserNotificationCenter.current()
        let ids = await center.deliveredNotifications().compactMap { notification -> String? in
            let info = notification.request.content.userInfo
            guard info["notice"] as? String == "waiting_reply",
                  info["machine"] as? String == machine, info["focus"] as? String == focus,
                  ((info["revision"] as? NSNumber)?.int64Value ?? -1) < revision.int64Value else { return nil }
            return notification.request.identifier
        }
        if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
    }
}
#endif
