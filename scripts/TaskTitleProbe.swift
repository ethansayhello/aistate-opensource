import Foundation
import SQLite3

@main
struct TaskTitleProbe {
    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = """
        {"id":"abc","thread_name":"旧标题"}
        {"id":"abc","thread_name":"新标题"}
        {"id":"other","thread_name":"其他任务"}
        """
        try index.write(to: directory.appendingPathComponent("session_index.jsonl"), atomically: true, encoding: .utf8)
        let codex = await TaskTitle(tool: "codex", directory: directory, id: "abc").read()
        precondition(codex == "新标题")
        for tool in ["codebuddy", "workbuddy"] {
            var db: OpaquePointer?
            let file = directory.appendingPathComponent(tool + ".db")
            precondition(sqlite3_open(file.path, &db) == SQLITE_OK)
            let table = tool == "workbuddy" ? "sessions" : "conversations"
            let sql = """
            CREATE TABLE \(table)(id,custom_title,title,deleted_at,runtime_session_id,last_message_at);
            INSERT INTO \(table) VALUES ('abc',' 自定义 标题 ','自动标题',NULL,'runtime',1),
                ('def','','自动标题',NULL,NULL,2), ('gone','','旧任务',1,NULL,3);
            """
            precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
            let source = TaskTitle(tool: tool, directory: directory, id: "abc")
            let missingStatus = await source.wasTerminated(after: 100)
            precondition(!missingStatus)
            if tool == "workbuddy" {
                let update = """
                ALTER TABLE sessions ADD COLUMN status TEXT;
                ALTER TABLE sessions ADD COLUMN updated_at INTEGER;
                UPDATE sessions SET status='working',updated_at=120;
                """
                precondition(sqlite3_exec(db, update, nil, nil, nil) == SQLITE_OK)
                let active = await source.wasTerminated(after: 100)
                precondition(!active)
                precondition(sqlite3_exec(db, "UPDATE sessions SET status='Terminated' WHERE id='abc'", nil, nil, nil) == SQLITE_OK)
                let stopped = await source.wasTerminated(after: 100)
                let resumed = await source.wasTerminated(after: 121)
                let other = await TaskTitle(tool: tool, directory: directory, id: "def").wasTerminated(after: 100)
                precondition(stopped && !resumed && !other)
            }
            sqlite3_close(db)
            for (id, expected) in [("abc", "自定义 标题"), ("def", "自动标题"), ("gone", nil),
                                   ("runtime", tool == "codebuddy" ? "自定义 标题" : nil)] {
                let actual = await TaskTitle(tool: tool, directory: directory, id: id).read()
                precondition(actual == expected)
            }
        }
        precondition(TaskTitle.projectName("2026-12-26-18-59-16") == nil)
        precondition(TaskTitle.projectName("tmp.123") == nil)
        precondition(TaskTitle.projectName("aistate") == "aistate")
        print("Session titles, custom names, deleted records and temporary folders passed")
    }
}
