import MUTXCore
import SwiftUI

struct PlotSeries {
    let name: String
    let tint: Color
    let values: [Double?]
}

struct ReportChart: View {
    enum Mark { case line, bars, history }
    let dates: [Date]
    let range: TimeRange
    let series: [PlotSeries]
    let mark: Mark
    let format: (Double) -> String
    @State private var cursor: Int?

    private var ceiling: Double {
        var peak: Double = 0
        for index in dates.indices {
            let values = series.compactMap { $0.values[index] }
            peak = max(peak, mark == .bars ? values.reduce(0, +) : values.max() ?? 0)
        }
        guard peak > 0, peak.isFinite else { return 1 }
        let stride = pow(10, floor(log10(peak)))
        return ceil(peak / stride * 2) * stride / 2
    }

    var body: some View {
        let maximum = ceiling
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .trailing, spacing: 0) {
                    ForEach(0..<5, id: \.self) { tick in
                        if tick != 0 { Spacer(minLength: 0) }
                        Text(tick == 4 ? "0" : format(maximum * Double(4 - tick) / 4))
                            .font(.system(size: 11)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                    }
                }.frame(minWidth: 49, maxWidth: 83, alignment: .trailing).padding(.vertical, -6)
                GeometryReader { geo in
                    Canvas { context, size in
                        for tick in 0...4 {
                            let y = size.height * CGFloat(tick) / 4
                            var grid = Path()
                            grid.move(to: CGPoint(x: 0, y: y))
                            grid.addLine(to: CGPoint(x: size.width, y: y))
                            context.stroke(grid, with: .color(Ink.line.opacity(0.86)), lineWidth: 0.75)
                        }
                        guard !dates.isEmpty else { return }
                        let step = size.width / CGFloat(dates.count)
                        var sums = [Double](repeating: 0, count: dates.count)
                        for line in series {
                            var curve = Path()
                            var last: CGPoint?
                            for (i, entry) in line.values.enumerated() {
                                guard let value = entry else { last = nil; continue }
                                let x = step * (CGFloat(i) + 0.5)
                                let y = size.height * (1 - (value + sums[i]) / maximum)
                                if mark == .bars {
                                    let height = size.height * value / maximum
                                    let width = min(23, max(1, step - 2))
                                    let rect = CGRect(x: x - width / 2, y: y, width: width, height: height)
                                    context.fill(Path(rect), with: .color(line.tint.opacity(0.9)))
                                    sums[i] += value
                                } else {
                                    let point = CGPoint(x: x, y: y)
                                    if let last {
                                        if mark == .history { curve.addLine(to: CGPoint(x: x, y: last.y)) }
                                        curve.addLine(to: point)
                                    } else {
                                        curve.move(to: point)
                                    }
                                    if mark == .history || line.values.count <= 7
                                        || (last == nil
                                            && (i + 1 == line.values.count || line.values[i + 1] == nil))
                                    {
                                        let dot = CGRect(x: x - 2.4, y: y - 2.4, width: 4.8, height: 4.8)
                                        context.fill(Path(ellipseIn: dot), with: .color(line.tint))
                                    }
                                    last = point
                                }
                            }
                            if mark != .bars {
                                context.stroke(
                                    curve, with: .color(line.tint),
                                    style: StrokeStyle(lineWidth: 2.1, lineCap: .round, lineJoin: .round))
                            }
                        }
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { point in
                        switch point {
                        case .active(let p):
                            let fraction = min(1, max(0, p.x / max(geo.size.width, 1)))
                            cursor = min(dates.count - 1, Int(fraction * Double(dates.count)))
                        case .ended: cursor = nil
                        }
                    }
                    if let cursor, dates.indices.contains(cursor) {
                        let x = geo.size.width * (Double(cursor) + 0.5) / Double(dates.count)
                        Rectangle().fill(.primary.opacity(0.25)).frame(width: 1).offset(x: x)
                            .allowsHitTesting(false)
                        detail(cursor)
                            .frame(width: 210)
                            .fixedSize(horizontal: true, vertical: true)
                            .offset(
                                x: x < geo.size.width / 2 ? min(x + 10, geo.size.width - 210) : max(0, x - 220),
                                y: 3
                            )
                            .allowsHitTesting(false)
                    }
                }
            }
            if !dates.isEmpty {
                HStack(spacing: 0) {
                    Text(range.dateLabel(dates[0]))
                    Spacer()
                    Text(range.dateLabel(dates[dates.count / 2]))
                    Spacer()
                    Text(range.dateLabel(dates[dates.count - 1]))
                }.font(.system(size: 11)).padding(.leading, 93)
            }
        }
        .foregroundStyle(Ink.muted).padding(.top, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("History for \(range.caption)")
        .accessibilityValue(accessibilityText)
        .accessibilityAdjustableAction { direction in
            let current = cursor ?? dates.count - 1
            cursor = min(dates.count - 1, max(0, current + (direction == .increment ? 1 : -1)))
        }
    }

    private var accessibilityText: String {
        guard !dates.isEmpty else { return "No data" }
        let index = min(dates.count - 1, max(0, cursor ?? dates.count - 1))
        let date = range.dateLabel(dates[index], detail: true)
        return ([date] + series.map { "\($0.name) \($0.values[index].map(format) ?? "unavailable")" }).joined(
            separator: ", ")
    }

    private func detail(_ index: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(range.dateLabel(dates[index], detail: true)).foregroundStyle(Ink.muted)
            ForEach(series.indices, id: \.self) { i in
                let line = series[i]
                HStack(spacing: 6) {
                    Swatch(color: line.tint)
                    Text(line.name)
                    Spacer(minLength: 6)
                    Text(line.values[index].map(format) ?? "—").monospacedDigit()
                }
            }
        }
        .font(.system(size: 12)).lineLimit(1).foregroundStyle(Color.primary)
        .padding(12).background(Ink.paper, in: .rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Ink.line))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
    }
}
