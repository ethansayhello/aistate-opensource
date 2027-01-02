import Foundation

/// The spool contains encrypted snapshots and opaque notification routing metadata.
struct SyncOutbox: Codable {
    static let retention: Int64 = 86_400_000
    static let noticeBatchSize = 20

    struct Peer: Codable {
        var latest: Envelope?
        var acknowledged: Int64 = -1
        var notices: [SyncNotice] = []
        var reminders: [String: Int64] = [:]

        // Persist only opaque session IDs and turn starts across restarts.
        var promptedTurns: [String: Int64]?

        mutating func taskEvents(_ sessions: [SyncedSession], previous: [SyncedSession],
                                 muted: Set<String>, enabled: Bool, minimumMs: Int64) -> [SyncNotice] {
            var events = [SyncNotice]()
            var turns = promptedTurns ?? [:]
            let ids = Set(sessions.map(\.id))
            for old in previous where old.state == "waiting_reply" && !ids.contains(old.id) {
                events.append(SyncNotice(type: "reply_resolved", focus: old.id))
            }
            turns = turns.filter { ids.contains($0.key) }
            for session in sessions {
                let id = session.id
                let old = previous.first { $0.id == id }
                guard old?.state != session.state || old?.started != session.started else { continue }
                if old?.state == "waiting_reply" && session.state != "waiting_reply" {
                    events.append(SyncNotice(type: "reply_resolved", focus: id))
                }
                let start = session.started ?? -1
                let prompted = turns[id] == start
                if !prompted || ["completed", "error", "interrupted", "idle", "ended"].contains(session.state) {
                    turns.removeValue(forKey: id)
                }
                guard enabled, !muted.contains(id) else { continue }
                switch session.state {
                case "waiting_reply":
                    turns[id] = start
                case "completed":
                    guard prompted || (session.started.map { session.updated - $0 } ?? 0) >= minimumMs
                    else { continue }
                case "error", "stale": break
                default: continue
                }
                events.append(SyncNotice(type: session.state, focus: id, tool: NoticeTool(source: session.tool)))
            }
            promptedTurns = turns
            return events
        }

        var batch: [SyncNotice] { Array(notices.prefix(SyncOutbox.noticeBatchSize)) }

        mutating func append(_ incoming: [SyncNotice], at now: Int64) {
            notices.removeAll { now - ($0.createdAt ?? 0) > SyncOutbox.retention }
            for item in incoming {
                if item.type == "reply_resolved" || item.type == "waiting_reply" {
                    notices.removeAll { $0.focus == item.focus && ["waiting_reply", "reply_resolved"].contains($0.type) }
                }
                if item.type == "approval" || item.type == "resolved" {
                    // Obsolete approval alerts must not appear after reconnecting.
                    notices.removeAll { $0.focus == item.focus && ($0.type == "approval" || $0.type == "resolved") }
                    if item.type == "approval" { reminders[item.focus] = now }
                    else { reminders.removeValue(forKey: item.focus) }
                }
                let key = item.identifier ?? UUID().uuidString.lowercased()
                if !notices.contains(where: { $0.identifier == key }) {
                    notices.append(SyncNotice(type: item.type, focus: item.focus,
                        encryptedPreview: item.encryptedPreview, identifier: key,
                        createdAt: now, groupCount: item.groupCount, tool: item.tool))
                }
            }
            // Bound the local queue on a disconnected machine.
            notices = Array(notices.suffix(1000))
        }

        mutating func acknowledge(sequence: Int64, identifiers: Set<String>) {
            acknowledged = max(acknowledged, sequence)
            notices.removeAll { $0.identifier.map(identifiers.contains) == true }
        }
    }

    var peers: [String: Peer] = [:]
    var highWater: Int64 = 0
}

struct SyncOutboxFile {
    let url: URL

    static var standard: Self {
        let path = ProcessInfo.processInfo.environment["AISTATE_HOME"]
        let folder = path.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
            ?? URL.applicationSupportDirectory.appending(path: "AIState", directoryHint: .isDirectory)
        return Self(url: folder.appending(path: "sync" + Relay.namespace, directoryHint: .isDirectory).appending(path: "outbox.json"))
    }

    func read() throws -> SyncOutbox {
        do { return try SyncCodec.decode(SyncOutbox.self, Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return SyncOutbox() }
    }

    func write(_ state: SyncOutbox) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try SyncCodec.encode(state).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
