import AppKit
import MUTXCore
import SwiftUI

struct CodeView: NSViewRepresentable {
    let patch: Patch
    @Environment(\.colorScheme) var scheme
    @AppStorage("codeSize") var fontSize: Double = 13

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 4_000_000, height: 4_000_000))
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        let view = SourceText(frame: .zero, textContainer: container)
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = true
        view.isAutomaticLinkDetectionEnabled = false
        view.usesFindBar = true
        view.drawsBackground = false
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.containerSize = NSSize(width: 4_000_000, height: 4_000_000)
        view.isHorizontallyResizable = true
        view.isVerticallyResizable = true
        view.minSize = .zero
        view.maxSize = NSSize(width: 4_000_000, height: 4_000_000)
        view.autoresizingMask = [.width]
        view.setAccessibilityLabel("File changes")
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? SourceText else { return }
        guard view.source != patch.text || view.pointSize != fontSize || scheme != view.scheme else { return }
        let reset = view.source != patch.text
        view.source = patch.text
        view.pointSize = fontSize
        view.scheme = scheme
        view.configure(patch.lines, width: scroll.contentSize.width)
        if reset { scroll.contentView.scroll(to: .zero) }
    }
}

private final class SourceText: NSTextView {
    var source = ""
    var pointSize: Double = 13
    var scheme = ColorScheme.light
    private var rows = [DiffLine]()
    private var fragments: [CGRect] = []
    private var margin: CGFloat = 90
    private let insetY: CGFloat = 9
    private var dark: Bool { scheme == .dark }

    func configure(_ lines: [DiffLine], width: CGFloat) {
        rows = lines
        let face = NSFont.monospacedSystemFont(ofSize: pointSize, weight: .regular)
        let paragraph = NSMutableParagraphStyle()
        let lineHeight = ceil(pointSize * 1.75)
        let highest = lines.reduce(0) { max($0, $1.before ?? 0, $1.after ?? 0) }
        let digits = max(2, String(highest).count)
        margin = CGFloat(digits) * pointSize * 1.14 + 49
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byClipping
        paragraph.tabStops = []
        paragraph.defaultTabInterval = ("    " as NSString).size(withAttributes: [.font: face]).width
        textContainerInset = NSSize(width: margin, height: insetY)
        let value = NSMutableAttributedString()
        var starts = [Int]()
        let normal = NSColor(rgb: dark ? 0xDADBE2 : 0x353639)
        let secondary = NSColor(rgb: dark ? 0xA8AAB2 : 0x6E7078)
        let green = NSColor(rgb: dark ? 0xA7EBC8 : 0x136344)
        let red = NSColor(rgb: dark ? 0xFFB6AD : 0x9F3333)
        let orange = NSColor(rgb: dark ? 0xFFB260 : 0x8B4619)
        for (index, row) in lines.enumerated() {
            let foreground: NSColor
            switch row.style {
            case .added: foreground = green
            case .removed: foreground = red
            case .hunk: foreground = secondary
            case .conflict: foreground = orange
            case .context:
                let trimmed = row.text.trimmingCharacters(in: .whitespaces)
                foreground = trimmed.hasPrefix("//") || trimmed.hasPrefix("#") ? secondary : normal
            }
            let text = row.text.replacingOccurrences(of: "\u{2028}", with: "⏎")
                .replacingOccurrences(of: "\u{2029}", with: "⏎")
            let styled = NSAttributedString(
                string: text + (index + 1 == lines.count ? "" : "\n"),
                attributes: [
                    .foregroundColor: foreground, .font: face, .paragraphStyle: paragraph,
                    .baselineOffset: (lineHeight - ceil(face.ascender - face.descender)) * 0.45,
                ]
            )
            starts.append(value.length)
            value.append(styled)
        }
        textStorage?.setAttributedString(value)
        guard let layout = layoutManager, let container = textContainer else { return }
        layout.ensureLayout(for: container)
        let origin = textContainerOrigin
        fragments = starts.map { start in
            if start == value.length { return layout.extraLineFragmentRect.offsetBy(dx: 0, dy: origin.y) }
            let glyph = layout.glyphIndexForCharacter(at: start)
            return layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).offsetBy(dx: 0, dy: origin.y)
        }
        let used = layout.usedRect(for: container)
        minSize = NSSize(width: max(width, 10), height: used.height + insetY * 2)
        setFrameSize(NSSize(width: max(used.width + margin + 18, width), height: minSize.height))
        needsDisplay = true
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard !rows.isEmpty, rows.count == fragments.count else { return }
        let font = NSFont.monospacedSystemFont(ofSize: pointSize - 1.5, weight: .regular)
        let faint = NSColor(rgb: dark ? 0x9D9FA7 : 0x67686F)
        let gutter: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: faint]
        for (index, fragment) in fragments.enumerated() {
            if fragment.minY > rect.maxY { break }
            if fragment.maxY < rect.minY { continue }
            let row = rows[index]
            let y = fragment.minY
            let lineHeight = fragment.height
            let fill: NSColor?
            let sign: String
            switch row.style {
            case .added:
                fill = NSColor(rgb: dark ? 0x1B392F : 0xE2F5EA)
                sign = "+"
            case .removed:
                fill = NSColor(rgb: dark ? 0x402A2C : 0xFDE9E7)
                sign = "−"
            case .hunk:
                fill = NSColor(rgb: dark ? 0x23252B : 0xF2F3F6)
                sign = ""
            case .conflict:
                fill = NSColor(rgb: dark ? 0x574026 : 0xFFF0D7)
                sign = "!"
            case .context: fill = nil; sign = ""
            }
            if let fill {
                fill.setFill()
                NSRect(x: rect.minX, y: y, width: rect.width, height: lineHeight).fill()
            }
            let vertical = y + (lineHeight - ceil(font.ascender - font.descender)) / 2
            func draw(_ string: String, edge: CGFloat) {
                let text = string as NSString
                text.draw(
                    at: CGPoint(x: edge - text.size(withAttributes: gutter).width, y: vertical),
                    withAttributes: gutter)
            }
            if let n = row.before { draw(String(n), edge: (margin - 24) / 2) }
            if let n = row.after { draw(String(n), edge: margin - 24) }
            if !sign.isEmpty { draw(sign, edge: margin - 6) }
        }
    }
}
