import MUTXCore
import SwiftUI

enum Readout {
    static func size(_ bytes: Int64) -> String { size(Double(bytes)) }

    static func size(_ bytes: Double) -> String {
        guard bytes.isFinite else { return "—" }
        let absolute = abs(bytes)
        let units = ["B", "KB", "MB", "GB", "TB", "PB", "EB"]
        let index = min(units.count - 1, max(0, Int(log10(max(absolute, 1)) / 3)))
        let value = bytes / pow(1000, Double(index))
        let precision = index == 0 ? 0 : abs(value) >= 100 ? 1 : 2
        return value.formatted(.number.precision(.fractionLength(0...precision))) + " " + units[index]
    }

    static func delta(_ bytes: Int64?) -> String {
        guard let bytes else { return "—" }
        return (bytes > 0 ? "+" : "") + size(bytes)
    }

    static func tokens(_ amount: Int64) -> String {
        amount.formatted(.number.notation(.compactName).precision(.significantDigits(1...4)))
    }

    static func usd(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        if value > 0 && value < 0.01 { return "<$0.01" }
        return value.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US")))
    }

    /// Axis labels: whole dollars once they are large enough to read without cents.
    static func axisUSD(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        let style = FloatingPointFormatStyle<Double>.Currency(code: "USD", locale: Locale(identifier: "en_US"))
        return value >= 10 ? value.formatted(style.precision(.fractionLength(0))) : value.formatted(style)
    }

    static func percent(_ value: Double, of whole: Double) -> String {
        guard whole > 0, whole.isFinite else { return "—" }
        return (value / whole).formatted(.percent.precision(.fractionLength(0...1)))
    }
}

extension TimeRange {
    var label: String { self == .hours ? "24h" : "\(rawValue)d" }
    var caption: String { self == .hours ? "24 hours" : "\(rawValue) days" }

    func dateLabel(_ date: Date, detail: Bool = false) -> String {
        if self == .hours {
            return detail
                ? date.formatted(date: .abbreviated, time: .shortened)
                : date.formatted(.dateTime.hour().minute())
        }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}

extension AgentProvider {
    var name: String { self == .codex ? "Codex" : "Claude Code" }
    var tint: Color { self == .codex ? .primary : Ink.orange }
}

extension StorageGroup {
    var label: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .captures: "Screenshots"
        case .temporary: "Temporary files"
        case .builds: "Developer caches"
        case .folders: "Added folders"
        }
    }

    var tint: Color {
        switch self {
        case .codex: .primary
        case .claude: Ink.orange
        case .captures: Ink.branch(1)
        case .temporary: Ink.branch(2)
        case .builds: Ink.branch(3)
        case .folders: Ink.branch(5)
        }
    }
}

struct ReadoutTitle: View {
    let value: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(value).font(.system(size: 42, weight: .medium)).tracking(-1.6)
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.55)
            Text(subtitle).font(.system(size: 13)).foregroundStyle(Ink.muted)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }
}

struct Metric: View {
    let label: String
    let value: String

    init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(label).foregroundStyle(Ink.muted).font(.system(size: 13))
            Text(value).monospacedDigit().font(.system(size: 18, weight: .medium)).tracking(-0.45)
        }
        .lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct ChoiceStrip<T: Hashable>: View {
    let label: String
    let items: [T]
    @Binding var selected: T
    let text: (T) -> String

    init(_ label: String, _ items: [T], selected: Binding<T>, text: @escaping (T) -> String) {
        self.label = label
        self.items = items
        self._selected = selected
        self.text = text
    }

    var body: some View {
        HStack(spacing: 1) {
            ForEach(items, id: \.self) { item in
                Button {
                    selected = item
                } label: {
                    Text(text(item)).lineLimit(1).font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 12).frame(height: 27)
                        .foregroundStyle(item == selected ? Color.primary : Ink.muted)
                        .background(item == selected ? Ink.selected : .clear, in: .rect(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(item == selected ? [.isSelected] : [])
                .help(text(item))
            }
        }
        .padding(3).background(.primary.opacity(0.04), in: .rect(cornerRadius: 9))
        .accessibilityElement(children: .contain).accessibilityLabel(label)
    }
}

struct Swatch: View {
    let color: Color
    var body: some View { Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true) }
}

struct ShareBar: View {
    let fraction: Double
    let tint: Color

    var body: some View {
        Capsule().fill(Ink.line.opacity(0.7))
            .overlay(alignment: .leading) {
                if fraction > 0 {
                    GeometryReader { bounds in
                        Capsule().fill(tint)
                            .frame(width: max(2, min(1, fraction) * bounds.size.width))
                    }
                }
            }
            .frame(height: 4).accessibilityHidden(true)
    }
}

struct ReportMessage: View {
    let message: String
    var icon = "info.circle"

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: icon)
            Text(message).fixedSize(horizontal: false, vertical: true)
        }.font(.system(size: 12)).foregroundStyle(Ink.muted)
    }
}
