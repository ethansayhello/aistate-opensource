import AppKit
import SwiftUI

extension TaskState {
    var tint: Color {
        switch self {
        case .awaitingApproval: .orange
        case .waitingReply: .purple
        case .error: .red
        case .running: .blue
        case .completed: .green
        case .stale, .idle, .interrupted: .secondary
        }
    }
}

struct StatusPanel: View {
    @AppStorage(Language.key, store: Language.defaults) private var language = "auto"
    @ObservedObject var model: AppModel
    let taskListHeight: CGFloat
    let openConnections: () -> Void

    var body: some View {
        let sessions = model.visibleSessions
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                DesktopLogo().frame(width: 41, height: 41)
                    .background(DesktopStyle.surface, in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 3) {
                    Text(tr("任务状态")).font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    Text("AIState").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                if model.loading {
                    ProgressView().controlSize(.small)
                } else {
                    let tint = model.monitorError == nil ? DesktopStyle.success : DesktopStyle.warning
                    Label(model.monitorError == nil ? tr("采集正常") : tr("采集异常"),
                          systemImage: "circle.fill")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(tint)
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(tint.opacity(0.09), in: Capsule())
                }
            }
            .padding(11)
            .background(DesktopStyle.banner, in: RoundedRectangle(cornerRadius: 12))
            if let error = model.monitorError {
                Text(error).font(.caption).foregroundStyle(DesktopStyle.warning).lineLimit(2)
            }
            if sessions.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.loading ? tr("正在读取会话") : tr("当前没有活动任务"))
                        .font(.headline)
                    if !model.loading && model.dashboard.instances.isEmpty {
                        Text(tr("在连接页添加 AI 工具。"))
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .modifier(DesktopCard())
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(sessions) { session in
                            SessionCard(session: session)
                        }
                    }
                }
                .frame(maxHeight: taskListHeight)
                .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack(spacing: 10) {
                Button(action: openConnections) {
                    Label(tr("连接与设置"), systemImage: "slider.horizontal.3")
                }
                .buttonStyle(DesktopActionStyle(appearance: .prominent))
                Spacer()
                Button { NSApp.terminate(nil) } label: {
                    Label(tr("退出 AIState"), systemImage: "power")
                }
                .buttonStyle(DesktopActionStyle())
            }
        }
        .environment(\.locale, Language.locale(language))
        .id(language)
        .padding(16)
        .frame(width: 358)
        .background(DesktopStyle.canvas)
    }
}

private struct SessionCard: View {
    let session: TaskSession

    private var taskName: String { session.preview?.query ?? session.displayTitle }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Label(tr(session.label), systemImage: session.state.symbol)
                    .font(.subheadline.weight(.semibold)).foregroundStyle(session.state.tint)
                    .fixedSize()
                Spacer()
                HStack(spacing: 6) {
                    let tint = DesktopStyle.toolTint(session.source ?? session.toolName.lowercased())
                    Text(session.toolName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(tint)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(tint.opacity(0.12), in: Capsule())
                        .layoutPriority(1)
                    if let project = TaskTitle.projectName(session.project), session.sessionTitle != nil, project != taskName {
                        Text(project).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
            }
            Text(taskName).font(.headline).lineLimit(2).help(taskName).privacySensitive()
            if let reply = session.preview?.reply {
                Text(reply).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                    .help(reply).privacySensitive()
            }
            HStack(spacing: 6) {
                Text((Language.english ? "Total calls: \(session.toolCalls)" : "累计调用 \(session.toolCalls) 次")).fixedSize()
                if session.preview == nil, let tool = session.lastTool {
                    Text("·  \(tool)").lineLimit(1).help(tool)
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 5) {
                if let duration = session.completedDurationMs {
                    Text((Language.english ? "Duration \(Duration.milliseconds(duration).formatted(.time(pattern: .hourMinuteSecond)))" : "本轮耗时 \(Duration.milliseconds(duration).formatted(.time(pattern: .hourMinuteSecond)))"))
                } else if let start = session.start, start <= .now {
                    Text(tr("本轮耗时"))
                    Text(start, style: .timer)
                }
                if let end = session.completedAtMs {
                    Spacer(minLength: 0)
                    let date = Date(timeIntervalSince1970: Double(end) / 1000)
                    Text((Language.english ? "Completed at \(date.formatted(date: .omitted, time: .standard))" : "完成于 \(date.formatted(date: .omitted, time: .standard))"))
                }
            }
            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            if session.state == .awaitingApproval {
                if let approval = session.approval {
                    Text(approval.summary.map(approvalText) ?? approval.action.map(tr) ?? tr("有操作需要确认"))
                        .foregroundStyle(approval.destructive ? Color.red : Color.primary)
                        .font(.subheadline).lineLimit(3)
                    if let reason = approval.reason {
                        Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    ForEach(Array(approval.files.enumerated()), id: \.offset) { _, file in
                        Text(file).font(.system(.caption, design: .monospaced)).lineLimit(1)
                    }
                    if approval.fileCount > approval.files.count {
                        Text((Language.english ? "Files: \(approval.fileCount)" : "共 \(approval.fileCount) 个文件")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(tr("请回到电脑上确认")).font(.caption.weight(.medium)).foregroundStyle(.orange)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(DesktopCard())
    }
}
