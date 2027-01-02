import CryptoKit
import Foundation
import Security

struct SyncError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum SyncCodec {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }
}

struct Credential: Codable, Sendable {
    let device: String
    let token: String
}

struct PairedDevice: Codable, Identifiable, Sendable {
    let id: String
    let relay: URL
    let keyData: Data
    let name: String
    var key: SymmetricKey { SymmetricKey(data: keyData) }
}

enum SyncVault {
    private static let service = "com.aistate.sync.v1" + Relay.namespace
    private static var query: [String: Any] {
        var result: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                     kSecAttrService as String: service]
        if let group = Bundle.main.object(forInfoDictionaryKey: "AIStateKeychainGroup") as? String,
           !group.isEmpty, !group.contains("$(") {
            result[kSecAttrAccessGroup as String] = group
        }
        return result
    }

    static func read<T: Decodable>(_ type: T.Type, key: String) throws -> T? {
        var request = query
        request[kSecAttrAccount as String] = key
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw keychainError(status) }
        return try SyncCodec.decode(type, data)
    }

    static func write<T: Encodable>(_ value: T, key: String) throws {
        var request = query
        request[kSecAttrAccount as String] = key
        let data = try SyncCodec.encode(value)
        var status = SecItemUpdate(request as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            request[kSecValueData as String] = data
            #if os(watchOS)
            request[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            #elseif !os(macOS)
            request[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            #endif
            status = SecItemAdd(request as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw keychainError(status) }
    }

    private static func keychainError(_ status: OSStatus) -> SyncError {
        SyncError(message: (Language.english ? "Could not access Keychain (\(status))" : "无法访问设备钥匙串（\(status)）"))
    }
}

struct Relay: Sendable {
    #if AISTATE_STAGING
    static let namespace = ".test"
    #else
    static let namespace = ""
    #endif

    static let defaultAddress: String = {
        #if AISTATE_PROBE
        let host = ProcessInfo.processInfo.environment["AISTATE_RELAY_HOST"]
        #else
        let host = Bundle.main.object(forInfoDictionaryKey: "AIStateRelayHost") as? String
        #endif
        guard let host, !host.isEmpty else { return "http://127.0.0.1:8787" }
        #if AISTATE_STAGING
        return "https://\(host)/test"
        #else
        return "https://\(host)"
        #endif
    }()
    let url: URL

    init(_ address: String) throws {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        #if AISTATE_STAGING
        guard address == Self.defaultAddress else {
            throw SyncError(message: tr("无法安全连接云端，请检查配对链接。"))
        }
        #endif
        guard let parts = URLComponents(string: address),
              let hostname = parts.host, !hostname.isEmpty,
              parts.path.isEmpty || parts.path == "/" || address == Self.defaultAddress, parts.query == nil, parts.fragment == nil,
              parts.user == nil, parts.password == nil,
              parts.scheme == "https" || (parts.scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(hostname)),
              let final = parts.url else {
            throw SyncError(message: tr("无法安全连接云端，请检查配对链接。"))
        }
        self.url = final
    }

    private static let network: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 26
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }()

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    struct ResultFlag: Decodable, Sendable { let ok: Bool }
    struct Invite: Decodable, Sendable { let pairing: String; let expiry: Int64 }
    struct JoinBody: Encodable, Sendable { let publicKey: String; let proof: String }
    struct JoinStatus: Decodable, Sendable {
        let phone: String?
        let publicKey: String?
        let proof: String?
        let confirmation: String?
    }
    struct Inbox: Decodable, Sendable {
        let messages: [Envelope]
        let pairs: [String]
        let diagnostics: [LinkDiagnostic]?
    }
    struct DiagnosticResult: Decodable, Sendable { let ack: String? }
    struct Peers: Decodable, Sendable { let pairs: [String] }
    struct Sent: Decodable, Sendable { let sequence: Int64 }
    struct PushToken: Encodable, Sendable {
        let kind: String
        let token: String?
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(kind, forKey: .kind)
            try c.encode(token, forKey: .token)
        }
        private enum Keys: String, CodingKey { case kind, token }
    }
    private struct Failure: Decodable { let error: String }

    func socket(credential: Credential, since: [String: Int64], desktop: Bool = false) throws -> URLSessionWebSocketTask {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        parts.scheme = parts.scheme == "https" ? "wss" : "ws"
        parts.path = (url.path == "/" ? "" : url.path) + (desktop ? "/v1/desktop/ws" : "/v1/ws")
        if !desktop {
            parts.queryItems = [URLQueryItem(name: "since", value: String(decoding: try SyncCodec.encode(since), as: UTF8.self))]
        }
        guard let endpoint = parts.url else { throw SyncError(message: tr("无法连接云端，请检查配对链接。")) }
        var request = URLRequest(url: endpoint, timeoutInterval: 45)
        request.setValue("Bearer \(credential.device).\(credential.token)", forHTTPHeaderField: "Authorization")
        let task = Self.network.webSocketTask(with: request)
        task.maximumMessageSize = 512 * 1024
        return task
    }

    func request<T: Decodable>(
        _ type: T.Type, _ path: String, method: String = "GET", credential: Credential? = nil,
        body: Data? = nil, query: [URLQueryItem] = []
    ) async throws -> T {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        parts.path = (url.path == "/" ? "" : url.path) + "/v1/" + path
        if !query.isEmpty { parts.queryItems = query }
        guard let endpoint = parts.url else { throw SyncError(message: tr("无法连接云端，请检查配对链接。")) }
        var request = URLRequest(url: endpoint)
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let credential {
            request.setValue("Bearer \(credential.device).\(credential.token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await Self.network.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SyncError(message: tr("云端响应异常，请稍后重试。")) }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? SyncCodec.decode(Failure.self, data))?.error ?? "HTTP \(http.statusCode)"
            throw SyncError(message: (Language.english ? "Cloud request failed (\(message))" : "云端请求失败（\(message)）"))
        }
        return try SyncCodec.decode(type, data)
    }

    // Pairing and launch reporting can request the same credential concurrently.
    @MainActor private static var registrations: [URL: Task<Credential, Error>] = [:]

    @MainActor func credential(platform: String) async throws -> Credential {
        let slot = "identity:" + url.absoluteString
        if let saved = try SyncVault.read(Credential.self, key: slot) { return saved }
        if let task = Self.registrations[url] { return try await task.value }
        let task = Task {
            let registered = try await request(Credential.self, "devices", method: "POST",
                                               body: SyncCodec.encode(["platform": platform]))
            try SyncVault.write(registered, key: slot)
            return registered
        }
        Self.registrations[url] = task
        defer { Self.registrations[url] = nil }
        return try await task.value
    }

    func authenticate(_ path: String, credential: Credential) async throws -> ResultFlag {
        try await request(ResultFlag.self, path, method: "DELETE", credential: credential)
    }
}

// Startup is separate from foreground time. No task metadata is included.
@MainActor
final class ForegroundUsage {
    private struct Interval: Encodable { let start: Int64; let end: Int64 }
    private var timer: Task<Void, Never>?
    private var last: Int64?
    private var targets: [URL: Credential] = [:]
    private var supported = Set<URL>()
    private var sending: Task<Void, Never>?

    private var starting: [URL: Task<Void, Never>] = [:]

    // Separate installation IDs for different services. Generate before the
    // first network request, including when the app starts offline.
    static func anonymousID(for url: URL) throws -> String {
        let slot = "usage-installation:" + url.absoluteString
        if let saved = try SyncVault.read(String.self, key: slot) { return saved }
        let value = UUID().uuidString
        try SyncVault.write(value, key: slot)
        return value
    }

    func configure(_ peers: [PairedDevice], platform: String) {
        var urls = Set(peers.map(\.relay))
        #if targetEnvironment(simulator) && !AISTATE_STAGING
        let address = ProcessInfo.processInfo.environment["AISTATE_DAILY_RELAY"]
        #else
        let address: String? = Relay.defaultAddress
        #endif
        if urls.isEmpty, let address, let relay = try? Relay(address) { urls.insert(relay.url) }
        for url in Array(starting.keys) where !urls.contains(url) {
            starting.removeValue(forKey: url)?.cancel()
        }
        configure(targets.filter { urls.contains($0.key) })
        for url in urls where starting[url] == nil && targets[url] == nil {
            guard let relay = try? Relay(url.absoluteString) else { continue }
            starting[url] = Task { [weak self] in
                var delay = 15
                while !Task.isCancelled {
                    do {
                        let id = try Self.anonymousID(for: url)
                        let available = try await relay.request(Relay.ResultFlag.self, "usage/capabilities")
                        guard available.ok, !Task.isCancelled else { return }
                        let identity = try await relay.credential(platform: platform)
                        try Task.checkCancellation()
                        let response = try await relay.request(Relay.ResultFlag.self, "usage/launch",
                            method: "POST", credential: identity, body: SyncCodec.encode(["anonymousID": id]))
                        guard response.ok, !Task.isCancelled, let self else { return }
                        self.starting[url] = nil
                        self.configure(self.targets.merging([url: identity]) { _, new in new })
                        return
                    } catch {
                        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                        delay = min(delay * 2, 1800)
                    }
                }
            }
        }
    }

    func configure(_ credentials: [URL: Credential]) {
        guard targets.mapValues(\.device) != credentials.mapValues(\.device) else { return }
        targets = credentials
        supported.removeAll()
        if last != nil { last = SyncUI.now; sample() }
    }

    func setActive(_ active: Bool) {
        guard active != (last != nil) else { return }
        if !active {
            timer?.cancel()
            timer = nil
            sample()
            last = nil
            return
        }
        last = SyncUI.now
        sample()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let self else { return }
                self.sample()
            }
        }
    }

    private func sample() {
        let now = SyncUI.now
        guard let start = last else { return }
        last = now
        guard !targets.isEmpty, now >= start, now - start <= 65_000,
              let body = try? SyncCodec.encode(Interval(start: start, end: now)) else { return }
        let previous = sending
        sending = Task { [weak self, targets] in
            await previous?.value
            for (url, identity) in targets {
                guard let self, self.targets[url]?.device == identity.device,
                      let relay = try? Relay(url.absoluteString) else { continue }
                if !self.supported.contains(url) {
                    guard let response = try? await relay.request(Relay.ResultFlag.self, "usage", credential: identity),
                          response.ok else { continue }
                    self.supported.insert(url)
                }
                _ = try? await relay.request(Relay.ResultFlag.self, "usage", method: "POST", credential: identity, body: body)
            }
        }
    }
}

struct PairLink: Sendable {
    let relay: Relay
    let id: String
    let key: Data
    let secret: Data

    init(relay: Relay, id: String, key: Data, secret: Data) {
        self.relay = relay
        self.id = id
        self.key = key
        self.secret = secret
    }

    init(_ text: String) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URLComponents(string: text), url.scheme == "aistate", url.host == "pair",
              let fragment = url.fragment, let secret = Data(base64Encoded: fragment), secret.count == 32 else {
            throw SyncError(message: tr("配对二维码无效"))
        }
        let parameters = url.queryItems ?? []
        func parameter(_ name: String) -> String? {
            let fields = parameters.filter { $0.name == name }
            return fields.count == 1 ? fields[0].value : nil
        }
        guard let address = parameter("r"), let id = parameter("p"),
              id.range(of: #"^[A-Za-z0-9_-]{24}$"#, options: .regularExpression) != nil,
              let encoded = parameter("pk"), let key = Data(base64Encoded: encoded), key.count == 65 else {
            throw SyncError(message: tr("配对二维码缺少有效参数"))
        }
        self.init(relay: try Relay(address), id: id, key: key, secret: secret)
    }

    var url: URL {
        var parts = URLComponents()
        parts.scheme = "aistate"
        parts.host = "pair"
        parts.queryItems = [
            URLQueryItem(name: "r", value: relay.url.absoluteString),
            URLQueryItem(name: "p", value: id),
            URLQueryItem(name: "pk", value: key.base64EncodedString())
        ]
        parts.fragment = secret.base64EncodedString()
        return parts.url!
    }

    func derive(using local: P256.KeyAgreement.PrivateKey, peer: Data) throws -> SymmetricKey {
        let other = try P256.KeyAgreement.PublicKey(x963Representation: peer)
        return try local.sharedSecretFromKeyAgreement(with: other).hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: secret, sharedInfo: Data("aistate/v1/pair/\(id)".utf8), outputByteCount: 32
        )
    }

    func verificationCode(key: SymmetricKey) -> String {
        Self.verificationCode(id: id, key: key)
    }

    static func verificationCode(id: String, key: SymmetricKey) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data("aistate/v1/code/\(id)".utf8), using: key)
        let number = mac.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        return String(format: "%06d", number % 1_000_000)
    }
}

enum SyncCrypto {
    static func random(_ count: Int) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, buffer.count, &buffer)
        guard status == errSecSuccess else { throw SyncError(message: tr("无法生成随机数据")) }
        return Data(buffer)
    }

    static func key(_ master: SymmetricKey, purpose: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: master, info: Data("aistate/v1/\(purpose)".utf8), outputByteCount: 32)
    }

    static func seal<T: Encodable>(_ payload: T, master: SymmetricKey, purpose: String, binding: String) throws -> String {
        let box = try AES.GCM.seal(SyncCodec.encode(payload), using: key(master, purpose: purpose),
                                   authenticating: Data("aistate/v1|\(purpose)|\(binding)".utf8))
        guard let bytes = box.combined else { throw SyncError(message: tr("无法封装加密消息")) }
        return bytes.base64EncodedString()
    }

    static func open<T: Decodable>(_ type: T.Type, _ text: String, master: SymmetricKey,
                                  purpose: String, binding: String) throws -> T {
        try openDerived(type, text, key: key(master, purpose: purpose), purpose: purpose, binding: binding)
    }

    static func openDerived<T: Decodable>(_ type: T.Type, _ text: String, key: SymmetricKey,
                                         purpose: String, binding: String) throws -> T {
        guard let bytes = Data(base64Encoded: text) else { throw SyncError(message: tr("加密消息无效")) }
        let box = try AES.GCM.SealedBox(combined: bytes)
        let plaintext = try AES.GCM.open(box, using: key,
                                          authenticating: Data("aistate/v1|\(purpose)|\(binding)".utf8))
        return try SyncCodec.decode(type, plaintext)
    }

    static func opaque(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

struct PairProof: Codable, Sendable { let device: String; let name: String }

struct Envelope: Codable, Sendable {
    let pair: String
    let id: String
    let sequence: Int64
    let ct: String
    let activity: ActivityState?

    var binding: String { "\(pair)|\(id)|\(sequence)" }
}

struct LinkDiagnostic: Codable, Sendable, Identifiable {
    let pair: String
    let id: String
    let ct: String

    var path: String { "diagnostics/\(pair)/\(id)" }
    var binding: String { "\(pair)|\(id)" }
}

struct LinkProbe: Codable, Sendable, Equatable { let nonce: String }

// Bounded management metadata, separate from the encrypted task body.
// Older relays reject unknown phases. Keep the precise result inside the encrypted snapshot.
extension SyncedSession {
    var relayPhase: String { state == "interrupted" ? "idle" : state }
    var isLive: Bool { ["running", "waiting_reply", "awaiting_approval"].contains(state) }

    static func activityFocus(in sessions: [SyncedSession]) -> SyncedSession? {
        // The UI groups tasks by tool. Its first row may be an older completion.
        sessions.first(where: \.isLive) ?? sessions.filter { $0.state != "idle" }.max { $0.updated < $1.updated }
    }

    // A missing, interrupted or expired target should open the task list.
    static func activityPath(_ id: String?, in visible: [String: [SyncedSession]]) -> [String] {
        guard let id, visible.values.joined().contains(where: {
            $0.id == id && $0.state != "interrupted" && $0.isVisible(at: SyncUI.now)
        }) else { return [] }
        return [id]
    }
}

struct AdminTask: Codable, Sendable {
    let focus: String
    let tool: String
    let title: String
    let phase: String
    let calls: Int
    var run: String?

    init(_ session: SyncedSession) {
        focus = session.id
        tool = session.tool.lowercased()
        title = String((session.project ?? session.tool).prefix(96))
        phase = session.relayPhase
        calls = session.calls
    }
}

struct SendEnvelope: Codable, Sendable {
    var tasks: [AdminTask]? = nil
    let pair: String
    let id: String
    let sequence: Int64
    let ct: String
    let activity: ActivityState?
    let notice: SyncNotice?
    let approvalNotices: [SyncNotice]
    var taskNotices: [SyncNotice]? = nil
}

// Never put a custom display name, path or project in the notification payload.
enum NoticeTool: String, Codable, Sendable {
    case codex = "Codex", workBuddy = "WorkBuddy", codeBuddy = "CodeBuddy"

    init?(source: String?) {
        switch source?.lowercased() {
        case "codex": self = .codex
        case "workbuddy": self = .workBuddy
        case "codebuddy": self = .codeBuddy
        default: return nil
        }
    }
}

struct SyncNotice: Codable, Sendable {
    var tool: NoticeTool?
    let type: String
    let focus: String
    let encryptedPreview: String?
    let identifier: String?
    let createdAt: Int64?
    let groupCount: Int?

    init(type: String, focus: String, encryptedPreview: String? = nil, identifier: String? = nil,
         createdAt: Int64? = nil, groupCount: Int? = nil, tool: NoticeTool? = nil) {
        self.tool = tool
        self.type = type
        self.focus = focus
        self.encryptedPreview = encryptedPreview
        self.identifier = identifier
        self.createdAt = createdAt
        self.groupCount = groupCount
    }
}

struct WatchApprovalPreview: Codable, Sendable {
    let tool: String
    let project: String?
    let approval: SyncedApproval
}

struct Snapshot: Codable, Sendable {
    let version: Int
    let computer: String
    let sentAt: Int64
    let sessions: [SyncedSession]
    // Phone list only. Never used for alerts, widgets or the active task count.
    var completedHistory: [SyncedSession]? = nil

    func phoneSessions(at now: Int64, minutes: Int) -> [SyncedSession] {
        var seen = Set<String>()
        let items = sessions + (completedHistory ?? []).filter { $0.state == "completed" }
        return items.filter {
            seen.insert($0.id).inserted &&
                TaskVisibility.visible(until: $0.phoneDeadline(minutes: minutes), at: now)
        }
    }
}

enum CompletionWindow {
    static let options = [5, 30, 60, 360, 720, 1440, 4320, 10080]
    static let maximum = 10080
    static func normalized(_ minutes: Int) -> Int { options.contains(minutes) ? minutes : 1440 }
}

// Epoch milliseconds, based on the source event rather than delivery or launch time.
enum TaskVisibility {
    // Old hooks only recorded the last directory component. A classified workspace
    // takes precedence over that fallback, including user projects named memories.
    static func isCodexBackground(source: String?, variant: String?, project: String?) -> Bool {
        guard source == "codex" else { return false }
        return variant == "internal" || (variant == nil && project == "memories")
    }

    static func deadline(_ state: String, updated: Int64, staleAfterMinutes: Int = 30) -> Int64? {
        let minutes: Int
        switch state {
        case "idle": return .min
        case "completed", "interrupted": minutes = 5
        case "error": minutes = 30
        case "stale": minutes = min(1440, max(1, staleAfterMinutes)) + 10
        default: return nil
        }
        let (end, overflow) = updated.addingReportingOverflow(Int64(minutes) * 60_000)
        return overflow ? .max : end
    }

    static func visible(until deadline: Int64?, at now: Int64) -> Bool {
        deadline.map { now < $0 } ?? true
    }
}

// One wake-up per transition, including when there is no new network traffic.
@MainActor
final class VisibilityTimer {
    private var timer: Task<Void, Never>?

    func schedule(_ deadlines: [Int64], at now: Int64, refresh: @escaping @MainActor () -> Void) {
        timer?.cancel()
        timer = nil
        guard let next = deadlines.filter({ $0 > now }).min() else { return }
        timer = Task {
            do { try await Task.sleep(for: .milliseconds(min(next - now, 86_400_000))) }
            catch { return }
            refresh()
        }
    }
}

struct TurnPreview: Codable, Hashable, Sendable {
    let query: String
    let reply: String?
}

extension String {
    func excerpt(_ maxBytes: Int) -> String {
        guard utf8.count > maxBytes else { return self }
        var count = 0
        return String(prefix { c in
            count += c.utf8.count
            return count <= maxBytes - 3
        }) + "…"
    }
}

struct SyncedSession: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let instance: String?
    let tool: String
    let project: String?
    let state: String
    let started: Int64?
    let updated: Int64
    let calls: Int
    let lastTool: String?
    let approval: SyncedApproval?
    let timeline: [SessionUpdate]

    // Older snapshots use the original 30-minute inactivity threshold.
    var staleAfterMinutes: Int? = nil
    // Keep content encrypted even in the phone cache and WCSession context.
    var sealedPreview: String? = nil

    var previewBinding: String { "\(id)|\(updated)" }

    func preview(key: SymmetricKey) -> TurnPreview? {
        guard let sealedPreview else { return nil }
        return try? SyncCrypto.open(TurnPreview.self, sealedPreview, master: key,
                                    purpose: "turn-preview", binding: previewBinding)
    }

    mutating func setPreview(_ content: TurnPreview, key: SymmetricKey, previous: SyncedSession?) {
        if let previous, previous.previewBinding == previewBinding, previous.preview(key: key) == content {
            sealedPreview = previous.sealedPreview
        } else {
            sealedPreview = try? SyncCrypto.seal(content, master: key, purpose: "turn-preview", binding: previewBinding)
        }
    }

    func phoneDeadline(minutes: Int) -> Int64? {
        guard state == "completed" else { return visibilityDeadline }
        let (end, overflow) = updated.addingReportingOverflow(Int64(CompletionWindow.normalized(minutes)) * 60_000)
        return overflow ? .max : end
    }

    var visibilityDeadline: Int64? {
        TaskVisibility.deadline(state, updated: updated, staleAfterMinutes: staleAfterMinutes ?? 30)
    }

    func isVisible(at now: Int64) -> Bool {
        TaskVisibility.visible(until: visibilityDeadline, at: now)
    }

    var label: String { SyncUI.label(state) }
}

struct SessionUpdate: Codable, Hashable, Sendable {
    let at: Int64
    let state: String
    let tool: String?
}

struct SyncedApproval: Codable, Hashable, Sendable {
    let since: Int64
    let action: String?
    let summary: String?
    let reason: String?
    let files: [String]
    let count: Int
    let destructive: Bool
}

struct ActivityState: Codable, Hashable, Sendable {
    let phase: String
    let focus: String
    let running: Int
    let approvals: Int
    let started: Int64?
    let calls: Int
    let detail: String?
    var finished: Int64? = nil
    var revision: Int64? = nil

    func acceptsSnapshot(sequence: Int64, sent: Int64, now: Int64, live: Bool) -> Bool {
        sequence >= (revision ?? 0) && (!live || now - sent < 90_000)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(phase, forKey: .phase)
        try c.encode(focus, forKey: .focus)
        try c.encode(running, forKey: .running)
        try c.encode(approvals, forKey: .approvals)
        try c.encode(started, forKey: .started)
        try c.encode(calls, forKey: .calls)
        try c.encode(detail, forKey: .detail)
        try c.encode(finished, forKey: .finished)
        try c.encodeIfPresent(revision, forKey: .revision)
    }
    private enum Keys: String, CodingKey { case phase, focus, running, approvals, started, calls, detail, finished, revision }
}

struct ActivityDetail: Codable, Sendable {
    struct Row: Codable, Sendable {
        let title: String
        let tool: String
        let phase: String
        var taskName: String? = nil
        var started: Int64? = nil

        func heading(watch: Bool) -> String {
            watch ? title : (taskName ?? title)
        }
    }
    var taskName: String? = nil

    func heading(watch: Bool, previews: Bool, hidden: Bool) -> String? {
        guard !hidden else { return nil }
        guard previews else { return project }
        return watch ? (query ?? taskName ?? tool) : (taskName ?? query ?? tool)
    }

    var rows: [Row]? = nil
    var more: Int? = nil
    var query: String? = nil
    let tool: String
    let project: String?
    let action: String?
}

enum SyncUI {
    static func label(_ state: String) -> String {
        switch state {
        case "running": tr("运行中")
        case "awaiting_approval": tr("待确认")
        case "waiting_reply": tr("等待你的回复")
        case "completed": tr("已完成")
        case "interrupted": tr("已中断")
        case "error": tr("出错")
        case "stale": tr("可能已停止")
        default: tr("空闲")
        }
    }
    static func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
    static var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
}
