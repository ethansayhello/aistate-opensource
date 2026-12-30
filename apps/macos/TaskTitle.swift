import Foundation
import SQLite3

// Resolve only explicit session metadata. Never read prompts or tool arguments.
struct TaskTitle: Equatable, Sendable {
    let tool: String
    let directory: URL
    let id: String

    func read() async -> String? {
        switch tool {
        case "codex":
            let file = directory.appendingPathComponent("session_index.jsonl")
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
            struct Entry: Decodable { let id: String; let thread_name: String }
            let decoder = JSONDecoder()
            for line in data.split(separator: 10).reversed() {
                guard let entry = try? decoder.decode(Entry.self, from: line), entry.id == id else { continue }
                return clean(entry.thread_name)
            }
            return nil
        case "workbuddy":
            return metadata("workbuddy.db", sql: "SELECT custom_title, title FROM sessions WHERE id = ? AND deleted_at IS NULL LIMIT 1")
        case "codebuddy":
            return metadata("codebuddy.db", sql: """
                SELECT custom_title, title FROM conversations
                WHERE (id = ?1 OR runtime_session_id = ?1) AND deleted_at IS NULL
                ORDER BY (id = ?1) DESC, last_message_at DESC LIMIT 1
                """)
        default:
            return nil
        }
    }

    // A restart may persist the interruption without delivering a Stop hook.
    // Never apply a previous turn's termination to a newer hook.
    func wasTerminated(after lastEvent: Int64) async -> Bool {
        guard tool == "workbuddy",
              let timestamp = metadata("workbuddy.db", sql: """
                  SELECT updated_at FROM sessions
                  WHERE id = ? AND deleted_at IS NULL AND lower(status) = 'terminated'
                  """), let updated = Int64(timestamp) else { return false }
        return updated >= lastEvent
    }

    private func clean(_ value: String) -> String? {
        let text = value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return text.isEmpty ? nil : String(text.prefix(96))
    }

    static func projectName(_ value: String?) -> String? {
        guard let value, !value.isEmpty,
              value.range(of: #"(?i)^(?:[0-9]{4}(?:-[0-9]{2}){5}|tmp|temp|temporaryitems|tmp[._-].*|[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})$"#,
                          options: .regularExpression) == nil else { return nil }
        return value
    }

    private func metadata(_ filename: String, sql: String) -> String? {
        let url = directory.appendingPathComponent(filename)
        if let title = query(url.path, sql: sql) { return title }
        // Closed WAL databases can lack the sidecars needed by a read-only connection.
        let files = FileManager.default
        guard files.fileExists(atPath: url.path),
              ["-wal", "-shm", "-journal"].allSatisfy({ !files.fileExists(atPath: url.path + $0) }) else { return nil }
        return query(url.absoluteString + "?immutable=1", sql: sql)
    }

    private func query(_ path: String, sql: String) -> String? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return nil }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_text(statement, 1, id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { return nil }
        for column in 0..<sqlite3_column_count(statement) {
            if let text = sqlite3_column_text(statement, column), let title = clean(String(cString: text)) {
                return title
            }
        }
        return nil
    }
}
