import MUTXCore
import SwiftUI

private enum UsageMetric: String, CaseIterable {
    case tokens = "Tokens"
    case cost = "API cost"

    func amount(_ total: UsageTotal) -> Double? {
        self == .cost ? total.estimate : Double(total.tokens.total)
    }

    func display(_ total: UsageTotal) -> String {
        self == .cost ? Readout.usd(total.estimate) : Readout.tokens(total.tokens.total)
    }
}

private struct UsageChoice: Equatable {
    let source: AgentProvider?
    let range: TimeRange
    let time: Date
    let overrides: [String: ModelRate]
}

struct UsagePanel: View {
    @Environment(Monitor.self) private var monitor
    let snapshot: UsageSnapshot
    @State private var report: UsageReport?
    @State private var metric = UsageMetric.tokens
    @State private var byDate = false
    @State private var rate: UsageModel?

    var body: some View {
        let choice = UsageChoice(
            source: monitor.usageFilter, range: monitor.range, time: snapshot.scannedAt,
            overrides: monitor.rates)
        VStack(alignment: .leading, spacing: 26) {
            if let report {
                if report.total.tokens.total == 0 {
                    empty
                } else {
                    HStack(alignment: .top, spacing: 44) {
                        overview(report).frame(width: 295, alignment: .leading)
                        timeline(report).frame(maxWidth: .infinity)
                    }
                    totals(report.total)
                    if metric == .cost {
                        ReportMessage(message: priceNote(report.total), icon: "info.circle")
                    }
                    if monitor.usageFilter != .claude {
                        LimitReadings(limits: snapshot.codexLimits)
                    }
                    breakdown(report)
                }
                if snapshot.isPartial {
                    ReportMessage(
                        message:
                            "Partial local data. \(snapshot.skippedFiles.formatted()) files and \(snapshot.skippedRecords.formatted()) records couldn’t be counted.",
                        icon: "exclamationmark.triangle")
                }
                ReportMessage(
                    message:
                        "Usage reflects records still on this Mac. Deleted sessions and activity on other machines may be missing."
                )
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 340)
            }
        }
        .task(id: choice) {
            let input = snapshot
            let task = Task.detached(priority: .userInitiated) {
                UsageReport(
                    snapshot: input, range: choice.range, source: choice.source,
                    rates: UsageRates(overrides: choice.overrides))
            }
            let value = await task.value
            guard !Task.isCancelled else { return }
            report = value
        }
        .sheet(item: $rate) { model in
            if let value = report?.byModel[model] { ModelDetails(model: model, total: value) }
        }
    }

    private func overview(_ report: UsageReport) -> some View {
        let count = report.total.count
        let label =
            metric == .cost
            ? (report.total.unpriced == 0 ? "API estimate" : "Partial API estimate") : "Processed tokens"
        return VStack(alignment: .leading, spacing: 21) {
            ReadoutTitle(
                value: metric.display(report.total),
                subtitle: "\(count.formatted()) \(count == 1 ? "session" : "sessions") · \(label)")
            ForEach(AgentProvider.allCases, id: \.self) { source in
                if let total = report.byProvider[source] {
                    Button {
                        monitor.usageFilter = monitor.usageFilter == source ? nil : source
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Swatch(color: source.tint)
                                Text(source.name).fontWeight(.medium)
                                Spacer()
                                Text(metric.display(total)).monospacedDigit()
                            }.font(.system(size: 15))
                            HStack(spacing: 5) {
                                Text("\(total.count.formatted()) \(total.count == 1 ? "session" : "sessions")")
                                if let amount = metric.amount(total), let whole = metric.amount(report.total) {
                                    Text("· \(Readout.percent(amount, of: whole))")
                                }
                                Text("·")
                                Text(
                                    metric == .cost
                                        ? "\(Readout.tokens(total.tokens.total)) tokens"
                                        : "\(Readout.tokens(total.tokens.output)) out")
                            }.font(.system(size: 12)).foregroundStyle(Ink.muted)
                        }.lineLimit(1).minimumScaleFactor(0.85).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .help(monitor.usageFilter == source ? "Show all providers" : "Filter by \(source.name)")
                }
            }
        }
    }

    private func timeline(_ report: UsageReport) -> some View {
        let values = AgentProvider.allCases.compactMap { provider -> PlotSeries? in
            guard let samples = report.series[provider] else { return nil }
            let points: [Double?] = report.dates.map { date in
                guard let entry = samples[date] else { return 0 }
                return metric.amount(entry)
            }
            return PlotSeries(name: provider.name, tint: provider.tint, values: points)
        }
        let unit = monitor.range == .hours ? "Hourly" : "Daily"
        return VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 8) {
                Text(unit + (metric == .cost ? " API estimate" : " tokens")).font(
                    .system(size: 15, weight: .medium))
                Spacer()
                ChoiceStrip("Metric", UsageMetric.allCases, selected: $metric) { $0.rawValue }
            }
            if metric == .cost && report.total.estimate == nil {
                VStack(spacing: 8) {
                    Text("No matching prices").fontWeight(.medium)
                    Text("Select a model below to add local rates.").foregroundStyle(Ink.muted)
                }.frame(maxWidth: .infinity).frame(height: 182)
            } else {
                let mode = metric
                ReportChart(dates: report.dates, range: monitor.range, series: values, mark: .line) { value in
                    mode == .cost
                        ? Readout.usd(value) : Readout.tokens(Int64(min(Double(Int64.max - 2048), value)))
                }.frame(height: 182)
            }
        }
    }

    private func totals(_ total: UsageTotal) -> some View {
        let t = total.tokens
        return VStack(alignment: .leading, spacing: 18) {
            Text("Totals").font(.system(size: 16, weight: .medium))
            HStack(spacing: 20) {
                Metric("Processed tokens", Readout.tokens(t.total)).help(t.total.formatted())
                Metric("Cached input", Readout.tokens(t.cached)).help(t.cached.formatted())
                Metric("Fresh input", Readout.tokens(t.input)).help(t.input.formatted())
                Metric("Cache writes", Readout.tokens(t.writes))
                    .help("5 min · \(t.write5m.formatted())\n1 hour · \(t.write1h.formatted())")
                Metric("Output", Readout.tokens(t.output)).help(t.output.formatted())
            }
            let values = [t.cached, t.input, t.writes, t.output]
            let labels = ["Cached input", "Fresh input", "Cache writes", "Output"]
            GeometryReader { geo in
                HStack(spacing: 2) {
                    ForEach(values.indices, id: \.self) { i in
                        if values[i] > 0 {
                            Rectangle().fill(Color.primary.opacity([0.75, 0.4, 0.22, 1][i]))
                                .frame(width: max(0, geo.size.width - 6) * Double(values[i]) / Double(t.total))
                                .help(
                                    labels[i] + " · " + Readout.percent(Double(values[i]), of: Double(t.total)))
                        }
                    }
                }
            }.frame(height: 7).clipShape(Capsule())
        }
    }

    private func priceNote(_ total: UsageTotal) -> String {
        var note = "Standard USD rates applied to local usage. Actual API charges and subscriptions can differ."
        if total.unpriced > 0 {
            note += " \(Readout.tokens(total.unpriced)) tokens have no matching price and are excluded."
        }
        note += " Select a model to inspect or edit rates."
        return note
    }

    private func breakdown(_ report: UsageReport) -> some View {
        let models = report.byModel.keys.sorted { a, b in
            let left = report.byModel[a].flatMap(metric.amount) ?? -1
            let right = report.byModel[b].flatMap(metric.amount) ?? -1
            return left == right ? a.id < b.id : left > right
        }
        let whole = metric.amount(report.total)
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Breakdown").font(.system(size: 16, weight: .medium))
                Spacer()
                ChoiceStrip("Group usage", [false, true], selected: $byDate) {
                    $0 ? (monitor.range == .hours ? "Hour" : "Day") : "Model"
                }
            }.padding(.bottom, 14)
            HStack(spacing: 15) {
                Text(byDate ? "Date" : "Model").frame(maxWidth: .infinity, alignment: .leading)
                Text("Sessions").frame(width: 80, alignment: .trailing)
                Text("Tokens").frame(width: 100, alignment: .trailing)
                Text("API estimate").frame(width: 117, alignment: .trailing)
                Text("Share").frame(width: 75, alignment: .trailing)
                Spacer().frame(width: 13)
            }.font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.bottom, 8)
            if byDate {
                ForEach(report.dates.reversed(), id: \.self) { date in
                    if let value = report.byDate[date] {
                        Line()
                        breakdownRow(
                            monitor.range.dateLabel(date, detail: true), provider: nil, value: value,
                            whole: whole)
                    }
                }
            } else {
                ForEach(models) { model in
                    if let value = report.byModel[model] {
                        Line()
                        Button {
                            rate = model
                        } label: {
                            breakdownRow(model.name, provider: model.provider, value: value, whole: whole)
                                .rowHover()
                        }.buttonStyle(.plain).help("See rates and token details for \(model.name)")
                    }
                }
            }
        }
    }

    private func breakdownRow(_ title: String, provider: AgentProvider?, value: UsageTotal, whole: Double?)
        -> some View
    {
        let amount = metric.amount(value)
        let share = amount.flatMap { a in whole.map { Readout.percent(a, of: $0) } }
        return HStack(spacing: 15) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 9) {
                    if let provider { Swatch(color: provider.tint).help(provider.name) }
                    Text(title).fontWeight(.medium)
                    if value.unpriced > 0 && value.estimate != nil {
                        Image(systemName: "info.circle").foregroundStyle(Ink.warning).help(
                            "Some tokens have no price")
                    }
                }
                ShareBar(
                    fraction: (amount ?? 0) / max(whole ?? 0, Double.leastNormalMagnitude),
                    tint: provider?.tint ?? Ink.orange)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(value.count.formatted()).frame(width: 80, alignment: .trailing).foregroundStyle(Ink.muted)
            Text(Readout.tokens(value.tokens.total)).frame(width: 100, alignment: .trailing)
                .foregroundStyle(metric == .tokens ? Color.primary : Ink.muted).help(
                    value.tokens.total.formatted())
            Text(Readout.usd(value.estimate)).frame(width: 117, alignment: .trailing)
                .foregroundStyle(metric == .cost ? Color.primary : Ink.muted)
            Text(share ?? "—").frame(width: 75, alignment: .trailing).foregroundStyle(Ink.muted)
            Image(systemName: "chevron.right").font(.system(size: 11)).frame(width: 13).foregroundStyle(
                Ink.faint
            )
            .opacity(provider == nil ? 0 : 1)
        }.monospacedDigit().font(.system(size: 14)).lineLimit(1).frame(height: 48).contentShape(Rectangle())
    }

    private var empty: some View {
        VStack(spacing: 12) {
            Image(systemName: "chart.xyaxis.line").font(.system(size: 30)).foregroundStyle(Ink.faint)
            Text("No token records for this period").font(.system(size: 20, weight: .semibold))
            Text("MUTX reads local Codex sessions and Claude Code project logs.").foregroundStyle(Ink.muted)
            if monitor.usageFilter != nil || monitor.range != .quarter {
                Button("Show all providers · 90 days") {
                    monitor.usageFilter = nil; monitor.range = .quarter
                }
            }
        }.frame(maxWidth: .infinity, minHeight: 310)
    }
}

private struct LimitReadings: View {
    let limits: [CodexLimit]
    var body: some View {
        if !limits.isEmpty {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                let current = limits.filter { $0.isCurrent(at: context.date) }
                if let latest = current.first {
                    VStack(alignment: .leading, spacing: 13) {
                        HStack(alignment: .firstTextBaseline, spacing: 9) {
                            Text("Codex limits").font(.system(size: 16, weight: .medium))
                            Text(
                                "Last reported \(latest.observedAt.formatted(date: .abbreviated, time: .shortened))"
                            )
                            .font(.system(size: 12)).foregroundStyle(Ink.muted)
                        }
                        HStack(spacing: 35) {
                            ForEach(current, id: \.windowMinutes) { window in
                                VStack(spacing: 6) {
                                    HStack {
                                        Text(
                                            "\(window.label) · \(Readout.percent(window.usedPercent, of: 100)) used"
                                        )
                                        Spacer()
                                        Text(
                                            "Resets \(window.resetsAt.formatted(date: .abbreviated, time: .shortened))"
                                        )
                                        .foregroundStyle(Ink.muted)
                                    }
                                    ProgressView(value: min(1, max(0, window.usedPercent / 100)))
                                        .tint(window.usedPercent > 90 ? Ink.orange : Ink.faint)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
