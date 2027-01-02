import SwiftUI

// ActivityKit renders the small family in the Apple Watch Smart Stack.
struct ActivityCard: View {
    let state: ActivityState
    let detail: ActivityDetail?
    let compact: Bool
    let previews: Bool
    let hidden: Bool
    let expired: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        Group {
            if !expired, previews, !hidden, let rows = detail?.rows, rows.count > 1 {
                VStack(spacing: compact ? 3 : 10) {
                    task(rows[0], extra: 0)
                    Rectangle().fill(.primary.opacity(0.15)).frame(height: 0.5)
                        .padding(.leading, compact ? 24 : 47)
                    task(rows[1], extra: detail?.more ?? max(0, rows.count - 2))
                }
            } else {
                single
            }
        }
        .padding(.horizontal, compact ? 0 : 4)
        .padding(.vertical, compact ? 0 : 4)
        .lineLimit(1)
        .dynamicTypeSize(...DynamicTypeSize.large)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var single: some View {
        let tool = detail?.tool ?? "AIState"
        let title = detail?.heading(watch: compact, previews: previews, hidden: hidden)
        return VStack(alignment: .leading, spacing: compact ? 4 : 6) {
            HStack(spacing: compact ? 5 : 8) {
                logo(tool, size: compact ? 18 : 26)
                metadata(tool, start: expired || compact ? nil : state.started, end: state.finished)
                Spacer(minLength: 0)
                badge(state.phase, summary: true)
            }
            if let title, title != tool {
                Text(title).font(compact ? .caption.bold() : .headline).privacySensitive()
            }
            if !compact, previews, !hidden, let query = detail?.query, query != title {
                Text(query).font(.subheadline).foregroundStyle(Color.primary.opacity(0.75)).privacySensitive()
            }
            if compact && !expired && state.started != nil {
                elapsed(state.started, end: state.finished).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func task(_ row: ActivityDetail.Row, extra: Int) -> some View {
        let heading = row.heading(watch: compact)
        return HStack(spacing: compact ? 6 : 11) {
            logo(row.tool, size: compact ? 18 : 36)
            VStack(alignment: .leading, spacing: compact ? 1 : 3) {
                HStack(spacing: 5) {
                    Text(heading).font(.system(size: compact ? 12 : 15, weight: .semibold)).privacySensitive()
                    Spacer(minLength: 0)
                    if !compact { badge(row.phase) }
                }
                HStack(spacing: 4) {
                    metadata(row.tool, start: compact ? nil : row.started)
                    Spacer(minLength: 0)
                    if !compact && row.title != heading && row.title != row.tool {
                        Text(row.title).foregroundStyle(Color.primary.opacity(0.72)).privacySensitive()
                    }
                    if extra > 0 { Text("+\(extra)").monospacedDigit().fixedSize() }
                    if compact { badge(row.phase) }
                }
                .font(.system(size: compact ? 10 : 12)).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func logo(_ tool: String, size: CGFloat) -> some View {
        let asset = switch tool.lowercased() {
        case "codex": "Codex"
        case "workbuddy": "WorkBuddy"
        case "codebuddy": "CodeBuddy"
        default: "Robot"
        }
        return Image(asset).renderingMode(.original).resizable().scaledToFit()
            .frame(width: size, height: size).scaleEffect(asset == "Robot" ? 1 : 1.2)
            .accessibilityHidden(true)
    }

    private func metadata(_ tool: String, start: Int64?, end: Int64? = nil) -> some View {
        HStack(spacing: 5) {
            Text(tool).fontWeight(.semibold).layoutPriority(1)
            if let start {
                Text("·").accessibilityHidden(true)
                elapsed(start, end: end)
            }
        }
        .font(.system(size: compact ? 10 : 12)).foregroundStyle(Color.primary.opacity(0.74))
        .layoutPriority(1)
    }

    @ViewBuilder private func elapsed(_ start: Int64?, end: Int64?) -> some View {
        if let start {
            if let end {
                Text(Duration.milliseconds(max(0, end - start)).formatted(.time(pattern: .hourMinuteSecond)))
                    .monospacedDigit()
            } else {
                Text(SyncUI.date(start), style: .timer).monospacedDigit()
                    .multilineTextAlignment(.leading).frame(width: 62, alignment: .leading)
            }
        }
    }

    // Animate only on snapshot changes, never on elapsed-time ticks.
    @ViewBuilder private func statusIcon(_ icon: String, phase: String) -> some View {
        let size: CGFloat = compact ? 10 : 13
        let motion = !expired && !reduceMotion && !dimmed
        let revision = state.revision ?? Int64(state.calls)
        let reply = phase == "waiting_reply"
        let pulse = phase == "awaiting_approval" || phase == "error"
        let animate = motion && (reply || pulse || phase == "completed")
        // Keep the animation transaction alive when a waveform changes to an SF Symbol.
        ZStack {
            if phase == "running" && !expired {
                HStack(spacing: size / 12) {
                    ForEach(0..<5, id: \.self) { index in
                        let height: CGFloat = [0.36, 0.72, 1, 0.6, 0.32][index]
                        ZStack {
                            Capsule()
                                .frame(width: size * 0.13, height: size * height)
                                .id(motion ? revision : 0)
                                .transition(.asymmetric(insertion: .scale(scale: 0.25), removal: .identity))
                        }
                        .animation(motion ? .easeInOut(duration: 0.32).repeatCount(5, autoreverses: true)
                            .delay(Double(index) * 0.08) : nil, value: revision)
                    }
                }
                .transition(.identity)
            } else {
                Image(systemName: icon)
                    .font(.system(size: size * 0.9, weight: .bold))
                    .id(icon)
                    .transition(animate ? .asymmetric(
                        insertion: reply ? .offset(y: -4) : .scale(scale: 0.65).combined(with: .opacity),
                        removal: .identity) : .identity)
            }
        }
        .animation(animate ? (pulse ? .easeInOut(duration: 0.33).repeatCount(3, autoreverses: true)
            : .bouncy(duration: 0.75, extraBounce: 0.25)) : nil, value: phase)
    }

    private func badge(_ phase: String, summary: Bool = false) -> some View {
        let dark = scheme == .dark
        let (icon, tint): (String, Color) = switch expired ? "expired" : phase {
        case "waiting_reply": ("bubble.left.fill", dark ? Color(red: 0.84, green: 0.7, blue: 1) : .indigo)
        case "awaiting_approval": ("exclamationmark.circle.fill", dark ? .orange : Color(red: 0.65, green: 0.32, blue: 0))
        case "completed": ("checkmark.circle.fill", dark ? .mint : Color(red: 0, green: 0.43, blue: 0.26))
        case "error": ("xmark.circle.fill", .red)
        case "running": ("waveform", dark ? .cyan : Color(red: 0.04, green: 0.36, blue: 0.76))
        default: ("arrow.clockwise", .secondary)
        }
        let label = expired ? tr("状态待刷新") : phase == "waiting_reply" ? tr("待回复") : SyncUI.label(phase)
        return HStack(spacing: 3) {
            statusIcon(icon, phase: phase)
                .frame(width: compact ? 10 : 13, height: compact ? 10 : 13)
                .accessibilityHidden(true)
            Text(label)
            if summary && !expired && (!compact || phase == "running") && state.running > (phase == "running" ? 1 : 0) {
                Text(phase == "running" ? "×\(state.running)" :
                    (Language.english ? "· \(state.running) running" : "· \(state.running) 运行中"))
            }
        }
        .font(.system(size: compact ? 10 : 12, weight: .semibold))
        .foregroundStyle(tint).padding(.horizontal, compact ? 4 : 8).padding(.vertical, compact ? 1 : 4)
        .background(tint.opacity(0.13), in: Capsule()).fixedSize()
    }
}
