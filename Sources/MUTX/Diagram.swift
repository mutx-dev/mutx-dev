import MUTXCore
import SwiftUI

struct Diagram: View {
    @Environment(Studio.self) private var studio
    let preview: MUTXCore.Preview
    private let row: CGFloat = 27

    var body: some View {
        let contentHeight = CGFloat(preview.snapshots.count + 1) * row
        HStack(spacing: 0) {
            ScrollView {
                HStack(spacing: 18) {
                    VStack(alignment: .leading, spacing: 0) {
                        label(preview.base.name, color: Ink.muted, icon: "arrow.triangle.branch")
                        ForEach(Array(preview.snapshots.enumerated()), id: \.element.id) { index, snapshot in
                            let skipped = index > (preview.merge.stoppedAt ?? Int.max)
                            Button {
                                studio.focus([index])
                            } label: {
                                label(
                                    snapshot.source.name, color: Ink.branch(index),
                                    icon: skipped ? "minus" : nil)
                            }
                            .buttonStyle(.plain)
                            .opacity(skipped ? 0.6 : 1)
                            .help(
                                skipped
                                    ? "Skipped after the conflict"
                                    : "Filter changes by \(snapshot.source.label)")
                        }
                    }
                    .frame(minWidth: 105, idealWidth: 145, maxWidth: 168, alignment: .leading)
                    Rails(count: preview.snapshots.count, conflict: preview.merge.stoppedAt, row: row)
                        .frame(minWidth: 120, maxWidth: .infinity).frame(height: contentHeight)
                        .accessibilityHidden(true)
                }
                .padding(.leading, 24)
                .padding(.trailing, 22)
                .frame(minHeight: min(max(contentHeight, 100), 171))
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(max(contentHeight, 100), 171))
            .frame(maxWidth: .infinity)
            summary.frame(width: 247, alignment: .leading).padding(.trailing, 20)
        }
        .padding(.vertical, 19)
        .background {
            Canvas { context, size in
                for x in stride(from: 4.0, to: size.width, by: 14) {
                    for y in stride(from: 5.0, to: size.height, by: 14) {
                        let amount = sin(.pi * x / size.width)
                        context.fill(
                            Path(ellipseIn: CGRect(x: x, y: y, width: 1.4, height: 1.4)),
                            with: .color(.primary.opacity(amount * 0.095)))
                    }
                }
            }
            .background(Ink.panel)
        }
    }

    private func label(_ name: String, color: Color, icon: String?) -> some View {
        HStack(spacing: 10) {
            Group {
                if let icon {
                    Image(systemName: icon).font(.system(size: 12, weight: .semibold))
                } else {
                    Circle().frame(width: 8, height: 8)
                }
            }.foregroundStyle(color).frame(width: 12)
            Text(name).font(.system(size: 12, weight: .medium, design: .monospaced))
                .lineLimit(1).truncationMode(.middle)
        }
        .frame(height: row)
        .contentShape(Rectangle())
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Image(
                    systemName: preview.merge.isClean
                        ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                )
                .foregroundStyle(preview.merge.isClean ? Ink.positive : Ink.warning)
                .font(.system(size: 16, weight: .semibold))
                Text(
                    preview.merge.isClean
                        ? (preview.changes.isEmpty ? "No net changes" : "Merges cleanly") : "Merge conflict"
                )
                .font(.system(size: 19, weight: .semibold)).tracking(-0.45)
            }
            if let stop = preview.merge.stoppedAt {
                Text("Stopped at \(preview.snapshots[stop].source.name)")
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(Ink.muted)
                Text(
                    "\(preview.merge.conflicts.count) conflicting "
                        + (preview.merge.conflicts.count == 1 ? "file" : "files")
                )
                .font(.system(size: 12)).foregroundStyle(Ink.warning)
            } else {
                HStack(spacing: 9) {
                    let count = preview.changes.count
                    Text("\(count) " + (count == 1 ? "file" : "files")).foregroundStyle(Ink.muted)
                    Text("+\(preview.added)").foregroundStyle(Ink.positive).monospacedDigit()
                    Text("−\(preview.removed)").foregroundStyle(Ink.negative).monospacedDigit()
                }
                .font(.system(size: 13, weight: .medium))
                Button {
                    studio.copy(preview.merge.tree, message: "Tree ID copied")
                } label: {
                    HStack(spacing: 6) {
                        Text("Tree").font(.system(size: 11.5))
                        Text(preview.merge.tree.shortHash).font(.system(size: 11.5, design: .monospaced))
                        Image(systemName: "doc.on.doc").font(.system(size: 10))
                    }.foregroundStyle(Ink.muted).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Copy the Git tree ID for this combination")
            }
        }
        .padding(.leading, 17)
    }
}

private struct Rails: View {
    let count: Int
    let conflict: Int?
    let row: CGFloat

    var body: some View {
        Canvas { context, size in
            let y = row / 2
            let end = size.width - 11
            let start: CGFloat = 6
            let position: (Int) -> CGFloat = { index in
                let t = CGFloat(index + 1) / CGFloat(count + 1)
                return (end - start) * (0.17 + t * 0.8) + start
            }
            var trunk = Path()
            trunk.move(to: CGPoint(x: start, y: y))
            trunk.addLine(to: CGPoint(x: end, y: y))
            context.stroke(
                trunk, with: .color(Ink.faint.opacity(0.65)),
                style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
            dot(&context, x: start, y: y, radius: 4.2, color: Ink.faint)
            for index in 0..<count {
                let x = position(index)
                let inputY = y + row * CGFloat(index + 1)
                let bend = min(x - start, min(55, 22 + CGFloat(index) * 5))
                let skipped = index > (conflict ?? Int.max)
                var path = Path()
                path.move(to: CGPoint(x: start, y: inputY))
                path.addLine(to: CGPoint(x: x - bend, y: inputY))
                path.addCurve(
                    to: CGPoint(x: x, y: y), control1: CGPoint(x: x - bend * 0.26, y: inputY),
                    control2: CGPoint(x: x - bend * 0.74, y: y))
                let color = Ink.branch(index).opacity(skipped ? 0.28 : 1)
                context.stroke(
                    path, with: .color(color),
                    style: StrokeStyle(lineWidth: 2.8, lineCap: .round, dash: skipped ? [3, 5] : []))
                dot(&context, x: start, y: inputY, radius: 4.3, color: color)
                dot(&context, x: x, y: y, radius: 5.2, color: color)
            }
            let color = conflict == nil ? Ink.positive : Ink.warning
            let center = CGPoint(x: end, y: y)
            context.fill(
                Path(ellipseIn: CGRect(x: end - 10, y: y - 10, width: 20, height: 20)),
                with: .color(color.opacity(0.18)))
            let mark = Path(ellipseIn: CGRect(x: end - 5, y: y - 5, width: 10, height: 10))
            context.fill(mark, with: .color(color))
            if conflict != nil {
                context.draw(
                    Text("!").font(.system(size: 8, weight: .bold)).foregroundStyle(Ink.paper), at: center)
            }
        }
    }

    private func dot(_ context: inout GraphicsContext, x: CGFloat, y: CGFloat, radius r: CGFloat, color: Color)
    {
        let dot = Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
        context.fill(dot, with: .color(Ink.panel))
        context.stroke(dot, with: .color(color), lineWidth: 2.4)
    }
}
