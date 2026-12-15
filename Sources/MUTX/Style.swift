import AppKit
import SwiftUI

enum Ink {
    static let accent = Color(rgb: 0xFF5818)
    static let orange = adaptive(0xBE3D06, 0xFF7843)
    static let paper = adaptive(0xFCFCFB, 0x191A1C)
    static let dashboard = adaptive(0xFCFBF8, 0x111112)
    static let panel = adaptive(0xF1F0EC, 0x232326)
    static let well = adaptive(0xEFEEEB, 0x121315)
    static let line = adaptive(0xDFDED9, 0x303034)
    static let muted = adaptive(0x666762, 0xACADAE)
    static let faint = adaptive(0x797A75, 0x97989B)
    static let positive = adaptive(0x147957, 0x61D6A9)
    static let negative = adaptive(0xBA3039, 0xFF8186)
    static let warning = adaptive(0x986109, 0xF5BE59)
    static let selected = adaptive(0xEAE9E5, 0x34363A)
    static let selection = adaptive(0xF8E7DE, 0x452D23)

    static func branch(_ index: Int) -> Color {
        let colors = [
            adaptive(0xE3551A, 0xFF7238), adaptive(0x4C63DD, 0x879DFF),
            adaptive(0x14857B, 0x4FC9B9), adaptive(0x9B4ABD, 0xCC84FF),
            adaptive(0xBE456B, 0xF771A2), adaptive(0xAF7A14, 0xEEBB52),
        ]
        return colors[index % colors.count]
    }

    private static func adaptive(_ light: Int, _ dark: Int) -> Color {
        Color(
            nsColor: NSColor(name: nil) { appearance in
                NSColor(rgb: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light)
            })
    }
}

extension NSColor {
    convenience init(rgb: Int, opacity: CGFloat = 1) {
        self.init(
            srgbRed: CGFloat(rgb >> 16 & 255) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: opacity
        )
    }
}

extension Color {
    init(rgb: Int) { self.init(nsColor: NSColor(rgb: rgb)) }
}

/// Keep the native checkbox and focus ring. Unchecked boxes otherwise disappear into dark rows.
struct ReviewCheckbox: View {
    let title: String
    @Binding var isOn: Bool
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Toggle(title, isOn: $isOn)
            .toggleStyle(.checkbox).labelsHidden()
            .overlay {
                if enabled && !isOn {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(Ink.faint.opacity(0.85), lineWidth: 1)
                        .frame(width: 16, height: 16)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityLabel(title)
    }
}

struct PrimaryAction: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    var emphasized = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(enabled ? (emphasized ? Color(rgb: 0x241006) : Color.white) : Ink.muted)
            .padding(.horizontal, 15)
            .frame(height: 32)
            .background {
                if enabled {
                    let colors =
                        emphasized
                        ? [Color(rgb: 0xFF884A), Color(rgb: 0xFF6D2B)]
                        : [Color(rgb: 0x393A3D), Color(rgb: 0x27282B)]
                    shape.fill(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom))
                        .overlay { shape.strokeBorder(.white.opacity(0.18), lineWidth: 0.75) }
                } else {
                    shape.fill(Ink.selected.opacity(0.62))
                        .overlay { shape.strokeBorder(Ink.line, lineWidth: 0.7) }
                }
            }
            .brightness(enabled && hovered && !configuration.isPressed ? 0.04 : 0)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.84 : 1)
            .contentShape(shape)
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .smooth(duration: 0.14), value: configuration.isPressed)
    }
}

struct ToolButton: View {
    let title: String
    let icon: String
    var active = false
    var action: () -> Void
    @State private var hovered = false

    init(_ title: String, _ icon: String, active: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.active = active
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(active ? Ink.orange : .primary)
                .frame(width: 30, height: 28)
                .background(
                    active ? Ink.selection : (hovered ? Ink.selected : .clear), in: .rect(cornerRadius: 7)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(title)
        .accessibilityLabel(title)
    }
}

struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.muted)
    }
}

struct SearchBox: View {
    let prompt: String
    @Binding var query: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted)
            TextField(prompt, text: $query).textFieldStyle(.plain).font(.system(size: 12))
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 29)
        .background(.primary.opacity(0.055), in: .rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.04)) }
        .font(.system(size: 12))
    }
}

struct Line: View {
    var vertical = false
    var body: some View {
        Rectangle().fill(Ink.line).frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
            .accessibilityHidden(true)
    }
}

struct Empty: View {
    let icon: String
    let title: String
    let hint: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 30, weight: .light)).foregroundStyle(Ink.muted)
                .padding(.bottom, 3)
            Text(title).font(.system(size: 16, weight: .semibold))
            Text(hint).foregroundStyle(Ink.muted).font(.system(size: 13))
                .multilineTextAlignment(.center).lineSpacing(3).frame(maxWidth: 390).textSelection(.enabled)
        }
        .padding(22)
    }
}

extension View {
    func rowHover(selected: Bool = false) -> some View {
        modifier(RowHover(selected: selected))
    }
}

private struct RowHover: ViewModifier {
    let selected: Bool
    @State private var hover = false

    func body(content: Content) -> some View {
        content
            .background(
                selected ? Ink.selected : Color.primary.opacity(hover ? 0.055 : 0), in: .rect(cornerRadius: 8)
            )
            .contentShape(Rectangle())
            .onHover { hover = $0 }
    }
}
