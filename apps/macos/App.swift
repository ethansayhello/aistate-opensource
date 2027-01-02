import AppKit
import Combine
import ServiceManagement
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    let sync = DesktopSync()
    @Published private(set) var dashboard = Dashboard()
    @Published private(set) var loading = true
    @Published private(set) var monitorError: String?
    @Published private(set) var busy = false
    @Published var actionError: String?
    @Published var selectedId: String?
    @Published var sharePreviews = UserDefaults.standard.object(forKey: "sharePreviews") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(sharePreviews, forKey: "sharePreviews")
            if !sharePreviews {
                retryTitles?.cancel()
                for i in dashboard.sessions.indices { dashboard.sessions[i].preview = nil }
                refreshVisibility()
                Task { await TurnReader.shared.clear() }
            } else { Task { await refresh() } }
        }
    }
    @Published var showCodexBackground = UserDefaults.standard.bool(forKey: "showCodexBackground") {
        didSet {
            UserDefaults.standard.set(showCodexBackground, forKey: "showCodexBackground")
            if !loading { refreshVisibility() }
        }
    }
    @Published var autoSetup: Bool = UserDefaults.standard.bool(forKey: "autoSetup") {
        didSet {
            UserDefaults.standard.set(autoSetup, forKey: "autoSetup")
            if autoSetup { configureDetectedTools() }
        }
    }
    @Published private(set) var loginStatus = SMAppService.mainApp.status

    private static let offeredDefaultsKey = "configuredDefaultDirectories"
    private var offeredDefaults = Set(UserDefaults.standard.stringArray(forKey: offeredDefaultsKey) ?? [])
    private var revision = 0
    private var monitor: Task<Void, Never>?
    private var interruptionCheck: Task<Void, Never>?
    private var interruptedEvents: [[String]: Int64] = [:]
    private var retryTitles: Task<Void, Never>?

    private let visibilityTimer = VisibilityTimer()
    @Published private(set) var visibleSessions: [TaskSession] = []
    var attention: TaskState { visibleSessions.first?.state ?? .idle }

    private func refreshVisibility() {
        let now = SyncUI.now
        let minutes = dashboard.staleAfterMinutes
        func deadline(_ task: TaskSession) -> Int64? {
            TaskVisibility.deadline(task.state.rawValue, updated: task.lastEventAtMs, staleAfterMinutes: minutes)
        }
        // Use one admission decision for the menu, tool counts, activity and both companions.
        var wakeups: [Int64] = []
        let admitted = dashboard.sessions.filter { session in
            if !showCodexBackground, let until = session.pendingUntilMs, now < until {
                wakeups.append(until)
                return false
            }
            return true
        }
        let eligible = admitted.filter { showCodexBackground || !$0.isCodexBackground }
        visibleSessions = eligible.filter { TaskVisibility.visible(until: deadline($0), at: now) }
        sync.update(admitted, tools: dashboard.instances, visible: visibleSessions, staleAfterMinutes: minutes,
                    showCodexBackground: showCodexBackground)
        visibilityTimer.schedule(wakeups + visibleSessions.compactMap(deadline), at: now) { [weak self] in
            self?.refreshVisibility()
        }
    }

    func start() {
        sync.start()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    for try await snapshot in Bridge.monitor() {
                        guard let self else { return }
                        await apply(snapshot)
                    }
                    if !Task.isCancelled { self?.monitorError = tr("本地采集服务已退出，正在重新连接。") }
                } catch {
                    self?.monitorError = error.localizedDescription
                }
                self?.loading = false
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func stop() {
        interruptionCheck?.cancel()
        sync.stop()
        monitor?.cancel()
        monitor = nil
    }

    private func apply(_ snapshot: Dashboard) async {
        revision += 1
        let ticket = revision
        var resolved = snapshot
        let now = SyncUI.now
        // Keep interrupted sessions out of both the menu and the outgoing snapshot.
        // Remember the specific event across database locks and stale transitions.
        var interrupted: [[String]: Int64] = [:]
        var pending: [(TaskTitle, Int64)] = []
        for session in snapshot.sessions where [.running, .waitingReply, .awaitingApproval, .stale].contains(session.state) {
            guard let instance = snapshot.instances.first(where: { $0.id == session.instanceId }),
                  instance.tool == "workbuddy" else { continue }
            let source = TaskTitle(tool: instance.tool, directory: URL(fileURLWithPath: instance.resolvedPath),
                                   id: session.sessionId)
            let event = session.lastEventAtMs
            if interruptedEvents[session.id] == event {
                interrupted[session.id] = event
                continue
            }
            guard TaskVisibility.visible(until: TaskVisibility.deadline(session.state.rawValue,
                updated: event, staleAfterMinutes: snapshot.staleAfterMinutes), at: now) else { continue }
            if await source.wasTerminated(after: event) {
                interrupted[session.id] = event
            } else {
                pending.append((source, event))
            }
            guard ticket == revision, !Task.isCancelled else { return }
        }
        resolved.sessions.removeAll { interrupted[$0.id] != nil }
        var missing: [(Int, TaskTitle)] = []
        var remaining = 40
        let prior = Dictionary(dashboard.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var historyBudget = 150
        for (index, session) in resolved.sessions.enumerated() {
            guard showCodexBackground || !session.isCodexBackground,
                  let instance = snapshot.instances.first(where: { $0.id == session.instanceId }) else { continue }
            let source = TaskTitle(tool: instance.tool, directory: URL(fileURLWithPath: instance.resolvedPath),
                                   id: session.sessionId)
            if session.codexInitialPrompt == true, session.state == .running,
               session.toolCalls == 0, let prompt = session.promptAtMs {
                resolved.sessions[index].pendingUntilMs = await TurnReader.shared.provisionalDeadline(
                    source, prompt: prompt, now: now)
                guard ticket == revision, !Task.isCancelled else { return }
            }
            let archived = !TaskVisibility.visible(until: TaskVisibility.deadline(session.state.rawValue,
                updated: session.lastEventAtMs, staleAfterMinutes: snapshot.staleAfterMinutes), at: now)
            if archived {
                guard session.state == .completed, historyBudget > 0,
                      now - session.lastEventAtMs < Int64(CompletionWindow.maximum) * 60_000 else { continue }
                historyBudget -= 1
                if let old = prior[session.id], old.state == .completed, old.lastEventAtMs == session.lastEventAtMs {
                    resolved.sessions[index].sessionTitle = old.sessionTitle
                    resolved.sessions[index].preview = sharePreviews ? old.preview : nil
                    continue
                }
            } else {
                guard remaining > 0 else { continue }
                remaining -= 1
            }
            resolved.sessions[index].sessionTitle = await source.read()
            if !archived, sharePreviews, !session.isCodexBackground, let start = session.promptAtMs {
                let value = await TurnReader.shared.read(source, start: start, turn: session.promptTurnId,
                                                         completed: session.completedAtMs)
                if sharePreviews { resolved.sessions[index].preview = value }
            }
            guard ticket == revision, !Task.isCancelled else { return }
            if archived { continue }
            let item = resolved.sessions[index]
            if item.sessionTitle != nil || item.preview != nil { resolved.sessions[index].pendingUntilMs = nil }
            if item.sessionTitle == nil || (sharePreviews && !item.isCodexBackground && item.promptAtMs != nil &&
                (item.preview == nil || (item.completedAtMs != nil && item.preview?.reply == nil))) {
                missing.append((index, source))
            }
        }
        // Buddy can commit the generated title just after the final hook.
        retryTitles?.cancel()
        if !missing.isEmpty {
            let delays = missing.contains { resolved.sessions[$0.0].pendingUntilMs != nil } ? [1, 1, 3, 5] : [2, 8]
            retryTitles = Task { [weak self] in
                for delay in delays {
                    try? await Task.sleep(for: .seconds(delay))
                    guard let self, self.revision == ticket, !Task.isCancelled else { return }
                    var changed = false
                    for (index, source) in missing {
                        let item = self.dashboard.sessions[index]
                        if self.sharePreviews, !item.isCodexBackground, let start = item.promptAtMs {
                            let preview = await TurnReader.shared.read(source, start: start, turn: item.promptTurnId,
                                                                       completed: item.completedAtMs)
                            guard self.revision == ticket, !Task.isCancelled else { return }
                            if self.sharePreviews, let preview, preview != item.preview {
                                self.dashboard.sessions[index].preview = preview
                                changed = true
                            }
                        }
                        if item.pendingUntilMs != nil, let prompt = item.promptAtMs {
                            let until = await TurnReader.shared.provisionalDeadline(source, prompt: prompt, now: SyncUI.now)
                            guard self.revision == ticket, !Task.isCancelled else { return }
                            if until == nil || self.dashboard.sessions[index].preview != nil {
                                self.dashboard.sessions[index].pendingUntilMs = nil
                                changed = true
                            }
                        }
                        guard item.sessionTitle == nil else { continue }
                        let title = await source.read()
                        guard self.revision == ticket, !Task.isCancelled else { return }
                        if let title {
                            self.dashboard.sessions[index].pendingUntilMs = nil
                            self.dashboard.sessions[index].sessionTitle = title
                            changed = true
                        }
                    }
                    if changed { self.refreshVisibility() }
                }
            }
        }
        if !sharePreviews { for i in resolved.sessions.indices { resolved.sessions[i].preview = nil } }
        interruptedEvents = interrupted
        interruptionCheck?.cancel()
        // The hook monitor emits only on changes. Check for a late database
        // write even if the interrupted process never sends another event.
        if !pending.isEmpty {
            interruptionCheck = Task { [weak self, pending] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    for (source, event) in pending {
                        let stopped = await source.wasTerminated(after: event)
                        guard let self, self.revision == ticket, !Task.isCancelled else { return }
                        if stopped {
                            await self.apply(snapshot)
                            return
                        }
                    }
                }
            }
        }
        dashboard = resolved
        refreshVisibility()
        loading = false
        monitorError = nil
        rememberDefaults(snapshot.tools.filter(\.defaultAdded))
        configureDetectedTools()
    }

    func refresh() async {
        let previous = revision
        do {
            let snapshot = try await Bridge.request(Dashboard.self, ["desktop", "snapshot"])
            if revision == previous { await apply(snapshot) }
        } catch {
            actionError = error.localizedDescription
        }
    }

    func change<T>(_ operation: () async throws -> T) async throws -> T {
        guard !busy else { throw LocalError(message: tr("正在修改接入，请稍后重试。")) }
        busy = true
        defer {
            busy = false
            configureDetectedTools()
        }
        let result = try await operation()
        await refresh()
        return result
    }

    func invoke(_ arguments: [String]) {
        Task {
            do {
                _ = try await change { try await Bridge.run(arguments) }
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    func setEnabled(_ instance: ToolInstance, _ enabled: Bool) {
        invoke([enabled ? "on" : "off", instance.id])
    }

    func addArguments(tool: SupportedTool, directory: String = "", name: String = "",
                      force: Bool = false, deferHook: Bool = false) -> [String] {
        var arguments = ["add", tool.id, "--json"]
        if !directory.isEmpty { arguments.append("--dir=\(directory)") }
        if !name.isEmpty { arguments.append("--name=\(name)") }
        if force { arguments.append("--force") }
        if deferHook { arguments.append("--no-hook") }
        return arguments
    }

    // An explicit opt-in is required before a detected default directory can be configured.
    private func configureDetectedTools() {
        guard autoSetup, !busy else { return }
        let tools = dashboard.tools.filter { tool in
            tool.eligibleForSetup && !offeredDefaults.contains(defaultKey(tool))
        }
        guard !tools.isEmpty else { return }
        rememberDefaults(tools)
        Task { await addDefaults(tools, automatic: true) }
    }

    private func rememberDefaults(_ tools: [SupportedTool]) {
        let previousCount = offeredDefaults.count
        offeredDefaults.formUnion(tools.map(defaultKey))
        if offeredDefaults.count != previousCount {
            UserDefaults.standard.set(offeredDefaults.sorted(), forKey: Self.offeredDefaultsKey)
        }
    }

    private func defaultKey(_ tool: SupportedTool) -> String {
        "\(tool.id):\(tool.defaultDirectory ?? "")"
    }

    func addDefaults(_ tools: [SupportedTool], automatic: Bool = false) async {
        var failures: [String] = []
        do {
            let added = try await change {
                var added: [AddedInstance] = []
                for tool in tools {
                    if automatic && !autoSetup { break }
                    do {
                        let instance = try await Bridge.request(AddedInstance.self, addArguments(tool: tool))
                        added.append(instance)
                    } catch {
                        failures.append("\(tool.name) · \(error.localizedDescription)")
                    }
                }
                return added
            }
            if !automatic { selectedId = added.first?.id }
        } catch {
            failures.append(error.localizedDescription)
        }
        if !failures.isEmpty { actionError = failures.joined(separator: "\n") }
    }

    func setLoginItem(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            actionError = error.localizedDescription
        }
        loginStatus = SMAppService.mainApp.status
    }

    func checkLoginItem() { loginStatus = SMAppService.mainApp.status }
}

struct LocalError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private let usage = ForegroundUsage()
    private var usageSubscription: AnyCancellable?
    private func updateUsage() {
        usage.setActive(NSApp.isActive && (popover.isShown || window?.isKeyWindow == true))
    }
    func applicationDidResignActive(_ notification: Notification) { usage.setActive(false) }
    func windowDidBecomeKey(_ notification: Notification) { updateUsage() }
    func windowDidResignKey(_ notification: Notification) { usage.setActive(popover.isShown && NSApp.isActive) }
    func popoverDidShow(_ notification: Notification) { updateUsage() }
    func popoverDidClose(_ notification: Notification) { updateUsage() }

    private let model = AppModel()
    private let statusItem = NSStatusBar.system.statusItem(withLength: DesktopLogo.menuWidth + 6)
    private let popover = NSPopover()
    private var window: NSWindow?
    private var subscription: AnyCancellable?
    private var indicatorState: TaskState?

    // Older installed copies cannot acquire the lock themselves.
    @objc private func clientLaunched(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              DesktopInstance.isLegacyClient(app) else { return }
        if !app.terminate() { NSLog("AIState: legacy client declined to quit") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(clientLaunched(_:)),
            name: NSWorkspace.didLaunchApplicationNotification, object: nil
        )
        NSApp.appearance = NSAppearance(named: .aqua)
        NSApp.setActivationPolicy(.accessory)
        popover.behavior = .transient
        // Apply screen-edge corrections in the same run-loop turn as opening.
        popover.animates = false
        popover.delegate = self
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        subscription = model.$visibleSessions.sink { [weak self] sessions in
            self?.updateIndicator(sessions.first)
        }
        model.start()
        usageSubscription = model.sync.$peers.sink { [weak self] peers in self?.usage.configure(peers, platform: "mac") }
    }

    func applicationWillTerminate(_ notification: Notification) { model.stop() }
    func applicationDidBecomeActive(_ notification: Notification) { model.checkLoginItem(); updateUsage() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openConnections()
        return false
    }

    @objc private func togglePanel() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            let screen = button.window?.screen ?? NSScreen.main
            let availableHeight = screen?.visibleFrame.height ?? 600
            popover.contentViewController = NSHostingController(rootView: StatusPanel(
                model: model,
                taskListHeight: min(375, max(80, availableHeight - 170)),
                openConnections: { [weak self] in self?.openConnections() }
            ))
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            observePopoverWindow()
        }
    }

    private func observePopoverWindow() {
        guard let panel = popover.contentViewController?.view.window else { return }
        for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(popoverFrameChanged(_:)),
                                                   name: name, object: panel)
        }
        keepPopoverVisible()
    }

    func popoverWillClose(_ notification: Notification) {
        guard let panel = popover.contentViewController?.view.window else { return }
        NotificationCenter.default.removeObserver(self, name: nil, object: panel)
    }

    @objc private func popoverFrameChanged(_ notification: Notification) {
        // AppKit can finish positioning the popover after the resize callback.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.popover.isShown else { return }
            self.keepPopoverVisible()
        }
    }

    private func keepPopoverVisible() {
        guard let panel = popover.contentViewController?.view.window,
              let button = statusItem.button, let anchorWindow = button.window,
              let screen = anchorWindow.screen else { return }
        let visible = screen.visibleFrame.insetBy(dx: 6, dy: 0)
        let buttonFrame = anchorWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let top = min(visible.maxY, buttonFrame.minY)
        let frame = panel.frame
        let origin = NSPoint(
            x: max(visible.minX, min(frame.minX, visible.maxX - frame.width)),
            // Anchor the arrow to the menu bar even when the list shrinks.
            y: max(visible.minY, top - frame.height)
        )
        let pixel = 1 / screen.backingScaleFactor
        if abs(origin.x - frame.minX) >= pixel || abs(origin.y - frame.minY) >= pixel {
            panel.setFrameOrigin(origin)
        }
    }

    private func updateIndicator(_ session: TaskSession?) {
        guard let button = statusItem.button else { return }
        let state = session?.state ?? .idle
        let description = session.map { "AIState · \($0.toolName) · \(tr($0.label))" } ?? "AIState"
        button.toolTip = description
        button.setAccessibilityLabel(description)
        guard state != indicatorState else { return }
        indicatorState = state
        let badge: NSColor? = switch state {
        case .awaitingApproval: .systemOrange
        case .error: .systemRed
        case .running: .systemBlue
        default: nil
        }
        button.image = DesktopLogo.menuBarImage(badge: badge)
            ?? NSImage(systemSymbolName: "terminal", accessibilityDescription: "AIState")
    }

    private func openConnections() {
        popover.performClose(nil)
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1050, height: 690),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false
            )
            window.delegate = self
            window.title = "AIState"
            window.minSize = NSSize(width: 840, height: 560)
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: ConnectionsView(model: model))
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

@main
enum AIStateApp {
    @MainActor
    static func main() {
        // Acquire before creating the delegate, menu item, sync engine or monitor.
        guard let lock = DesktopInstance.acquire() else { return }
        defer { close(lock) }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
