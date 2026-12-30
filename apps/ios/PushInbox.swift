import Foundation
import Darwin
import WidgetKit

// The app and notification service can race. Keep only authenticated, encrypted
// envelopes in the shared container, with a monotonic cursor per paired Mac.
enum PushInbox {
    static let changed = "com.aistate.phone.inboxChanged"

    struct Receipt: Codable {
        let sequence: Int64
        let receivedAt: Int64
        let storedAt: Int64
        let inline: Bool
    }

    static func open(_ envelope: Envelope, peer: PairedDevice) -> Snapshot? {
        guard peer.id == envelope.pair,
              let snapshot = try? SyncCrypto.open(Snapshot.self, envelope.ct, master: peer.key,
                  purpose: "snapshot", binding: envelope.binding),
              snapshot.version == 1, SyncUI.now - snapshot.sentAt < 86_400_000 else { return nil }
        return snapshot
    }

    static func merge(_ incoming: Envelope? = nil, receivedAt: Int64? = nil,
                      inline: Bool = false) throws -> [Envelope] {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "AIStateAppGroup") as? String,
              let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { throw SyncError(message: tr("共享容器不可用")) }
        let fd = Darwin.open(root.appendingPathComponent("inbox.lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileWriteUnknown) }
        defer {
            flock(fd, LOCK_UN)
            if receivedAt != nil {
                CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                    CFNotificationName(changed as CFString), nil, nil, true)
            }
        }
        let peers = try SyncVault.read([PairedDevice].self, key: "phone-pairs") ?? []
        let url = root.appendingPathComponent("push-inbox.json")
        let file = FileManager.default.fileExists(atPath: url.path)
        var saved = file ? try SyncCodec.decode([String: Envelope].self, Data(contentsOf: url)) : [:]
        let count = saved.count
        var sessions = [SyncedSession]()
        var accepted = false
        for peer in peers {
            var current = saved[peer.id].flatMap { open($0, peer: peer) }
            if current == nil { saved.removeValue(forKey: peer.id) }
            if let incoming, incoming.pair == peer.id,
               incoming.sequence > (saved[peer.id]?.sequence ?? -1),
               let snapshot = open(incoming, peer: peer) {
                saved[peer.id] = incoming
                current = snapshot
                accepted = true
            }
            sessions += current?.sessions ?? []
        }
        saved = saved.filter { id, _ in peers.contains { $0.id == id } }
        let protection: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        if accepted || saved.count != count {
            try SyncCodec.encode(saved).write(to: url, options: protection)
            CompanionStore.saveDigest(sessions)
        }
        if let receivedAt, let incoming, saved[incoming.pair]?.sequence == incoming.sequence,
           peers.contains(where: { open(incoming, peer: $0) != nil }) {
            let receipt = Receipt(sequence: incoming.sequence, receivedAt: receivedAt,
                                  storedAt: SyncUI.now, inline: inline)
            CompanionStore.defaults.set(try SyncCodec.encode(receipt), forKey: "notificationReceipt")
            WidgetCenter.shared.reloadTimelines(ofKind: "AIStateSummary")
        }
        return Array(saved.values)
    }
}
