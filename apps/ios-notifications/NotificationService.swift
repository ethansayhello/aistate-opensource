import Foundation
import UIKit
import UserNotifications

enum ToolNotification {
    static func decorate(_ original: UNNotificationContent) -> UNNotificationContent {
        guard let tool = NoticeTool(source: original.userInfo["tool"] as? String),
              let content = original.mutableCopy() as? UNMutableNotificationContent else { return original }
        content.title = tool.rawValue
        guard content.attachments.isEmpty, let data = UIImage(named: tool.rawValue)?.pngData() else { return content }
        // The OS moves a successful attachment into its notification store.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        do {
            try data.write(to: file, options: .atomic)
            content.attachments = [try UNNotificationAttachment(identifier: "tool", url: file)]
        } catch { try? FileManager.default.removeItem(at: file) }
        return content
    }
}

final class NotificationService: UNNotificationServiceExtension {
    private let lock = NSLock()
    private var completion: (() -> Void)?
    private var work: Task<Void, Never>?

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler handler: @escaping (UNNotificationContent) -> Void) {
        let received = SyncUI.now
        let info = request.content.userInfo
        let decorated = ToolNotification.decorate(request.content)
        lock.lock()
        completion = { handler(decorated) }
        work = Task {
            defer { finish() }
            await ReplyNotifications.clearPrevious(for: info)
            do {
                guard let id = info["machine"] as? String,
                      let peer = try SyncVault.read([PairedDevice].self, key: "phone-pairs")?.first(where: { $0.id == id })
                else { return }
                if let raw = info["envelope"] as? [String: Any],
                   let bytes = try? JSONSerialization.data(withJSONObject: raw),
                   let envelope = try? SyncCodec.decode(Envelope.self, bytes),
                   PushInbox.open(envelope, peer: peer) != nil {
                    _ = try PushInbox.merge(envelope, receivedAt: received, inline: true)
                    return
                }
                // Oversized snapshot: use only the trusted URL and existing identity.
                let relay = try Relay(peer.relay.absoluteString)
                guard let identity = try SyncVault.read(Credential.self, key: "identity:" + relay.url.absoluteString)
                else { return }
                let inbox = try await relay.request(Relay.Inbox.self, "inbox", credential: identity)
                try Task.checkCancellation()
                if let envelope = inbox.messages.first(where: { $0.pair == id }) {
                    _ = try PushInbox.merge(envelope, receivedAt: received)
                }
            } catch { return }
        }
        lock.unlock()
        // Never hold a visible notification while waiting for a slow relay.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.finish() }
    }

    override func serviceExtensionTimeWillExpire() { finish() }

    private func finish() {
        lock.lock()
        let callback = completion
        completion = nil
        let task = work
        work = nil
        lock.unlock()
        task?.cancel()
        callback?()
    }
}
