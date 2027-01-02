import AppKit
import Combine
import ServiceManagement
import SwiftUI

private enum ConnectionTab: String, CaseIterable {
    case added = "已添加"
    case pending = "待处理"
    case available = "可添加"
}

struct ConnectionsView: View {
    @AppStorage(Language.key, store: Language.defaults) private var language = "auto"
    @ObservedObject var model: AppModel
    @State private var tab: ConnectionTab = .added
    @State private var settings = false
    @State private var feedback = false
    @State private var query = ""
    @State private var editor: DirectoryEditorMode?
    @State private var batchSetup = false
    @State private var refreshing = false
    @State private var staleMinutes = ""

    private var available: [SupportedTool] { model.dashboard.tools.filter { !$0.defaultAdded } }
    private var selected: ToolInstance? {
        model.dashboard.instances.first { $0.id == model.selectedId }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            if settings {
                settingsPage
            } else {
                connectionPage
                if let selected {
                    Divider()
                    InstanceDetails(
                        model: model, instance: selected,
                        editDirectory: { editor = .move(selected) },
                        close: { model.selectedId = nil }
                    )
                    .id(selected.id)
                    .frame(width: 310)
                    .background(DesktopStyle.surface)
                }
            }
        }
        .environment(\.locale, Language.locale(language))
        .background(DesktopStyle.canvas)
        .tint(DesktopStyle.blue)
        .sheet(isPresented: $feedback) { FeedbackView() }
        .sheet(item: $editor) { mode in
            DirectoryEditor(model: model, mode: mode) { id in
                tab = .added
                model.selectedId = id
            }
        }
        .sheet(isPresented: $batchSetup) {
            BatchSetup(model: model, tools: available.filter(\.eligibleForSetup)) {
                tab = .added
            }
        }
        .alert(tr("操作未完成"), isPresented: Binding(
            get: { model.actionError != nil }, set: { if !$0 { model.actionError = nil } }
        )) {
            Button(tr("好"), role: .cancel) { model.actionError = nil }
        } message: {
            Text(model.actionError ?? "")
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                DesktopLogo().frame(width: 38, height: 38)
                    .background(DesktopStyle.surface, in: RoundedRectangle(cornerRadius: 11))
                Text("AIState").font(.system(size: 21, weight: .bold))
            }
            .padding(.bottom, 26)
            navigation(tr("工具连接"), icon: "square.stack.3d.up", active: !settings) {
                settings = false
            }
            navigation(tr("设置"), icon: "gearshape", active: settings) { settings = true }
            Spacer()
            navigation(tr("产品反馈"), icon: "bubble.left.and.text.bubble.right", active: false) { feedback = true }
            AppVersionLabel().padding(.horizontal, 12)
        }
        .padding(18)
        .frame(width: 184)
        .background(DesktopStyle.sidebar)
    }

    private func navigation(_ label: String, icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: icon)
                .font(.system(size: 15, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? DesktopStyle.blue : .secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 11)
        }
        .buttonStyle(DesktopActionStyle(appearance: .quiet, selected: active))
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var connectionPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            connectionBanner
            if let error = model.monitorError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(DesktopStyle.warning)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    filters
                    Spacer(minLength: 0)
                    searchField.frame(minWidth: 165, idealWidth: 220, maxWidth: 240)
                }
                VStack(alignment: .leading, spacing: 10) {
                    filters
                    searchField
                }
            }
            ScrollView {
                if tab == .available { availableList } else { instanceList }
            }
        }
        .padding(24)
        .frame(minWidth: 330, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var connectionBanner: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 8) {
                Text(tr("AI 工具"))
                    .font(.system(size: 32, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Text(tr("连接编程工具，同步任务状态"))
                    .font(.subheadline).foregroundStyle(.secondary)
                HStack(spacing: 9) {
                    Button {
                        editor = .add(nil)
                    } label: {
                        Label(tr("添加工具"), systemImage: "plus")
                    }
                    .buttonStyle(DesktopActionStyle(appearance: .prominent))
                    .disabled(model.dashboard.tools.isEmpty || model.busy)
                    Button {
                        Task {
                            refreshing = true
                            await model.refresh()
                            refreshing = false
                        }
                    } label: {
                        Label(tr("重新检查"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(DesktopActionStyle())
                    .disabled(refreshing || model.busy)
                    if refreshing { ProgressView().controlSize(.small) }
                }
                .padding(.top, 9)
                .controlSize(.large)
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                DesktopLogo().frame(width: 142, height: 126)
                DesktopLogo().frame(width: 75, height: 75)
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 17)
        .frame(maxWidth: .infinity, minHeight: 158, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 17).fill(
                LinearGradient(colors: [DesktopStyle.surface, DesktopStyle.banner],
                               startPoint: .leading, endPoint: .trailing)
            )
        }
        .overlay {
            RoundedRectangle(cornerRadius: 17).strokeBorder(DesktopStyle.border)
                .allowsHitTesting(false)
        }
    }

    private var filters: some View {
        HStack(spacing: 5) {
            filter(.added, count: model.dashboard.instances.count)
            filter(.pending, count: model.dashboard.pending.count)
            filter(.available, count: available.count)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func filter(_ item: ConnectionTab, count: Int) -> some View {
        let active = tab == item
        return Button {
            tab = item
        } label: {
            HStack(spacing: 6) {
                Text(tr(item.rawValue)).font(.subheadline.weight(active ? .semibold : .medium))
                Text(count, format: .number)
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background((active ? DesktopStyle.blue : Color.secondary).opacity(0.11), in: Capsule())
            }
            .foregroundStyle(active ? DesktopStyle.blue : .secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
        }
        .buttonStyle(DesktopActionStyle(appearance: .quiet, selected: active))
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(tr("搜索工具"), text: $query).textFieldStyle(.plain)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tr("清空搜索"))
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .modifier(DesktopCard())
    }

    private func matches(_ names: String...) -> Bool {
        query.isEmpty || names.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    private var instanceList: some View {
        let instances = (tab == .pending ? model.dashboard.pending : model.dashboard.instances)
            .filter { matches($0.name, $0.toolName) }
        return VStack(alignment: .leading, spacing: 14) {
            if model.loading {
                ProgressView(tr("正在读取工具")).padding(.vertical)
            } else if instances.isEmpty {
                emptyState(query.isEmpty ? (tab == .pending ? tr("没有待处理的工具") : tr("还没有添加工具")) : tr("没有匹配的工具"))
                if tab == .added && query.isEmpty {
                    Button(tr("查看可添加的工具")) { tab = .available }
                        .buttonStyle(DesktopActionStyle())
                }
            }
            ForEach(ToolGroup.allCases, id: \.self) { group in
                let members = instances.filter { $0.group == group }
                if !members.isEmpty {
                    Text(group.title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(members) { instanceRow($0) }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var availableList: some View {
        let tools = available.filter { matches($0.name) }
        return VStack(alignment: .leading, spacing: 9) {
            if available.contains(where: \.eligibleForSetup) && query.isEmpty {
                Button(tr("批量添加已检测到的工具")) { batchSetup = true }
                    .buttonStyle(DesktopActionStyle())
                    .disabled(model.busy)
                    .padding(.bottom, 4)
            }
            if tools.isEmpty { emptyState(query.isEmpty ? tr("已添加所有检测到的默认目录") : tr("没有匹配的工具")) }
            ForEach(tools) { tool in
                HStack(spacing: 12) {
                    toolIcon(tool.id)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(tool.name).font(.headline)
                        Text(tool.detectionLabel + (tool.defaultDirectory.map { " · \($0)" } ?? ""))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    Button(tr("添加")) { editor = .add(tool.id) }
                        .buttonStyle(DesktopActionStyle())
                        .disabled(model.busy)
                }
                .padding(13)
                .modifier(DesktopCard())
            }
        }
        .padding(.vertical, 4)
    }

    private func instanceRow(_ instance: ToolInstance) -> some View {
        HStack(spacing: 12) {
            Button {
                model.selectedId = instance.id
            } label: {
                HStack(spacing: 12) {
                    toolIcon(instance.tool)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(instance.name).font(.headline).lineLimit(1)
                        instanceStatus(instance)
                        if instance.group == .pending, !tr(instance.hint).isEmpty {
                            Text(tr(instance.hint)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        if let event = instance.lastEvent {
                            Label(event, systemImage: "clock").font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary).lineLimit(1)
                                .help((Language.english ? "Latest event: \(event)" : "最近事件：\(event)"))
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(DesktopActionStyle(appearance: .quiet))
            .help((Language.english ? "View \(instance.name) details" : "查看 \(instance.name) 详情"))
            Toggle(isOn: Binding(
                get: { instance.enabled }, set: { model.setEnabled(instance, $0) }
            )) {
                Text(instance.enabled ? tr("采集已开启") : tr("采集已关闭"))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(instance.enabled ? DesktopStyle.blue : Color.secondary)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .fixedSize()
            .accessibilityLabel((Language.english ? "Collect \(instance.name) events" : "采集 \(instance.name)"))
            .disabled(model.busy)
        }
        .padding(13)
        .modifier(DesktopCard(selected: model.selectedId == instance.id))
        .help(instance.resolvedPath)
    }

    private func toolIcon(_ tool: String) -> some View {
        let tint = DesktopStyle.toolTint(tool)
        let symbol = switch tool {
        case "workbuddy": "bolt.fill"
        case "codebuddy": "chevron.left.forwardslash.chevron.right"
        default: "terminal"
        }
        return Image(systemName: symbol)
            .font(.system(size: 16, weight: .semibold)).foregroundStyle(tint)
            .frame(width: 39, height: 39)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
            .accessibilityHidden(true)
    }

    private func instanceStatus(_ instance: ToolInstance) -> some View {
        let tint: Color
        let symbol: String
        switch instance.group {
        case .verified: (tint, symbol) = (DesktopStyle.success, "checkmark.circle.fill")
        case .pending: (tint, symbol) = (DesktopStyle.warning, "clock")
        case .disabled: (tint, symbol) = (.secondary, "pause.circle")
        }
        return Label(tr(instance.label), systemImage: symbol)
            .font(.caption2.weight(.semibold)).lineLimit(1)
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tint.opacity(0.1), in: Capsule())
    }

    private func emptyState(_ label: String) -> some View {
        VStack(spacing: 9) {
            Image(systemName: query.isEmpty ? "square.stack.3d.up" : "magnifyingglass")
                .font(.system(size: 21, weight: .medium)).foregroundStyle(DesktopStyle.blue)
                .accessibilityHidden(true)
            Text(label).font(.subheadline.weight(.medium))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .modifier(DesktopCard())
    }

    private var settingsPage: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("设置")).font(.system(size: 29, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            settingsForm
        }
        .padding(24)
    }

    private var settingsForm: some View {
        Form {
            Section { LanguagePicker() }
            DesktopDevicesView(sync: model.sync, tools: model.dashboard.instances)
            Section(tr("启动与接入")) {
                Toggle(tr("登录时启动 AIState"), isOn: Binding(
                    get: { model.loginStatus == .enabled || model.loginStatus == .requiresApproval },
                    set: model.setLoginItem
                ))
                if model.loginStatus == .requiresApproval {
                    Button(tr("在系统设置中批准登录项")) { SMAppService.openSystemSettingsLoginItems() }
                }
                Toggle(tr("自动配置原生 Hook"), isOn: $model.autoSetup)
                Text(tr("开启后，AIState 会为新检测到的工具默认目录写入 Hook。工具内的信任步骤仍由你完成。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(tr("隐私")) {
                Toggle(tr("显示并加密同步请求和回复"), isOn: $model.sharePreviews)
                Text(tr("仅同步本轮请求和最终回复的节选。关闭后停止读取并从新快照移除，已离线的设备在下次同步时更新。"))
                    .font(.caption).foregroundStyle(.secondary)
                Toggle(tr("保留授权请求的操作摘要"), isOn: Binding(
                    get: { model.dashboard.summaryEnabled },
                    set: { model.invoke(["summary", $0 ? "on" : "off"]) }
                )).disabled(model.loading || model.busy)
                Text(tr("关闭后，本地面板只显示操作类型。后续采集的事件省略命令和文件路径。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(tr("任务状态")) {
                Toggle(tr("显示 Codex 后台任务"), isOn: $model.showCodexBackground)
                Text(tr("默认隐藏 Codex 的临时后台会话和记忆整理任务。此设置同时影响这台 Mac、已配对的 iPhone 和 Apple Watch。"))
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Text(tr("无新事件后标记为可能已停止"))
                    Spacer()
                    TextField("", text: $staleMinutes)
                        .frame(width: 60)
                        .accessibilityLabel(tr("无新事件的分钟数"))
                    Text(tr("分钟"))
                    Button(tr("保存")) {
                        guard let minutes = Int(staleMinutes) else { return }
                        model.invoke(["desktop", "set-stale-after", String(minutes)])
                    }
                    .disabled(model.busy || staleMinutes == String(model.dashboard.staleAfterMinutes)
                              || !(1...1440).contains(Int(staleMinutes) ?? 0))
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(DesktopCard())
        .onReceive(model.$dashboard.map(\.staleAfterMinutes).removeDuplicates()) {
            staleMinutes = String($0)
        }
    }
}
