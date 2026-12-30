import Foundation

// One cursor per session. Never persist transcripts, tool inputs, or intermediate output.
actor TurnReader {
    static let shared = TurnReader()
    private struct Cursor {
        let file: URL
        let start: Int64
        var offset: UInt64 = 0
        var matched = false
        var query: String?
        var final: String?
        var finalTime: Int64?
    }
    private var cursors: [String: Cursor] = [:]
    func clear() { cursors.removeAll() }

    // Check only file metadata, including when sharing previews is disabled.
    // A missing transcript alone never permanently classifies a task as internal.
    func provisionalDeadline(_ source: TaskTitle, prompt: Int64, now: Int64) -> Int64? {
        guard source.tool == "codex", UUID(uuidString: source.id) != nil,
              source.id.dropFirst(14).first == "7",
              let created = Int64(source.id.replacingOccurrences(of: "-", with: "").prefix(12), radix: 16),
              prompt >= created, prompt - created <= 5_000,
              now >= prompt, now - prompt < 16_000,
              FileManager.default.isReadableFile(atPath: source.directory.appendingPathComponent("sessions").path),
              files(source).isEmpty else { return nil }
        return prompt + 16_000
    }

    private func files(_ source: TaskTitle) -> [URL] {
        let fm = FileManager.default
        let root = source.directory.appendingPathComponent(source.tool == "codex" ? "sessions" : "projects")
            .resolvingSymlinksInPath()
        let id = source.id
        guard UUID(uuidString: id) != nil else { return [] }
        func entries(_ dir: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey],
                                         options: [.skipsHiddenFiles])) ?? []
        }
        let urls: [URL]
        if source.tool == "codex" {
            // Codex UUIDv7 contains the original thread date. Include neighboring dates for time zones.
            guard let ms = UInt64(id.replacingOccurrences(of: "-", with: "").prefix(12), radix: 16) else { return [] }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy/MM/dd"
            urls = [-1, 0, 1].flatMap { delta -> [URL] in
                let day = Date(timeIntervalSince1970: Double(ms)/1000 + Double(delta)*86400)
                return entries(root.appendingPathComponent(formatter.string(from: day))).filter { file in
                    let name = file.deletingPathExtension().lastPathComponent
                    guard file.pathExtension == "jsonl", name.hasPrefix("rollout-") else { return false }
                    let parts = name.split(separator: "_")
                    return parts.first?.hasSuffix("-" + id) == true &&
                        (parts.count == 1 || (parts.count == 2 && UUID(uuidString: String(parts[1])) != nil))
                }
            }
        } else {
            urls = entries(root).map { $0.appendingPathComponent(id + ".jsonl") }
        }
        return urls.filter { url in
            fm.fileExists(atPath: url.path) && url.resolvingSymlinksInPath().path.hasPrefix(root.path + "/") &&
            (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.sorted { a,b in
            let date: (URL) -> Date = { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
            return date(a) > date(b)
        }
    }

    static func clean(_ raw: String, limit: Int) -> String? {
        var text = (raw.components(separatedBy: "<oai-mem-citation>").first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains("-----BEGIN "), !text.contains("<think>") else { return nil }
        let secrets = [
            #"(?i)(?:https?://)[^ /]+:[^ /]+@[^ /]+"#,
            #"(?i)\b(?:sk|rk|pk)[-_][\w-]{12,}"#,
            #"(?i)\b(?:\d{1,3}\.){3}\d{1,3}\b"#,
            #"(?i)(?:bearer\s+|sk-|gh[pousr]_|github_pat_|AKIA)[\w./+=-]{8,}"#,
            #"(?i)(?:password|passwd|api[_-]?key|authorization|token|secret|密码|密钥)\s*["']?\s*[:=：]\s*["']?[^\s"',;]+"#,
            #"[\w.+-]+@[\w.-]+\.[a-zA-Z]{2,}"#,
            #"/Users/[^/\s]+"#
        ]
        for pattern in secrets {
            text = text.replacingOccurrences(of: pattern, with: "[•••]", options: .regularExpression)
        }
        return text.excerpt(limit)
    }

    private func text(_ value: Any?, kind: String) -> String? {
        guard let parts = value as? [[String: Any]] else { return nil }
        let lines = parts.compactMap { part -> String? in
            guard part["type"] as? String == kind, var line = part["text"] as? String else { return nil }
            line = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if kind == "input_text" {
                if let r = line.range(of: "<user_query>"), let end = line.range(of: "</user_query>", range: r.upperBound..<line.endIndex) {
                    return String(line[r.upperBound..<end.lowerBound])
                }
                if line.hasPrefix("<") || line.hasPrefix("# AGENTS.md instructions") { return nil }
                if let marker = line.range(of: "## My request:", options: .backwards) { line = String(line[marker.upperBound...]) }
            }
            return line
        }
        return Self.clean(lines.joined(separator: "\n"), limit: kind == "input_text" ? 480 : 1800)
    }

    func read(_ source: TaskTitle, start: Int64, turn: String?, completed: Int64?) -> TurnPreview? {
        let codex = source.tool == "codex"
        guard ["codex", "codebuddy", "workbuddy"].contains(source.tool) else { return nil }
        let key = source.directory.path + "/" + source.id
        var prior = cursors[key]
        if prior?.start != start { prior = nil }
        if let prior, prior.query != nil, completed == nil { return result(prior, nil) }
        guard let url = files(source).first,
              url.resolvingSymlinksInPath().path.hasPrefix(source.directory.resolvingSymlinksInPath().path + "/"),
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        if let old = prior, old.file != url {
            prior = Cursor(file: url, start: start, matched: old.matched, query: old.query)
        }
        defer { try? handle.close() }
        var c = prior ?? Cursor(file: url, start: start)
        guard let end = try? handle.seekToEnd() else { return nil }
        if end < c.offset { c = Cursor(file: url, start: start) }
        let begin = max(c.offset, end > 8_388_608 ? end - 8_388_608 : 0)
        guard (try? handle.seek(toOffset: begin)) != nil,
              let data = try? handle.read(upToCount: Int(end - begin)) else {
            return result(c, completed)
        }
        var lines = data.split(separator: 10)
        if begin > c.offset && !lines.isEmpty { lines.removeFirst() }
        c.offset = begin + UInt64(data.lastIndex(of: 10).map { $0 + 1 } ?? 0)
        if data.last != 10 && !lines.isEmpty { lines.removeLast() }
        for line in lines where line.count < 512_000 {
            let header = String(decoding: line.prefix(500), as: UTF8.self)
            guard header.contains("\"turn_context\"") || header.contains("\"message\"") || header.contains("\"task_started\"") || header.contains("\"task_complete\""),
                  let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if codex {
                guard let payload = record["payload"] as? [String: Any] else { continue }
                let type = payload["type"] as? String
                if type == "task_started" || record["type"] as? String == "turn_context" {
                    c.matched = turn != nil && payload["turn_id"] as? String == turn
                } else if c.matched && type == "message" {
                    if payload["role"] as? String == "user", let q = text(payload["content"], kind: "input_text") {
                        c.query = q
                        c.final = nil
                    } else if payload["role"] as? String == "assistant", payload["phase"] as? String == "final_answer" {
                        if let answer = text(payload["content"], kind: "output_text") { c.final = answer }
                    }
                } else if type == "task_complete", turn != nil, payload["turn_id"] as? String == turn,
                          let answer = payload["last_agent_message"] as? String {
                    c.final = Self.clean(answer, limit: 1800) ?? c.final
                }
            } else {
                guard record["sessionId"] as? String == source.id, record["type"] as? String == "message",
                      let ts = record["timestamp"] as? Int64, ts >= start - 2000 else { continue }
                if record["role"] as? String == "user", let q = text(record["content"], kind: "input_text") {
                    c.matched = ts <= start + 5000
                    if c.matched { c.query = q; c.final = nil }
                } else if c.matched, record["role"] as? String == "assistant", record["status"] as? String == "completed" {
                    c.final = text(record["content"], kind: "output_text")
                    c.finalTime = ts
                }
            }
        }
        if cursors.count >= 48 { cursors.removeAll() }
        cursors[key] = c
        return result(c, completed)
    }

    private func result(_ c: Cursor, _ completed: Int64?) -> TurnPreview? {
        guard let query = c.query else { return nil }
        let reply = completed.flatMap { end in
            c.finalTime.map { abs($0 - end) <= 10_000 } == false ? nil : c.final
        }
        return TurnPreview(query: query, reply: reply)
    }
}
