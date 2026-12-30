import AppKit
import SwiftUI

enum DirectoryEditorMode: Identifiable {
    case add(String?)
    case move(ToolInstance)

    var id: String {
        switch self {
        case .add(let tool): "add-\(tool ?? "")"
        case .move(let instance): "move-\(instance.id)"
        }
    }

    var title: String {
        switch self {
        case .add: tr("添加 AI 工具")
        case .move: tr("修改配置位置")
        }
    }
}

struct DirectoryEditor: View {
    @AppStorage(Language.key, store: Language.defaults) private var language = "auto"
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: AppModel
    let mode: DirectoryEditorMode
    let onSaved: (String) -> Void
    @State private var toolId = ""
    @State private var directory = ""
    @State private var displayName = ""
    @State private var validation: ValidatedDirectory?
    @State private var validatedInput: Input?
    @State private var validationError: String?
    @State private var saveError: String?
    @State private var deferHook = false
    @State private var confirmLocation = false

    private struct Input: Equatable {
        var tool: String
        var directory: String
        var language: String
    }

    private var tool: SupportedTool? { model.dashboard.tools.first { $0.id == toolId } }
    private var input: Input { Input(tool: toolId, directory: directory.trimmingCharacters(in: .whitespacesAndNewlines), language: language) }
    private var directoryArguments: [String] { input.directory.isEmpty ? [] : ["--dir=\(input.directory)"] }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                DesktopLogo().frame(width: 38, height: 38)
                    .background(DesktopStyle.banner, in: RoundedRectangle(cornerRadius: 10))
                Text(mode.title).font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
            }
            if case .add = mode {
                Picker(tr("工具类型"), selection: $toolId) {
                    ForEach(model.dashboard.tools) { tool in
                        Text(tool.name + (tool.defaultAdded ? tr(" · 默认目录已添加") : "")).tag(tool.id)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(tr("配置目录")).font(.subheadline.weight(.semibold))
                HStack {
                    TextField(tool?.defaultDirectory ?? tr("输入绝对路径或以 ~ 开头的路径"), text: $directory)
                    Button(tr("选择…"), action: chooseDirectory)
                }
                if let validationError {
                    Text(validationError).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                } else if let validation {
                    Label(validation.resolvedPath, systemImage: "checkmark.circle")
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    ForEach(validation.warnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                } else {
                    Text(tr("正在检查目录…")).font(.caption).foregroundStyle(.secondary)
                }
            }
            if case .add = mode {
                VStack(alignment: .leading, spacing: 6) {
                    Text(tr("显示名称")).font(.subheadline.weight(.semibold))
                    TextField(validation?.displayName ?? tool?.name ?? "", text: $displayName)
                }
                Toggle(tr("只添加，暂不写入 Hook"), isOn: $deferHook)
            }
            if let saveError {
                Text(saveError).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button(tr("取消")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.busy)
                Button(buttonTitle) {
                    if validation?.requiresConfirmation == true {
                        confirmLocation = true
                    } else {
                        save(force: false)
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.busy || validation == nil || validatedInput != input)
            }
        }
        .padding(22)
        .frame(width: 500)
        .onAppear {
            switch mode {
            case .add(let preferred):
                toolId = preferred ?? model.dashboard.tools.first?.id ?? ""
            case .move(let instance):
                toolId = instance.tool
                directory = instance.resolvedPath
            }
        }
        .task(id: input) { await validate(input) }
        .alert(tr("使用此配置目录？"), isPresented: $confirmLocation) {
            Button(tr("取消"), role: .cancel) {}
            Button(tr("继续")) { save(force: true) }
        } message: {
            Text(tr("缺少此工具的特征文件。请确认该工具实际使用此目录。"))
        }
        .interactiveDismissDisabled(model.busy)
    }

    private var buttonTitle: String {
        switch mode {
        case .add: deferHook ? tr("添加") : tr("添加并启用")
        case .move: tr("保存位置")
        }
    }

    private func validate(_ candidate: Input) async {
        validation = nil
        validatedInput = nil
        validationError = nil
        saveError = nil
        guard !candidate.tool.isEmpty else { return }
        if case .move = mode, candidate.directory.isEmpty {
            validationError = tr("请选择新目录，或填写配置目录路径。")
            return
        }
        do {
            try await Task.sleep(for: .milliseconds(250))
            let arguments = ["desktop", "validate", candidate.tool]
                + (candidate.directory.isEmpty ? [] : ["--dir=\(candidate.directory)"])
            let result = try await Bridge.request(ValidatedDirectory.self, arguments)
            try Task.checkCancellation()
            guard input == candidate else { return }
            validation = result
            validatedInput = candidate
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, input == candidate else { return }
            validationError = error.localizedDescription
        }
    }

    private func chooseDirectory() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.showsHiddenFiles = true
        picker.allowsMultipleSelection = false
        if let path = validation?.resolvedPath {
            picker.directoryURL = URL(fileURLWithPath: path, isDirectory: true)
        }
        picker.begin { response in
            if response == .OK, let url = picker.url { directory = url.path }
        }
    }

    private func save(force: Bool) {
        guard validation != nil, validatedInput == input else { return }
        saveError = nil
        Task {
            do {
                let id = try await model.change {
                    switch mode {
                    case .add:
                        guard let tool else { throw LocalError(message: tr("请选择工具。")) }
                        let result = try await Bridge.request(AddedInstance.self,
                            model.addArguments(tool: tool, directory: input.directory, name: displayName,
                                               force: force, deferHook: deferHook))
                        return result.id
                    case .move(let instance):
                        var arguments = ["move", instance.id] + directoryArguments
                        if force { arguments.append("--force") }
                        try await Bridge.run(arguments)
                        return instance.id
                    }
                }
                onSaved(id)
                dismiss()
            } catch {
                saveError = error.localizedDescription
            }
        }
    }
}

struct BatchSetup: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: AppModel
    let tools: [SupportedTool]
    let onSaved: () -> Void
    @State private var selected: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(tr("批量添加 AI 工具")).font(.title2.bold())
            Text(tr("为所选工具的默认目录写入 Hook。")).foregroundStyle(.secondary)
            ForEach(tools) { tool in
                Toggle(isOn: Binding(
                    get: { selected.contains(tool.id) },
                    set: { if $0 { selected.insert(tool.id) } else { selected.remove(tool.id) } }
                )) {
                    VStack(alignment: .leading) {
                        Text(tool.name)
                        Text(tool.defaultDirectory ?? "").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Spacer()
                Button(tr("取消")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.busy)
                Button(tr("添加并启用")) {
                    Task {
                        await model.addDefaults(tools.filter { selected.contains($0.id) })
                        onSaved()
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction).disabled(selected.isEmpty || model.busy)
            }
        }
        .padding(22)
        .frame(width: 440)
        .onAppear { selected = Set(tools.map(\.id)) }
        .interactiveDismissDisabled(model.busy)
    }
}

struct InstanceDetails: View {
    @ObservedObject var model: AppModel
    let instance: ToolInstance
    let editDirectory: () -> Void
    let close: () -> Void
    @State private var expanded: Bool
    @State private var rename = false
    @State private var nameDraft = ""
    @State private var removal = false
    @State private var restore = false
    @State private var inlineError: String?
    @State private var showDiagnostic = false

    init(model: AppModel, instance: ToolInstance,
         editDirectory: @escaping () -> Void, close: @escaping () -> Void) {
        self.model = model
        self.instance = instance
        self.editDirectory = editDirectory
        self.close = close
        _expanded = State(initialValue: instance.group != .verified)
    }

    private var next: ToolInstance? {
        let pending = model.dashboard.pending
        if let index = pending.firstIndex(where: { $0.id == instance.id }) {
            guard pending.count > 1 else { return nil }
            return pending[(index + 1) % pending.count]
        }
        return pending.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text(tr("工具接入详情")).font(.headline)
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark")
                }.buttonStyle(.borderless).accessibilityLabel(tr("关闭详情"))
            }
            HStack {
                Text(instance.name).font(.title2.bold()).lineLimit(2)
                Button {
                    nameDraft = instance.name
                    rename = true
                } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless).accessibilityLabel(tr("修改显示名称"))
                    .disabled(model.busy)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    Label(tr(instance.label), systemImage: instance.group == .verified ? "checkmark.circle.fill" : "circle")
                        .font(.headline)
                        .foregroundStyle(instance.group == .verified ? DesktopStyle.success : Color.primary)
                    Text(tr(instance.hint).isEmpty ? tr("已收到真实状态，任务状态会随工作事件更新。") : tr(instance.hint))
                        .font(.callout).foregroundStyle(.secondary)
                    if let detail = instance.detail { Text(collectorMessage(detail)).font(.caption).foregroundStyle(.orange) }
                    if let inlineError { Text(inlineError).font(.caption).foregroundStyle(.red) }
                    Divider()
                    DisclosureGroup(tr("设置与接入详情"), isExpanded: $expanded) {
                        detailSettings.padding(.top, 8)
                    }
                    if instance.needsRepair {
                        Button(instance.status == "not_hooked" ? tr("启用 Hook") : tr("重新配置接入")) {
                            model.invoke(["reinstall", instance.id])
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!instance.canRepair || model.busy)
                    }
                    Button(tr("测试到 iPhone 的链路…")) { showDiagnostic = true }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Button(tr("修改配置位置…"), action: editDirectory).disabled(model.busy)
                Spacer()
                if let next {
                    Button(tr("下一项待处理")) { model.selectedId = next.id }.buttonStyle(.link)
                }
            }
        }
        .padding(17)
        .sheet(isPresented: $showDiagnostic) {
            ConnectionDiagnostic(sync: model.sync, instance: instance)
        }
        .sheet(isPresented: $rename) {
            VStack(alignment: .leading, spacing: 12) {
                Text(tr("修改显示名称")).font(.headline)
                TextField(tr("显示名称"), text: $nameDraft)
                HStack {
                    Spacer()
                    Button(tr("取消")) { rename = false }.keyboardShortcut(.cancelAction)
                    Button(tr("保存")) {
                        model.invoke(["rename", instance.id, "--", nameDraft])
                        rename = false
                    }.keyboardShortcut(.defaultAction)
                        .disabled(model.busy || nameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(20).frame(width: 330)
        }
        .sheet(isPresented: $removal) { removalSheet }
    }

    private var detailSettings: some View {
        VStack(alignment: .leading, spacing: 11) {
            ForEach(Array(instance.steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .top) {
                    if step.state == "done" {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Text("\(index + 1)").monospacedDigit()
                            .foregroundStyle(step.state == "current" ? Color.accentColor : Color.secondary)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(tr(step.title)).fontWeight(step.state == "current" ? .bold : .medium)
                        Text(tr(step.detail)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Text(instance.lastEvent.map { (Language.english ? "Event received · \($0)" : "已收到真实事件 · \($0)") } ?? tr("尚未收到事件"))
                .font(.caption).foregroundStyle(.secondary)
            pathField(instance.directorySource == "default" ? tr("自动识别位置") : tr("自定义位置"),
                      instance.resolvedPath)
            Toggle(tr("采集开关"), isOn: Binding(
                get: { instance.enabled }, set: { model.setEnabled(instance, $0) }
            )).toggleStyle(.switch).controlSize(.small).disabled(model.busy)
            if !tr(instance.confirmHelp).isEmpty {
                DisclosureGroup((Language.english ? "How do I confirm in \(instance.toolName)?" : "怎样在 \(instance.toolName) 完成确认？")) {
                    Text(tr(instance.confirmHelp)).font(.caption).textSelection(.enabled).padding(.top, 5)
                }
            }
            DisclosureGroup(tr("高级信息")) {
                VStack(alignment: .leading, spacing: 8) {
                    pathField(tr("Hook 配置文件"), instance.hookFile)
                    pathField(tr("适配事件"), instance.hookEvents.joined(separator: "、"))
                    pathField(tr("配置校验"), tr(instance.verification))
                    pathField(tr("适配器版本"), instance.adapterVersion)
                    pathField(tr("配置备份"), instance.backups.isEmpty ? tr("暂无备份") : instance.backups.joined(separator: "\n"))
                }.padding(.top, 6)
            }
            if instance.canRepair && !instance.needsRepair {
                Button(tr("重新配置接入")) { model.invoke(["reinstall", instance.id]) }.disabled(model.busy)
            }
            Button(tr("移除接入…"), role: .destructive) {
                restore = false
                inlineError = nil
                removal = true
            }.disabled(model.busy)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pathField(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption.weight(.medium))
            Text(value).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var removalSheet: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text((Language.english ? "Remove \(instance.name)?" : "移除 \(instance.name) 的接入？")).font(.headline)
            Picker(tr("移除方式"), selection: $restore) {
                Text(tr("只删除 AIState 写入的条目")).tag(false)
                if instance.restoreBackup != nil { Text(tr("从备份恢复整个配置文件")).tag(true) }
            }.pickerStyle(.radioGroup)
            if restore, let backup = instance.restoreBackup {
                Text(tr("配置中后来做的修改将被覆盖。恢复前会另存当前配置。")).foregroundStyle(.orange)
                Text(backup).font(.caption).textSelection(.enabled)
            }
            if let inlineError { Text(inlineError).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(tr("取消")) { removal = false }.keyboardShortcut(.cancelAction).disabled(model.busy)
                Button(tr("移除"), role: .destructive, action: removeInstance).disabled(model.busy)
            }
        }
        .padding(20)
        .frame(width: 410)
        .interactiveDismissDisabled(model.busy)
    }

    private func removeInstance() {
        Task {
            var arguments = ["remove", instance.id]
            if restore { arguments.append("--restore-backup") }
            do {
                _ = try await model.change { try await Bridge.run(arguments) }
                removal = false
                close()
            } catch {
                inlineError = error.localizedDescription
            }
        }
    }
}

private struct ConnectionDiagnostic: View {
    private struct LocalResult: Decodable, Sendable {
        let hook: Bool
        let queued: Bool
        let aggregated: Bool
    }

    @Environment(\.dismiss) private var dismiss
    @ObservedObject var sync: DesktopSync
    let instance: ToolInstance
    @State private var peerID = ""
    @State private var result: LocalResult?
    @State private var transmitted = false
    @State private var received = false
    @State private var error: String?
    @State private var job: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text((Language.english ? "Test \(instance.name) connection" : "测试 \(instance.name) 的链路")).font(.title2.bold())
            Text(tr("使用独立测试队列，接入验证状态沿用真实工具事件。")).foregroundStyle(.secondary)
            if sync.peers.isEmpty {
                Text(tr("配对 iPhone 后可测试接收回执。")).foregroundStyle(.secondary)
            } else {
                Picker(tr("接收设备"), selection: $peerID) {
                    ForEach(sync.peers) { peer in Text(peer.name).tag(peer.id) }
                }.disabled(job != nil)
            }
            stage(tr("Hook 采集程序"), result?.hook)
            stage(tr("本地事件队列"), result?.queued)
            stage(tr("状态归并"), result?.aggregated)
            stage(tr("云端同步"), transmitted ? true : nil)
            stage(tr("iPhone 收件回执"), received ? true : nil)
            if let error { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
            HStack {
                Spacer()
                if job != nil { ProgressView().controlSize(.small) }
                Button(job == nil ? tr("关闭") : tr("取消")) {
                    job?.cancel()
                    dismiss()
                }.keyboardShortcut(.cancelAction)
                Button(tr("开始测试"), action: start).buttonStyle(.borderedProminent).disabled(job != nil)
            }
        }
        .padding(22)
        .frame(width: 440)
        .onAppear { peerID = sync.peers.first?.id ?? "" }
        .onDisappear { job?.cancel() }
    }

    private func stage(_ name: String, _ passed: Bool?) -> some View {
        HStack {
            Text(name)
            Spacer()
            Text(passed.map { $0 ? tr("通过") : tr("失败") } ?? tr("待测"))
                .foregroundStyle(passed.map { $0 ? Color.green : Color.red } ?? .secondary)
        }
    }

    private func start() {
        result = nil
        transmitted = false
        received = false
        error = nil
        job = Task {
            defer { job = nil }
            do {
                let local = try await Bridge.request(LocalResult.self, ["desktop", "diagnose", instance.tool])
                try Task.checkCancellation()
                result = local
                guard local.hook && local.queued && local.aggregated,
                      let peer = sync.peers.first(where: { $0.id == peerID }) else { return }
                try await sync.diagnosePhone(peer) { transmitted = true }
                received = true
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
