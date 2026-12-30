import ActivityKit
import SwiftUI
import WidgetKit

@main
struct AIStatePhoneWidgets: WidgetBundle {
    var body: some Widget {
        DigestWidget()
        TaskActivity()
    }
}

private struct TaskActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AIStateActivityAttributes.self) { context in
            ActivitySummary(context: context)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .widgetURL(link(context.state))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.center) { ActivitySummary(context: context) }
            } compactLeading: {
                Image(systemName: symbol(context.state)).foregroundStyle(color(context.state))
            } compactTrailing: {
                if context.isStale {
                    Image(systemName: "arrow.clockwise")
                } else if context.state.running > 1 {
                    Text((Language.english ? "\(context.state.running) tasks" : "\(context.state.running) 项")).monospacedDigit()
                } else if let start = context.state.started {
                    Text(SyncUI.date(start), style: .timer).monospacedDigit()
                } else {
                    Text("\(context.state.running + context.state.approvals)")
                }
            } minimal: {
                Image(systemName: symbol(context.state)).foregroundStyle(color(context.state))
            }
            .widgetURL(link(context.state))
        }
        .supplementalActivityFamilies([.small])
    }

    private func link(_ state: ActivityState) -> URL? { URL(string: "aistate://session/\(state.focus)") }
}

private struct ActivitySummary: View {
    let context: ActivityViewContext<AIStateActivityAttributes>
    private var expired: Bool { context.isStale && ["running", "waiting_reply", "awaiting_approval"].contains(state.phase) }
    @Environment(\.activityFamily) private var family
    private var state: ActivityState { context.state }

    private var details: ActivityDetail? {
        let result = ActivityAccess.read(machine: context.attributes.machine, state: state)
        #if DEBUG
        let flags = [state.detail != nil, result != nil, result?.taskName != nil,
                     result?.query != nil, CompanionStore.showPreviews, CompanionStore.hideProject]
        if CompanionStore.defaults.array(forKey: "activityRenderFlags") as? [Bool] != flags {
            CompanionStore.defaults.set(flags, forKey: "activityRenderFlags")
        }
        #endif
        return result
    }

    var body: some View {
        ActivityCard(state: state, detail: details, compact: family == .small,
                     previews: CompanionStore.showPreviews, hidden: CompanionStore.hideProject,
                     expired: expired)
    }
}

private func symbol(_ state: ActivityState) -> String {
    switch state.phase {
    case "awaiting_approval": "exclamationmark.circle.fill"
    case "error": "xmark.circle.fill"
    case "completed": "checkmark.circle.fill"
    case "waiting_reply": "bubble.left.fill"
    default: "bolt.circle.fill"
    }
}

private func color(_ state: ActivityState) -> Color {
    switch state.phase {
    case "waiting_reply": .purple
    case "awaiting_approval": .orange
    case "error": .red
    case "completed": .green
    default: .blue
    }
}
