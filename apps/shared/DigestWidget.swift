import SwiftUI
import WidgetKit

struct DigestEntry: TimelineEntry {
    let date: Date
    let digest: CompanionDigest
}

struct DigestProvider: TimelineProvider {
    func placeholder(in context: Context) -> DigestEntry { DigestEntry(date: .now, digest: CompanionDigest()) }
    func getSnapshot(in context: Context, completion: @escaping (DigestEntry) -> Void) {
        completion(DigestEntry(date: .now, digest: CompanionStore.digest.at(SyncUI.now)))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<DigestEntry>) -> Void) {
        let digest = CompanionStore.digest
        let now = SyncUI.now
        let deadlines = Set((digest.errorDeadlines ?? []) + (digest.completedDeadlines ?? []))
        let times = [now] + deadlines.filter { $0 > now }.sorted()
        let entries = times.map { DigestEntry(date: SyncUI.date($0), digest: digest.at($0)) }
        completion(Timeline(entries: entries, policy: .never))
    }
}

struct DigestWidget: Widget {
    let kind = "AIStateSummary"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: DigestProvider()) { entry in
            DigestView(entry: entry).containerBackground(for: .widget) { DigestBackground() }
        }
        .configurationDisplayName(tr("AIState 任务汇总"))
        .description(tr("查看运行中和待确认的 AI 任务。"))
        #if os(watchOS)
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline, .accessoryCorner])
        #else
        .supportedFamilies([.systemSmall, .accessoryRectangular, .accessoryCircular, .accessoryInline])
        #endif
    }
}

private struct DigestBackground: View {
    @Environment(\.widgetFamily) var family
    var body: some View {
        #if os(iOS)
        if family == .systemSmall { CompanionStyle.banner } else { Color.clear }
        #else
        Color.clear
        #endif
    }
}

private struct DigestView: View {
    @Environment(\.widgetFamily) var family
    let entry: DigestEntry

    var body: some View {
        switch family {
        case .accessoryCircular:
            VStack(spacing: 2) {
                Image(systemName: entry.digest.symbol)
                Text("\(max(entry.digest.approvals, entry.digest.errors, entry.digest.running))")
                    .font(.headline.monospacedDigit())
            }
        case .accessoryInline:
            Label(entry.digest.headline, systemImage: entry.digest.symbol)
        #if os(iOS)
        case .systemSmall:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 5) {
                    RobotMark(size: 36)
                    Text("AIState").font(.headline)
                }
                Label(entry.digest.headline, systemImage: entry.digest.symbol)
                    .font(.subheadline.bold()).foregroundStyle(CompanionStyle.blue)
                Text((Language.english ? "Running \(entry.digest.running) · Done \(entry.digest.completed)" : "运行 \(entry.digest.running) · 完成 \(entry.digest.completed)"))
                    .font(.caption).foregroundStyle(CompanionStyle.muted)
            }.foregroundStyle(CompanionStyle.ink)
        #endif
        default:
            VStack(alignment: .leading, spacing: 4) {
                Label(entry.digest.headline, systemImage: entry.digest.symbol)
                    .font(.headline).lineLimit(1)
                Text((Language.english ? "Running \(entry.digest.running) · Done \(entry.digest.completed)" : "运行 \(entry.digest.running) · 完成 \(entry.digest.completed)"))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}
