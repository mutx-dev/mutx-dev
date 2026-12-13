import AppKit
import SwiftUI

enum Ink {
    static let accent = Color(rgb: 0xFF5818)
    static let orange = adaptive(0xBE3D06, 0xFF7843)
    static let paper = adaptive(0xFCFCFB, 0x191A1C)
    static let dashboard = adaptive(0xFFFFFF, 0x0F1011)
    static let panel = adaptive(0xF5F5F3, 0x212225)
    static let well = adaptive(0xEFEEEB, 0x121315)
    static let line = adaptive(0xDDDCDA, 0x353639)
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

struct Brand: View {
    var size: CGFloat = 22

    var body: some View {
        Group {
            if let url = Bundle.main.url(forResource: "Mark", withExtension: "png"),
                let image = NSImage(contentsOf: url)
            {
                Image(nsImage: image).resizable()
            } else {
                Image(systemName: "arrow.triangle.merge").resizable().foregroundStyle(Ink.accent)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct Frost: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let result = NSVisualEffectView()
        result.blendingMode = .behindWindow
        result.material = .sidebar
        result.state = .followsWindowActiveState
        return result
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

struct PrimaryAction: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme
    var emphasized = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(emphasized ? Color.black : Color.white)
            .padding(.horizontal, 15)
            .frame(height: 32)
            .background {
                Capsule().fill(emphasized ? Ink.accent : Color(rgb: 0x242526))
                Capsule().stroke(.white.opacity(scheme == .dark ? 0.16 : 0.07), lineWidth: 0.75)
            }
            .opacity(enabled ? (configuration.isPressed ? 0.72 : 1) : 0.45)
            .contentShape(Capsule())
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
