import Foundation

struct Dashboard: Decodable, Sendable {
    var tools: [SupportedTool] = []
    var instances: [ToolInstance] = []
    var sessions: [TaskSession] = []
    var summaryEnabled = false
    var hookAvailable = false
    var staleAfterMinutes = 30

    var pending: [ToolInstance] { instances.filter { $0.group == .pending } }
}

struct SupportedTool: Decodable, Identifiable, Sendable {
    let id: String
    let name: String
    let defaultDirectory: String?
    let detected: Bool
    let hasSignature: Bool
    let defaultAdded: Bool

    var eligibleForSetup: Bool { detected && hasSignature && !defaultAdded }

    var detectionLabel: String {
        if defaultAdded { return tr("默认目录已添加") }
        if !detected { return tr("未检测到配置目录") }
        return hasSignature ? tr("已检测到配置目录") : tr("目录缺少特征文件")
    }
}

enum ToolGroup: String, Decodable, CaseIterable, Sendable {
    case pending, verified, disabled

    var title: String {
        switch self {
        case .pending: tr("待完成接入")
        case .verified: tr("已验证采集")
        case .disabled: tr("已关闭")
        }
    }
}

struct ToolInstance: Decodable, Identifiable, Sendable {
    let id: String
    let tool: String
    let toolName: String
    let name: String
    let enabled: Bool
    let status: String
    let label: String
    let hint: String
    let detail: String?
    let group: ToolGroup
    let steps: [SetupStep]
    let resolvedPath: String
    let directorySource: String
    let lastEvent: String?
    let hookFile: String
    let hookEvents: [String]
    let verification: String
    let backups: [String]
    let restoreBackup: String?
    let confirmHelp: String
    let adapterVersion: String

    var canRepair: Bool { status != "dir_unavailable" }
    var needsRepair: Bool {
        ["not_hooked", "hook_missing", "error"].contains(status) || verification == "采集程序丢失"
    }
}

struct SetupStep: Decodable, Sendable {
    let title: String
    let detail: String
    let state: String
}

enum TaskState: String, Decodable, Sendable {
    case idle, running, interrupted, completed, error, stale
    case awaitingApproval = "awaiting_approval"
    case waitingReply = "waiting_reply"

    var symbol: String {
        switch self {
        case .idle: "circle"
        case .interrupted: "stop.circle.fill"
        case .running: "bolt.circle.fill"
        case .awaitingApproval: "exclamationmark.circle.fill"
        case .waitingReply: "bubble.left.fill"
        case .completed: "checkmark.circle.fill"
        case .error: "xmark.circle.fill"
        case .stale: "clock.badge.exclamationmark"
        }
    }
}

struct TaskSession: Decodable, Identifiable, Sendable {
    let instanceId: String
    let sessionId: String
    var sessionTitle: String? = nil
    var codexInitialPrompt: Bool?
    var pendingUntilMs: Int64?
    var promptAtMs: Int64?
    var promptTurnId: String?
    var preview: TurnPreview?
    var displayTitle: String {
        sessionTitle ?? TaskTitle.projectName(project) ?? tr("任务 · ") + String(SyncCrypto.opaque(sessionId).prefix(8))
    }
    let toolName: String
    let project: String?
    let state: TaskState
    let label: String
    var source: String? = nil
    var sourceVariant: String? = nil

    var isCodexBackground: Bool {
        TaskVisibility.isCodexBackground(source: source, variant: sourceVariant, project: project)
    }

    let turnStartedAtMs: Int64?
    var completedAtMs: Int64? = nil
    var statusTimeMs: Int64 { state == .completed ? (completedAtMs ?? lastEventAtMs) : lastEventAtMs }
    var completedDurationMs: Int64? = nil
    let lastEventAtMs: Int64
    let toolCalls: Int
    let lastTool: String?
    let approval: Approval?

    var id: [String] { [instanceId, sessionId] }
    var start: Date? { turnStartedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
    var lastEvent: Date { Date(timeIntervalSince1970: Double(lastEventAtMs) / 1000) }
}

struct Approval: Decodable, Sendable {
    let sinceMs: Int64
    let action: String?
    let summary: String?
    let reason: String?
    let files: [String]
    let fileCount: Int
    let destructive: Bool
}

struct ValidatedDirectory: Decodable, Sendable {
    let resolvedPath: String
    let displayName: String
    let warnings: [String]
    let requiresConfirmation: Bool
}

struct AddedInstance: Decodable, Sendable {
    let id: String
}

private struct BridgeError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum Bridge {
    private static func process(_ arguments: [String]) -> Process {
        let process = Process()
        let directory = Bundle.main.executableURL!.deletingLastPathComponent()
        process.executableURL = directory.appendingPathComponent("aistate")
        var environment = ProcessInfo.processInfo.environment
        environment["AISTATE_UI_LANGUAGE"] = Language.code
        process.environment = environment
        process.arguments = arguments
        return process
    }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: data)
    }

    static func request<T: Decodable & Sendable>(
        _ type: T.Type, _ arguments: [String]
    ) async throws -> T {
        try decode(type, from: await run(arguments))
    }

    @discardableResult
    static func run(_ arguments: [String]) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let child = process(arguments)
                let output = Pipe()
                child.standardOutput = output
                child.standardError = output
                child.standardInput = FileHandle.nullDevice
                do {
                    try child.run()
                    let data = try output.fileHandleForReading.readToEnd() ?? Data()
                    child.waitUntilExit()
                    guard child.terminationStatus == 0 else {
                        throw BridgeError(message: String(decoding: data, as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    continuation.resume(returning: data)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func monitor() -> AsyncThrowingStream<Dashboard, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let child = process(["desktop", "monitor", "--parent-stdin"])
            let output = Pipe()
            let lifetime = Pipe()
            child.standardOutput = output
            child.standardError = output
            child.standardInput = lifetime
            do {
                try child.run()
            } catch {
                continuation.finish(throwing: error)
                return
            }
            continuation.onTermination = { _ in
                try? lifetime.fileHandleForWriting.close()
            }
            DispatchQueue.global(qos: .utility).async {
                var pending = Data()
                do {
                    while true {
                        let chunk = output.fileHandleForReading.availableData
                        if chunk.isEmpty { break }
                        pending.append(chunk)
                        while let end = pending.firstIndex(of: 10) {
                            let line = pending.prefix(upTo: end)
                            let snapshot: Dashboard
                            do {
                                snapshot = try decode(Dashboard.self, from: Data(line))
                            } catch {
                                let message = String(decoding: line, as: UTF8.self)
                                throw BridgeError(message: message.hasPrefix("错误") || message.hasPrefix("Error:")
                                    ? message : (Language.english ? "Could not read local status: \(error.localizedDescription)" : "无法读取本地状态：\(error.localizedDescription)"))
                            }
                            continuation.yield(snapshot)
                            pending.removeSubrange(...end)
                        }
                    }
                    child.waitUntilExit()
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }
}

// The bundled CLI also serves Chinese command-line users. Localize its UI diagnostics here.
func collectorMessage(_ message: String) -> String {
    guard Language.english else { return message }
    var detail = message
    if detail.hasPrefix("错误：") { detail.removeFirst(3) }
    for (prefix, label) in [
        ("缺少事件：", "Missing events: "),
        ("这些事件的 Hook 被改动：", "Modified hooks: ")
    ] where detail.hasPrefix(prefix) {
        return label + detail.dropFirst(prefix.count).replacingOccurrences(of: "、", with: ", ")
    }
    return tr(detail)
}
