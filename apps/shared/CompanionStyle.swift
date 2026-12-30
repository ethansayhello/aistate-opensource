import SwiftUI

enum CompanionStyle {
    static let canvas = Color(rgb: 0xF6F8FC)
    static let banner = Color(rgb: 0xEBF3FE)
    static let border = Color(rgb: 0xDCE5F0)
    static let blue = Color(rgb: 0x2B5198)
    static let ink = Color(rgb: 0x20334F)
    static let muted = Color(rgb: 0x596D89)
    static let green = Color(rgb: 0x187358)

    static func appearance(_ state: String) -> (icon: String, tint: Color) {
        switch state {
        case "running": ("bolt.fill", Color(rgb: 0x1867CE))
        case "completed": ("checkmark", green)
        case "awaiting_approval": ("exclamationmark", Color(rgb: 0xA75809))
        case "waiting_reply": ("ellipsis.bubble.fill", Color(rgb: 0x8840B1))
        case "error": ("xmark", Color(rgb: 0xBF373F))
        case "stale": ("clock.badge.exclamationmark", muted)
        default: ("moon.fill", muted)
        }
    }
}

private extension Color {
    init(rgb: Int) {
        self.init(red: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255,
                  blue: Double(rgb & 255) / 255)
    }
}

struct RobotMark: View {
    let size: CGFloat
    var body: some View {
        Image("Robot").resizable().scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct PhaseLabel: View {
    let state: String
    var body: some View {
        let style = CompanionStyle.appearance(state)
        HStack(spacing: 5) {
            Image(systemName: style.icon).font(.caption2.bold()).accessibilityHidden(true)
            Text(SyncUI.label(state))
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(style.tint)
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(style.tint.opacity(0.09), in: Capsule())
        .fixedSize(horizontal: true, vertical: false)
    }
}

extension View {
    func companionCard(_ radius: CGFloat = 18) -> some View {
        background(.white, in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(CompanionStyle.border))
            .contentShape(RoundedRectangle(cornerRadius: radius))
    }
}

struct TaskButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.74 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}
