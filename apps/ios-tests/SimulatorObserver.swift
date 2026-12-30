#if DAILY_QA && targetEnvironment(simulator)
import ActivityKit
import Foundation
import OSLog
import UserNotifications

// Only linked into the dedicated daily simulator build. Observe system state, not the view model.
@MainActor
enum SimulatorObserver {
    private static var observing = false
    static func start() {
        guard !observing, let address = ProcessInfo.processInfo.environment["AISTATE_DAILY_RELAY"],
              let url = URL(string: address), url.host == "127.0.0.1",
              Bundle.main.bundleIdentifier?.hasPrefix("com.aistate.daily") == true else { return }
        observing = true
        Task {
            let log = Logger(subsystem: "com.aistate.sync", category: "DailyQA")
            let center = UNUserNotificationCenter.current()
            do {
                guard try await center.requestAuthorization(options: [.alert, .sound, .badge]) else {
                    log.error("QA notifications denied")
                    return
                }
                let relay = try Relay(address)
                let identity = try await relay.credential(platform: "iphone")
                // The loopback relay replaces APNs with simctl. No Apple credentials are used.
                let token = Relay.PushToken(kind: "alert", token: String(repeating: "ab", count: 32))
                _ = try await relay.request(Relay.ResultFlag.self, "push-tokens", method: "PUT",
                                           credential: identity, body: SyncCodec.encode(token))
            } catch {
                log.error("QA registration failed")
                return
            }
            var last = ""
            while !Task.isCancelled {
                let delivered = await center.deliveredNotifications()
                let events = delivered.compactMap { $0.request.content.userInfo["notice"] as? String }.sorted()
                let cards = Activity<AIStateActivityAttributes>.activities.map {
                    "\($0.id):\($0.content.state.phase)"
                }.sorted()
                let status = "cards=\(cards.joined(separator: ",")) notices=\(events.joined(separator: ","))"
                if status != last {
                    log.notice("QA state \(status, privacy: .public)")
                    last = status
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }
}
#endif
