import Foundation
import CryptoKit

@main
struct PreviewProbe {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = "018cc251-f400-7b40-9c2b-123456789012"
        let reader = TurnReader()
        for tool in ["codex", "workbuddy", "codebuddy"] {
            let source = TaskTitle(tool: tool, directory: root.appendingPathComponent(tool), id: id)
            let codex = tool == "codex"
            let path = codex ? "sessions/2024/01/01/rollout-test-\(id)_\(UUID().uuidString).jsonl" : "projects/test/\(id).jsonl"
            let url = source.directory.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let created = Int64("018cc251f400", radix: 16)!
            let prompt = created + 1300
            let pending = await reader.provisionalDeadline(source, prompt: prompt, now: prompt + 6000)
            precondition(pending == (codex ? prompt + 16000 : nil))
            let timeout = await reader.provisionalDeadline(source, prompt: prompt, now: prompt + 16000)
            let old = await reader.provisionalDeadline(source, prompt: created + 6000, now: created + 6000)
            precondition(timeout == nil && old == nil)
            try Data().write(to: url)
            let saved = await reader.provisionalDeadline(source, prompt: prompt, now: prompt + 6100)
            precondition(saved == nil)
            let query = tool == "workbuddy" ? "<user_query>本轮</user_query>" : "本轮"
            let lines = codex ? """
            {"payload":{"type":"task_started","turn_id":"other"}}
            {"payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"旧请求"}]}}
            {"type":"turn_context","payload":{"turn_id":"abc"}}
            {"payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"本轮"}]}}
            {"payload":{"type":"message","role":"assistant","phase":"commentary","content":[{"type":"output_text","text":"过程"}]}}
            """ : """
            {"type":"message","sessionId":"\(id)","role":"user","timestamp":10000,"content":[{"type":"input_text","text":"<system-reminder>不显示"},{"type":"input_text","text":"\(query)"}]}
            {"type":"message","sessionId":"\(id)","role":"assistant","status":"incomplete","timestamp":11000,"content":[{"type":"output_text","text":"过程"}]}
            """
            try (lines+"\n").write(to: url, atomically: true, encoding: .utf8)
            let active = await reader.read(source, start: 10000, turn: "abc", completed: nil)
            precondition(active == TurnPreview(query: "本轮", reply: nil))
            let answer = codex ? #"{"payload":{"type":"task_complete","turn_id":"abc","last_agent_message":"结果"}}"#
                : #"{"type":"message","sessionId":"\#(id)","role":"assistant","status":"completed","timestamp":12000,"content":[{"type":"output_text","text":"结果"}]}"#
            try (lines+"\n"+answer+"\n").write(to: url, atomically: true, encoding: .utf8)
            let final = await reader.read(source, start: 10000, turn: "abc", completed: 12010)
            precondition(final == TurnPreview(query: "本轮", reply: "结果"))
            let other = await reader.read(source, start: 40000, turn: "next", completed: nil)
            precondition(other == nil)
        }
        let key = SymmetricKey(size: .bits256)
        let detail = ActivityDetail(rows: [
            .init(title: "private question", tool: "Codex", phase: "waiting_reply"),
            .init(title: "private task", tool: "WorkBuddy", phase: "running")
        ], more: 1, query: "private question", tool: "Codex", project: "title", action: nil)
        let named = ActivityDetail(taskName: "任务名", query: "用户请求", tool: "Codex", project: "aistate", action: nil)
        precondition(named.heading(watch: false, previews: true, hidden: false) == "任务名")
        precondition(named.heading(watch: true, previews: true, hidden: false) == "用户请求")
        precondition(named.heading(watch: false, previews: false, hidden: false) == "aistate")
        precondition(named.heading(watch: true, previews: true, hidden: true) == nil)
        precondition(detail.heading(watch: false, previews: true, hidden: false) == "private question")
        let row = ActivityDetail.Row(title: "请求", tool: "Codex", phase: "running", taskName: "任务")
        precondition(row.heading(watch: true) == "请求" && row.heading(watch: false) == "任务")
        let sealed = try SyncCrypto.seal(detail, master: key, purpose: "activity", binding: "pair|focus")
        precondition(sealed.count <= 1200 && !sealed.contains("private"))
        let opened = try SyncCrypto.open(ActivityDetail.self, sealed, master: key, purpose: "activity", binding: "pair|focus")
        precondition(opened.rows?.map { $0.phase } == ["waiting_reply", "running"] && opened.more == 1)
        let legacy = try SyncCodec.decode(ActivityDetail.self, Data(#"{"tool":"Codex","project":"old title"}"#.utf8))
        precondition(legacy.rows == nil && legacy.project == "old title")
        var item = SyncedSession(id: "example", instance: nil, tool: "Codex", project: "title", state: "completed",
                                 started: 1, updated: 2, calls: 1, lastTool: nil, approval: nil, timeline: [])
        let preview = TurnPreview(query: "private query", reply: "private answer")
        item.setPreview(preview, key: key, previous: nil)
        let wire = try SyncCodec.encode(WatchSnapshot(machine: "test", revision: 2, computer: "Mac", sessions: [item]))
        let admin = try SyncCodec.encode(AdminTask(item))
        for data in [wire,admin] { precondition(!String(decoding: data, as: UTF8.self).contains("private")) }
        let restored = try SyncCodec.decode(WatchSnapshot.self, wire).sessions[0]
        precondition(restored.preview(key: key) == preview)
        precondition(restored.preview(key: SymmetricKey(size: .bits256)) == nil)
        item.setPreview(preview, key: key, previous: restored)
        precondition(item == restored)
        precondition(TurnReader.clean("密码：example", limit: 100) == "[•••]")
        precondition(String(repeating:"编", count:200).excerpt(480).utf8.count <= 480)
        print("Three-tool turn isolation, final-only output, redaction and encrypted Watch preview passed")
    }
}
