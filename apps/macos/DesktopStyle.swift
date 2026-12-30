import AppKit
import SwiftUI

enum DesktopStyle {
    static let canvas = color(0xF6F8FC)
    static let sidebar = color(0xEEF3F9)
    static let surface = color(0xFFFFFF)
    static let highlight = color(0xE1EBFA)
    static let banner = color(0xEBF3FE)
    static let border = color(0xDCE5F0)
    static let blue = color(0x2B5198)
    static let success = color(0x187358)
    static let warning = color(0x8E5418)

    static func toolTint(_ tool: String) -> Color {
        switch tool {
        case "workbuddy": success
        case "codebuddy": color(0x7543AD)
        default: blue
        }
    }

    private static func color(_ rgb: UInt32) -> Color {
        Color(red: Double((rgb >> 16) & 255) / 255,
              green: Double((rgb >> 8) & 255) / 255,
              blue: Double(rgb & 255) / 255)
    }
}

struct DesktopLogo: View {
    static let artwork = Bundle.main.url(forResource: "AIStateLogo", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }

    static let menuWidth: CGFloat = 26
    static func menuBarImage(badge: NSColor?) -> NSImage? {
        guard let artwork else { return nil }
        let image = NSImage(size: NSSize(width: menuWidth, height: 22), flipped: false) { bounds in
            // The logo has transparent vertical padding, so its mark fits the menu bar.
            artwork.draw(in: NSRect(x: 0, y: bounds.midY - 12.5, width: 25, height: 25))
            if let badge {
                let dot = NSBezierPath(ovalIn: NSRect(x: bounds.maxX - 7.5, y: 2.5, width: 5, height: 5))
                badge.setFill()
                dot.fill()
                NSColor.white.setStroke()
                dot.lineWidth = 1
                dot.stroke()
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    var body: some View {
        Group {
            if let artwork = Self.artwork {
                Image(nsImage: artwork).resizable().scaledToFit()
            } else {
                Image(systemName: "terminal.fill").resizable().scaledToFit()
                    .foregroundStyle(DesktopStyle.blue)
            }
        }
        .accessibilityHidden(true)
    }
}

struct DesktopCard: ViewModifier {
    var selected = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14)
        content
            .background(DesktopStyle.surface, in: shape)
            .overlay {
                shape.strokeBorder(selected ? DesktopStyle.blue : DesktopStyle.border, lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

struct DesktopActionStyle: ButtonStyle {
    enum Appearance {
        case prominent, bordered, quiet
    }

    var appearance: Appearance = .bordered
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        Action(configuration: configuration, appearance: appearance, selected: selected)
    }

    private struct Action: View {
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.controlSize) private var controlSize
        @State private var hovered = false
        let configuration: Configuration
        let appearance: Appearance
        let selected: Bool

        private var engaged: Bool { isEnabled && (hovered || configuration.isPressed) }

        private var filling: Color {
            if engaged {
                return DesktopStyle.blue.opacity(configuration.isPressed ? 0.20 : 0.11)
            }
            if selected || appearance == .prominent { return DesktopStyle.highlight }
            return appearance == .bordered ? DesktopStyle.surface : .clear
        }

        private var outline: Color {
            if engaged { return DesktopStyle.blue.opacity(configuration.isPressed ? 0.72 : 0.48) }
            return appearance == .quiet ? .clear : DesktopStyle.border
        }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 8)
            let compact = controlSize == .small || controlSize == .mini
            configuration.label
                .font(appearance == .quiet ? nil : .subheadline.weight(.semibold))
                .foregroundStyle(appearance == .prominent ? DesktopStyle.blue : Color.primary)
                .padding(.horizontal, appearance == .quiet ? 0 : (compact ? 8 : 12))
                .padding(.vertical, appearance == .quiet ? 0 : (compact ? 5 : 8))
                .background(filling, in: shape)
                .overlay { shape.strokeBorder(outline).allowsHitTesting(false) }
                .contentShape(shape)
                .onHover { hovered = $0 }
                .opacity(isEnabled ? 1 : 0.42)
        }
    }
}
