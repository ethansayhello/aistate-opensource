import SwiftUI
import VisionKit
import UserNotifications

private typealias Palette = CompanionStyle

private struct MacDownloadHint: View {
    private static let page: URL = {
        if let host = Bundle.main.object(forInfoDictionaryKey: "AIStateDownloadHost") as? String,
           !host.isEmpty, let url = URL(string: "https://"+host+"/") { return url }
        return URL(string: "https://github.com/ethansayhello/aistate-opensource/releases/latest")!
    }()

    var body: some View {
        VStack(spacing: 6) {
            Text(tr("还没安装？在 Mac 上打开以下网址下载客户端。"))
                .font(.footnote).foregroundStyle(Palette.muted)
            Link(destination: Self.page) {
                Label(Self.page.absoluteString.dropFirst(8).trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                      systemImage: "arrow.up.right.square")
                    .font(.subheadline.weight(.semibold))
            }
            .accessibilityIdentifier("mac.download")
            .contextMenu {
                Button(tr("复制下载地址"), systemImage: "doc.on.doc") {
                    UIPasteboard.general.url = Self.page
                }
            }
        }.multilineTextAlignment(.center).frame(maxWidth: .infinity)
    }
}

@main
struct AIStatePhoneApp: App {
    @AppStorage(Language.key, store: Language.defaults) private var language = "auto"
    @UIApplicationDelegateAdaptor(PhoneDelegate.self) private var delegate
    @Environment(\.scenePhase) private var phase
    @StateObject private var model = PhoneModel.shared

    var body: some Scene {
        WindowGroup {
            PhoneHome(model: model)
                .id(language)
                .environment(\.locale, Language.locale(language))
                .onChange(of: language) { _, _ in
                    Task { await model.savePreferences() }
                }
                .preferredColorScheme(.light)
                .tint(Palette.blue)
                .onAppear {
                    model.attach()
                    model.setActive(phase == .active)
                }
                .onChange(of: phase) { _, state in model.setActive(state == .active) }
                .onOpenURL { url in
                    Task { @MainActor in
                        if url.host == "pair" { model.pair(url.absoluteString) }
                        else if url.host == "session" { model.follow(url.pathComponents.last, activity: true) }
                    }
                }
        }
    }
}

// View-only examples. Never insert a demo peer or snapshot into PhoneModel.
private struct PhoneDemo {
    let sessions: [SyncedSession]
    let previews: [String: TurnPreview]

    init(now: Int64 = SyncUI.now) {
        let approval = SyncedApproval(since: now - 41000, action: tr("更新两个文件"),
            summary: tr("为搜索页适配深色模式，保留浅色主题。"), reason: tr("需要修改主题配色和搜索页样式。"),
            files: ["Theme.swift", "SearchView.swift"], count: 2, destructive: false)
        func task(_ id: String, _ tool: String, _ state: String, _ calls: Int,
                  _ age: Int64, _ request: SyncedApproval? = nil) -> SyncedSession {
            SyncedSession(id: id, instance: nil, tool: tool, project: tr("晨光日历"), state: state,
                          started: now - age - 142000, updated: now - age, calls: calls,
                          lastTool: nil, approval: request, timeline: [])
        }
        sessions = [
            task("demo-run", "Codex", "running", 16, 1000),
            task("demo-done", "WorkBuddy", "completed", 8, 62000),
            task("demo-wait", "CodeBuddy", "waiting_reply", 7, 21000),
            task("demo-approval", "Codex", "awaiting_approval", 5, 41000, approval)
        ]
        previews = [
            "demo-run": TurnPreview(query: tr("优化首页加载速度"), reply: nil),
            "demo-done": TurnPreview(query: tr("整理本周更新日志"), reply: tr("新增日历周视图，支持按颜色区分日程。修复了跨天提醒重复出现的问题。")),
            "demo-wait": TurnPreview(query: tr("设计日历周视图"), reply: nil),
            "demo-approval": TurnPreview(query: tr("为搜索页适配深色模式"), reply: nil)
        ]
    }
}

private struct PhoneHome: View {
    @ObservedObject var model: PhoneModel
    @State private var path: [Route] = []
    @State private var demo: PhoneDemo?
    @State private var showPair = false
    @State private var showSettings = false

    private enum Route: Hashable {
        case approvals
        case session(String)
    }

    private var sessions: [SyncedSession] {
        demo?.sessions ?? model.pairs.flatMap { model.visibleSessions[$0.id] ?? [] }
    }

    private func preview(_ item: SyncedSession) -> TurnPreview? {
        if let demo { return demo.previews[item.id] }
        return model.preview(item)
    }

    private func exitDemo() {
        guard demo != nil else { return }
        path = []
        filter = .all
        demo = nil
    }

    private enum Filter: String, CaseIterable {
        case all = "全部", running = "运行中", completed = "已完成"
        func includes(_ item: SyncedSession) -> Bool {
            switch self {
            case .all: true
            case .running: item.state == "running"
            case .completed: item.state == "completed"
            }
        }
    }
    @State private var filter = Filter.all

    private var overview: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                RobotMark(size: 62).background(.white, in: RoundedRectangle(cornerRadius: 18))
                VStack(alignment: .leading, spacing: 5) {
                    Text(tr("任务概览")).font(.title2.bold()).foregroundStyle(Palette.ink)
                    if demo != nil {
                        Label(tr("本地示例 · 不会同步或推送"), systemImage: "play.circle.fill")
                            .font(.subheadline).foregroundStyle(Palette.blue)
                    } else {
                        Label(tr(model.status), systemImage: model.status == "云端同步正常" ? "checkmark.circle.fill" : "icloud")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(model.status == "云端同步正常" ? Palette.green : Palette.muted)
                    }
                }
            }
            HStack(spacing: 6) {
                ForEach(Filter.allCases, id: \.self) { option in
                    let active = option == filter
                    Button { filter = option } label: {
                        HStack(spacing: 5) {
                            Text(tr(option.rawValue))
                            Text("\(sessions.filter(option.includes).count)").monospacedDigit()
                        }
                        .font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.75)
                        .foregroundStyle(active ? .white : Palette.blue)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(active ? Palette.blue : .white, in: RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(TaskButtonStyle())
                    .accessibilityIdentifier("tasks.\(option)")
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(LinearGradient(colors: [Palette.banner, Color(red: 0.85, green: 0.91, blue: 1)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 24))
    }

    @ViewBuilder
    private var completedTasks: some View {
        let items = sessions.filter(Filter.completed.includes).sorted {
            $0.updated == $1.updated ? $0.id < $1.id : $0.updated > $1.updated
        }
        if items.isEmpty {
            Text(tr("暂无已完成的任务")).foregroundStyle(Palette.muted)
                .frame(maxWidth: .infinity).padding(24).companionCard()
        }
        ForEach(items) { item in
            NavigationLink(value: Route.session(item.id)) {
                VStack(alignment: .leading, spacing: 8) {
                    if model.pairs.count > 1, let pair = model.pairs.first(where: { pair in
                        model.visibleSessions[pair.id]?.contains { $0.id == item.id } == true
                    }) {
                        Label(model.snapshots[pair.id]?.snapshot.computer ?? pair.name, systemImage: "laptopcomputer")
                            .font(.caption).foregroundStyle(Palette.muted)
                    }
                    SessionLine(session: item, preview: preview(item))
                }.padding(15).companionCard()
            }.buttonStyle(TaskButtonStyle())
        }
    }

    private func computer(_ pair: PairedDevice) -> some View {
        let snapshot = model.snapshots[pair.id]?.snapshot
        let items = (model.visibleSessions[pair.id] ?? []).filter(filter.includes)
        let groups = Dictionary(grouping: items) { $0.instance ?? $0.tool }
        let order = items.compactMap { item -> String? in
            let key = item.instance ?? item.tool
            return groups[key]?.first?.id == item.id ? key : nil
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(snapshot?.computer ?? pair.name, systemImage: "laptopcomputer")
                    .font(.headline).foregroundStyle(Palette.ink)
                Spacer()
                if let date = snapshot?.sentAt {
                    Text(SyncUI.date(date), style: .time).font(.caption).foregroundStyle(Palette.muted)
                }
            }.padding(.horizontal, 4)
            if items.isEmpty {
                Text(filter == .all ? tr("暂无任务") : (Language.english ? "No running tasks" : "暂无\(filter.rawValue)的任务"))
                    .foregroundStyle(Palette.muted).frame(maxWidth: .infinity).padding(24).companionCard()
            }
            ForEach(order, id: \.self) { key in
                ForEach(groups[key] ?? []) { session in
                    NavigationLink(value: Route.session(session.id)) {
                        SessionLine(session: session, preview: preview(session)).padding(15).companionCard()
                    }.buttonStyle(TaskButtonStyle())
                }
            }
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(spacing: 18) {
                    if model.pairs.isEmpty && demo == nil {
                        VStack(spacing: 16) {
                            RobotMark(size: 116)
                            Text(tr("连接一台电脑")).font(.title2.bold())
                            Text(tr("在 Mac 的「设置」→「设备管理」中点「添加设备」，然后扫描二维码。"))
                                .foregroundStyle(Palette.muted).multilineTextAlignment(.center)
                            MacDownloadHint()
                            Button(tr("配对电脑")) { showPair = true }.buttonStyle(.borderedProminent).controlSize(.large)
                            Button { filter = .all; demo = PhoneDemo() } label: {
                                Label(tr("体验演示模式"), systemImage: "play.circle")
                            }.buttonStyle(.bordered).controlSize(.large)
                                .accessibilityIdentifier("demo.enter")
                            Text(tr("无需 Mac，使用示例任务体验")).font(.footnote).foregroundStyle(Palette.muted)
                        }.padding(28).frame(maxWidth: .infinity).companionCard(24)
                    } else {
                        overview
                        let awaiting = sessions.filter { $0.approval != nil }
                        if !awaiting.isEmpty {
                            NavigationLink(value: Route.approvals) {
                                HStack {
                                    Label((Language.english ? "Pending approvals: \(awaiting.count)" : "\(awaiting.count) 个操作待确认"), systemImage: "exclamationmark.circle.fill")
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                }
                                .font(.headline).foregroundStyle(Palette.appearance("awaiting_approval").tint)
                                .padding().background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 16))
                            }.buttonStyle(TaskButtonStyle())
                        }
                        if filter == .completed {
                            completedTasks
                        } else {
                            if let demo {
                                Label(tr("示例 MacBook Pro"), systemImage: "laptopcomputer")
                                    .font(.headline).frame(maxWidth: .infinity, alignment: .leading)
                                ForEach(demo.sessions.filter(filter.includes)) { item in
                                    NavigationLink(value: Route.session(item.id)) {
                                        SessionLine(session: item, preview: preview(item)).padding(15).companionCard()
                                    }.buttonStyle(TaskButtonStyle()).accessibilityIdentifier(item.id)
                                }
                            } else {
                                ForEach(model.pairs) { pair in computer(pair) }
                            }
                        }
                    }
                }.padding(.horizontal, 16).padding(.vertical, 10)
            }
            .background(Palette.canvas)
            .navigationTitle(demo == nil ? "AIState" : tr("演示模式"))
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { if demo == nil { _ = await model.refreshInBackground() } }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if demo != nil {
                        Button(tr("退出演示"), action: exitDemo).accessibilityIdentifier("demo.exit")
                    } else {
                        Button(tr("设置"), systemImage: "gearshape") { showSettings = true }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(tr("配对电脑"), systemImage: "qrcode.viewfinder") { exitDemo(); showPair = true }
                }
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .approvals:
                    List(sessions.filter { $0.approval != nil }) { session in
                        NavigationLink(value: Route.session(session.id)) { SessionLine(session: session, preview: preview(session)) }
                    }
                    .navigationTitle(tr("待确认"))
                case .session(let id):
                    if let session = sessions.first(where: { $0.id == id }) {
                        SessionDetails(showPreviews: demo != nil || model.showPreviews, session: session, preview: preview(session), isDemo: demo != nil)
                    } else {
                        Color.clear.onAppear {
                            if path.last == .session(id) { path = []; filter = .all }
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showPair) { PairSheet(model: model) }
        .sheet(isPresented: $showSettings) { PhoneSettings(model: model) }
        .onChange(of: model.pairing) { _, isPairing in
            if isPairing { exitDemo() }
            if isPairing || model.error == nil { showPair = isPairing }
        }
        .onChange(of: model.pairs.isEmpty) { _, empty in
            if !empty && demo != nil { exitDemo() }
        }
        .onChange(of: model.destination, initial: true) { _, target in
            guard let target else { return }
            exitDemo()
            filter = .all
            path = target.filter { id in sessions.contains { $0.id == id } }.map(Route.session)
            model.destination = nil
        }
        .onChange(of: model.showApprovals) { _, show in
            if show { path = [.approvals]; model.showApprovals = false }
        }
        .alert("AIState", isPresented: Binding(
            get: { model.error != nil }, set: { if !$0 { model.error = nil } }
        )) {
            Button(tr("好"), role: .cancel) { model.error = nil }
        } message: { Text(model.error ?? "") }
    }
}

struct SessionLine: View {
    let session: SyncedSession
    let preview: TurnPreview?
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                PhaseLabel(state: session.state)
                Spacer()
                if session.state == "running", let start = session.started {
                    Text(SyncUI.date(start), style: .timer).monospacedDigit().multilineTextAlignment(.trailing)
                } else if session.state == "completed" {
                    Text(SyncUI.date(session.updated), format: .dateTime.month().day().hour().minute().second())
                } else {
                    Text(SyncUI.date(session.updated), style: .time)
                }
            }.font(.caption).foregroundStyle(Palette.muted)
            HStack {
                Text(preview?.query ?? session.project ?? session.tool).privacySensitive().font(.headline).foregroundStyle(Palette.ink)
                    .lineLimit(2).truncationMode(.tail)
                Spacer(minLength: 6)
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(Palette.muted)
            }
            HStack(spacing: 6) {
                Image(systemName: "terminal").foregroundStyle(Palette.blue)
                Text(session.tool).fontWeight(.semibold)
                Text((Language.english ? "· Calls: \(session.calls)" : "· 调用 \(session.calls) 次"))
                if preview == nil, let tool = session.lastTool { Text("· \(tool)").lineLimit(1) }
            }.font(.caption).foregroundStyle(Palette.muted)
        }
    }
}

private struct BrandHeading: View {
    let title: String
    let detail: String
    var body: some View {
        HStack(spacing: 12) {
            RobotMark(size: 56).background(.white, in: RoundedRectangle(cornerRadius: 15))
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.headline).foregroundStyle(Palette.ink)
                Text(detail).font(.subheadline).foregroundStyle(Palette.muted)
            }
        }.listRowBackground(Palette.banner)
    }
}

private struct SessionDetails: View {
    let showPreviews: Bool
    let session: SyncedSession
    let preview: TurnPreview?
    let isDemo: Bool
    var body: some View {
        List {
            if let preview {
                Section(tr("本轮请求")) {
                    Text(preview.query).textSelection(.enabled).privacySensitive()
                }
                if let reply = preview.reply {
                    Section(tr("最终回复")) {
                        Text(reply).textSelection(.enabled).privacySensitive()
                    }
                }
            }
            if let request = session.approval {
                Section(tr("待确认")) {
                    VStack(alignment: .leading, spacing: 9) {
                        Text(request.action.map(tr) ?? tr("有操作需要确认"))
                            .font(.headline).foregroundStyle(request.destructive ? Color.red : Color.orange)
                        if let summary = request.summary { Text(approvalText(summary)).textSelection(.enabled) }
                        if let reason = request.reason { Text(reason).foregroundStyle(.secondary) }
                        ForEach(Array(request.files.enumerated()), id: \.offset) { _, file in
                            Text(file).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                        }
                        if request.count > request.files.count { Text((Language.english ? "Files: \(request.count)" : "共 \(request.count) 个文件")) }
                        HStack {
                            Text(tr("等待时长"))
                            Spacer()
                            Text(SyncUI.date(request.since), style: .timer).monospacedDigit()
                        }.foregroundStyle(.secondary)
                        Text(isDemo ? tr("演示操作，无需确认") : tr("请回到电脑上确认")).font(.callout.bold())
                    }.padding(.vertical, 5)
                }
            }
            Section {
                HStack {
                    RobotMark(size: 42)
                    Text(session.tool).font(.headline)
                    Spacer()
                    PhaseLabel(state: session.state)
                }.listRowBackground(Palette.banner)

                if let started = session.started {
                    LabeledContent(tr("开始时间")) { Text(SyncUI.date(started), style: .time) }
                    LabeledContent(tr("用时")) {
                        if ["completed", "error", "interrupted"].contains(session.state) {
                            Text(Duration.milliseconds(max(0, session.updated - started)).formatted(.time(pattern: .hourMinuteSecond)))
                        } else { Text(SyncUI.date(started), style: .timer) }
                    }
                }
                LabeledContent(tr("工具调用"), value: "\(session.calls)")
            }
            if !showPreviews && !session.timeline.isEmpty {
                Section(tr("最近事件")) {
                    ForEach(Array(session.timeline.reversed().enumerated()), id: \.offset) { _, event in
                        LabeledContent(SyncUI.label(event.state)) {
                            VStack(alignment: .trailing) {
                                Text(SyncUI.date(event.at), style: .time)
                                if let tool = event.tool { Text(tool).font(.caption) }
                            }
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden).background(Palette.canvas)
        .navigationTitle(preview?.query ?? session.project ?? session.tool)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct PhoneSettings: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: PhoneModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var selected: PairedDevice?
    @State private var feedback = false

    var body: some View {
        NavigationStack {
            Form {
                BrandHeading(title: "AIState", detail: tr(model.status))
                Section { LanguagePicker() }
                Section {
                    Button { feedback = true } label: {
                        Label(tr("产品反馈"), systemImage: "bubble.left.and.text.bubble.right")
                    }
                }
                Section {
                    Picker(tr("已完成任务显示时长"), selection: $model.completionMinutes) {
                        ForEach(CompletionWindow.options, id: \.self) { minutes in
                            Text(minutes < 60 ? (Language.english ? "\(minutes) min" : "\(minutes) 分钟") :
                                 minutes <= 1440 ? (Language.english ? "\(minutes / 60) hr" : "\(minutes / 60) 小时") : (Language.english ? "\(minutes / 1440) d" : "\(minutes / 1440) 天"))
                                .tag(minutes)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("history.duration")
                } header: {
                    Text(tr("任务列表"))
                } footer: {
                    Text(tr("从任务完成时开始计算，仅影响本机的「全部」和「已完成」列表。"))
                }
                Section(tr("提醒与隐私")) {
                    Button {
                        Task { await model.notifications() }
                    } label: {
                        HStack {
                            Text(tr(model.notificationAuthorization == .notDetermined ? "开启通知" : "通知设置"))
                            Spacer()
                            if model.requestingNotifications || model.notificationAuthorization == nil {
                                ProgressView()
                            } else if let status = model.notificationAuthorization, status != .notDetermined {
                                Text(tr(status == .denied ? "已关闭" : status == .provisional ? "静默通知" : "已开启"))
                                    .foregroundStyle(.secondary)
                                Image(systemName: "arrow.up.right")
                            }
                        }
                    }
                    .disabled(model.requestingNotifications || model.notificationAuthorization == nil)
                    .accessibilityIdentifier("notifications.permission")
                    if let error = model.notificationError {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                    Toggle(tr("显示用户请求和最终回复"), isOn: $model.showPreviews)
                    Text(tr("开启后，任务列表和实时活动优先显示请求，详情显示最终回复。此设置同步到 Apple Watch。关闭后恢复会话标题。"))
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle(tr("锁屏隐藏请求和任务名"), isOn: $model.hideProject)
                }
                Section(tr("通知偏好")) {
                    Toggle(tr("声音提醒"), isOn: Binding(
                        get: { model.notificationPreferences.sound ?? false },
                        set: { model.notificationPreferences.sound = $0 }
                    ))
                    alertToggle(tr("待确认"), event: "approval")
                    alertToggle(tr("任务完成"), event: "completed")
                    alertToggle(tr("任务出错"), event: "error")
                    alertToggle(tr("等待回复"), event: "waiting_reply")
                    alertToggle(tr("任务可能已停止"), event: "stale")
                    Toggle(tr("免打扰时段"), isOn: $model.notificationPreferences.quiet)
                    if model.notificationPreferences.quiet {
                        Picker(tr("开始时间"), selection: $model.notificationPreferences.start) {
                            ForEach(0..<24) { Text(String(format: "%02d:00", $0)).tag($0) }
                        }
                        Picker(tr("结束时间"), selection: $model.notificationPreferences.end) {
                            ForEach(0..<24) { Text(String(format: "%02d:00", $0)).tag($0) }
                        }
                    }
                }
                Section(tr("设备管理")) {
                    if model.pairs.isEmpty {
                        Text(tr("尚未配对电脑")).foregroundStyle(Palette.muted)
                        MacDownloadHint()
                    }
                    ForEach(model.pairs) { pair in
                        HStack {
                            Label(pair.name, systemImage: "laptopcomputer")
                            Spacer()
                            Button(tr("解绑…"), role: .destructive) { selected = pair }.buttonStyle(.bordered)
                        }
                    }
                }
                Section("Apple Watch") {
                    Text(tr("配对电脑后，Apple Watch 会自动同步任务。打开手表上的 AIState 查看详情，或在智能叠放中查看实时活动。"))
                        .font(.footnote)
                }
                AppVersionLabel()
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
            }
            .scrollContentBackground(.hidden).background(Palette.canvas)
            .navigationTitle(tr("设置"))
            .task(id: scenePhase) {
                if scenePhase == .active { await model.refreshNotificationAuthorization() }
            }
            .sheet(isPresented: $feedback) { FeedbackView(peers: model.pairs) }
            .toolbar { Button(tr("保存")) { Task { await model.savePreferences(); dismiss() } } }
            .alert(tr("解绑这台电脑？"), isPresented: Binding(
                get: { selected != nil }, set: { if !$0 { selected = nil } }
            ), presenting: selected) { pair in
                Button(tr("取消"), role: .cancel) {}
                Button(tr("解绑"), role: .destructive) { model.unlink(pair) }
            } message: { pair in
                Text(verbatim: pair.name)
            }
        }
    }

    private func alertToggle(_ label: String, event: String) -> some View {
        Toggle(label, isOn: Binding(get: { model.alertsEnabled(for: event) },
                                   set: { model.toggleAlerts(for: event, enabled: $0) }))
    }
}

private struct PairSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: PhoneModel
    @State private var scanner = false
    @State private var link = ""

    var body: some View {
        NavigationStack {
            Form {
                BrandHeading(title: tr("连接 Mac"), detail: tr("在 Mac 的 AIState「设置」→「设备管理」中点「添加设备」，扫描二维码或粘贴配对链接。"))
                if model.pairs.isEmpty && model.code == nil && !model.pairing { MacDownloadHint() }
                if let code = model.code {
                    Section(tr("核对配对数字")) {
                        Text(code).font(.system(size: 44, weight: .semibold, design: .monospaced))
                        Text(tr("请在电脑上核对相同数字并确认。"))
                    }
                } else if model.pairing {
                    ProgressView(tr("正在连接 Mac…"))
                } else {
                    Section {
                        Button(tr("扫描二维码"), systemImage: "qrcode.viewfinder") { scanner = true }
                            .disabled(!DataScannerViewController.isSupported || !DataScannerViewController.isAvailable)
                        TextField(tr("粘贴配对链接"), text: $link, axis: .vertical)
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                        Button(tr("连接")) { connect(link) }.disabled(link.isEmpty)
                    }
                }
            }
            .toolbar {
                Button(tr("关闭")) { dismiss() }
            }
            .scrollContentBackground(.hidden).background(Palette.canvas)
            .navigationTitle(tr("配对电脑"))
        }
        .sheet(isPresented: $scanner) {
            Scanner { value in scanner = false; connect(value) }
                .ignoresSafeArea()
        }
    }

    private func connect(_ value: String) { model.pair(value) }
}

private struct Scanner: UIViewControllerRepresentable {
    let found: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                   recognizesMultipleItems: false,
                                                   isHighlightingEnabled: true)
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {
        if !controller.isScanning { try? controller.startScanning() }
    }

    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        controller.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(found) }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void
        init(_ found: @escaping (String) -> Void) { self.found = found }

        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            guard let item = addedItems.first,
                  case .barcode(let barcode) = item, let text = barcode.payloadStringValue,
                  text.hasPrefix("aistate://pair") else { return }
            scanner.stopScanning()
            found(text)
        }
    }
}
