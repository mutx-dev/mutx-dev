import Charts
import MUTXCore
import SwiftUI

enum UsageMetric: String, CaseIterable {
    case cost = "Cost"
    case tokens = "Tokens"
    case limits = "Limits"

    func amount(_ total: UsageTotal) -> Double? {
        self == .tokens ? Double(total.tokens.total) : total.estimate
    }

    func display(_ total: UsageTotal) -> String {
        self == .tokens ? Readout.tokens(total.tokens.total) : Readout.usd(total.estimate)
    }
}

private enum Breakdown: String, CaseIterable {
    case model = "Model", source = "Source", day = "Day"
}

private struct UsageChoice: Equatable {
    let provider: AgentProvider?
    let source: String
    let range: TimeRange
    // Streaming can change totals within an existing hour without changing the sample count or scan date.
    let snapshot: UsageSnapshot
    let overrides: [String: ModelRate]
}

struct UsagePanel: View {
    @Environment(Monitor.self) private var monitor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The monitor delivers cached, partial and final totals through the same stream.
    let live: UsageSnapshot?
    @AppStorage("usage.metric") private var metric = UsageMetric.cost
    @AppStorage("usage.source") private var source = ""
    @State private var skeleton = UsageSnapshot.placeholder(now: Date())
    @State private var report: UsageReport?
    /// Whether `report` was computed from the skeleton, kept with the report so a swap never shows fake figures.
    @State private var showingSkeleton = true
    @Remembered("usage.breakdown") private var breakdown = Breakdown.model
    @Remembered("usage.details") private var details = false
    @State private var rate: UsageModel?
    @State private var explaining = false

    init(snapshot: UsageSnapshot?) {
        live = snapshot
    }

    private var isSkeleton: Bool { live == nil }
    private var snapshot: UsageSnapshot { live ?? skeleton }
    private var selectedSource: UsageSource? { isSkeleton ? nil : UsageSource(rawValue: source) }

    var body: some View {
        let choice = UsageChoice(
            provider: monitor.usageFilter, source: isSkeleton ? "" : source, range: monitor.range,
            snapshot: snapshot, overrides: monitor.rates)
        VStack(alignment: .leading, spacing: 29) {
            header
            Group {
                if metric == .limits {
                    UsageLimitsView(snapshot: snapshot, provider: monitor.usageFilter)
                } else if let report {
                    if report.total.tokens.total == 0 {
                        empty
                    } else {
                        content(report)
                    }
                } else {
                    Color.clear.frame(maxWidth: .infinity, minHeight: 360)
                }
            }
            .loadingPlaceholder(metric == .limits ? isSkeleton : showingSkeleton || report == nil)
            notes
        }
        .task(id: choice) {
            let fromSkeleton = isSkeleton
            let filter = selectedSource.map { Set([$0]) }
            let task = Task.detached(priority: .userInitiated) {
                UsageReport(
                    snapshot: choice.snapshot, range: choice.range, source: choice.provider, sources: filter,
                    rates: UsageRates(overrides: choice.overrides))
            }
            let value = await task.value
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.32)) {
                report = value
                showingSkeleton = fromSkeleton
            }
        }
        .sheet(item: $rate) { model in
            if let value = report?.byModel[model] { ModelDetails(model: model, total: value) }
        }
    }

    // MARK: Header

    private var header: some View {
        @Bindable var monitor = monitor
        let transition: Animation? = reduceMotion ? nil : .smooth(duration: 0.24)
        return HStack(spacing: 16) {
            Text("Usage").font(.system(size: 23, weight: .semibold)).tracking(-0.7)
            ChoiceStrip("Metric", UsageMetric.allCases, selected: $metric.animation(transition)) {
                $0.rawValue
            }
            if monitor.readingUsage {
                ProgressView().controlSize(.small)
                    .help(isSkeleton ? "Reading local logs" : "Updating from local logs")
            }
            Spacer(minLength: 8)
            filters
            if metric != .limits {
                ChoiceStrip("Time range", TimeRange.allCases, selected: $monitor.range) { $0.label }
            }
        }.padding(.vertical, 5)
    }

    private var filters: some View {
        @Bindable var monitor = monitor
        let names = [monitor.usageFilter?.name, metric == .limits ? nil : selectedSource?.name].compactMap {
            $0
        }
        return Menu {
            Picker("Provider", selection: $monitor.usageFilter) {
                Text("All providers").tag(AgentProvider?.none)
                ForEach(AgentProvider.allCases, id: \.self) { provider in
                    Text(provider.name).tag(Optional(provider))
                }
            }
            .pickerStyle(.inline)
            if metric != .limits {
                Divider()
                Picker("Source", selection: $source) {
                    Text("All sources").tag("")
                    ForEach(isSkeleton ? [] : snapshot.sources, id: \.self) { item in
                        Text(item.name).tag(item.rawValue)
                    }
                }
                .pickerStyle(.inline).disabled(isSkeleton)
            }
        } label: {
            Label(
                names.isEmpty ? "Filter" : names.joined(separator: " · "),
                systemImage: names.isEmpty
                    ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill"
            )
            .lineLimit(1).truncationMode(.middle)
        }
        .menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: names.isEmpty ? 88 : 215, alignment: .trailing)
        .help(metric == .limits ? "Choose a provider" : "Filter by provider and source")
    }

    // MARK: Cost and tokens

    @ViewBuilder private func content(_ report: UsageReport) -> some View {
        HStack(alignment: .top, spacing: 52) {
            overview(report).frame(width: 300, alignment: .leading)
            timeline(report).frame(maxWidth: .infinity)
        }
        DisclosureGroup(isExpanded: $details) {
            VStack(alignment: .leading, spacing: 26) {
                totals(report.total)
                HStack(alignment: .top, spacing: 52) {
                    ShareSection(
                        title: metric == .cost ? "Cost by type" : "Tokens by type", aside: nil,
                        parts: typeParts(report.total))
                    if let fast = report.bySpeed[.fast], fast.tokens.total > 0 {
                        ShareSection(
                            title: metric == .cost ? "Cost by speed" : "Tokens by speed",
                            aside: metric == .cost && report.total.cost.premium > 0
                                ? ("Premium", Readout.usd(report.total.cost.premium)) : nil,
                            parts: speedParts(report))
                    } else {
                        Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                    }
                }
            }
            .padding(.top, 16)
        } label: {
            Text(metric == .cost ? "Cost details" : "Token details")
                .font(.system(size: 14, weight: .semibold))
        }
        breakdownTable(report)
    }

    private func overview(_ report: UsageReport) -> some View {
        let count = report.total.count
        let wholeAmount = metric.amount(report.total)
        return VStack(alignment: .leading, spacing: 26) {
            VStack(alignment: .leading, spacing: 8) {
                Text(metric.display(report.total))
                    .font(.system(size: 44, weight: .semibold)).tracking(-1.6)
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.5)
                    .contentTransition(.opacity)
                HStack(spacing: 5) {
                    Text("\(count.formatted()) \(count == 1 ? "session" : "sessions") ·")
                        .contentTransition(.opacity)
                    Button {
                        explaining.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Text(metric == .cost ? "API estimate" : "processed tokens")
                            Image(systemName: "info.circle")
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $explaining, arrowEdge: .bottom) { explanation(report.total) }
                    .help("How this is estimated")
                }
                .font(.system(size: 13)).foregroundStyle(Ink.muted).monospacedDigit()
            }
            VStack(alignment: .leading, spacing: 18) {
                ForEach(providers(report), id: \.self) { provider in
                    if let total = report.byProvider[provider] {
                        providerRow(provider, total, whole: wholeAmount)
                    }
                }
            }
        }
    }

    private func providers(_ report: UsageReport) -> [AgentProvider] {
        report.byProvider.keys.sorted {
            (metric.amount(report.byProvider[$0]!) ?? -1, $1.rawValue)
                > (metric.amount(report.byProvider[$1]!) ?? -1, $0.rawValue)
        }
    }

    private func providerRow(_ provider: AgentProvider, _ total: UsageTotal, whole: Double?) -> some View {
        Button {
            monitor.usageFilter = monitor.usageFilter == provider ? nil : provider
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Swatch(color: provider.tint).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                    Text(provider.name).font(.system(size: 15, weight: .medium))
                    Text("\(total.count.formatted()) \(total.count == 1 ? "session" : "sessions")")
                        .font(.system(size: 12)).foregroundStyle(Ink.faint)
                    Spacer(minLength: 8)
                    Text(metric.display(total)).font(.system(size: 15, weight: .medium, design: .rounded))
                        .contentTransition(.opacity)
                }
                HStack(spacing: 0) {
                    if let amount = metric.amount(total), let whole {
                        Text(
                            "\(Readout.percent(amount, of: whole)) of \(metric == .cost ? "cost" : "tokens") · "
                        )
                    }
                    Text(
                        metric == .cost
                            ? "\(Readout.tokens(total.tokens.total)) tokens"
                            : (total.estimate.map { Readout.usd($0) } ?? "unpriced"))
                }
                .font(.system(size: 12.5)).foregroundStyle(Ink.muted).padding(.leading, 17)
            }
            .monospacedDigit().lineLimit(1).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(monitor.usageFilter == nil || monitor.usageFilter == provider ? 1 : 0.45)
        .help(monitor.usageFilter == provider ? "Show all providers" : "Show only \(provider.name)")
    }

    private func explanation(_ total: UsageTotal) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(metric == .cost ? "An API estimate, not a bill" : "Processed tokens").font(.headline)
            Text(
                metric == .cost
                    ? "Published API list prices, checked \(UsageRates.checkedOn), applied offline to the token counts in local Codex and Claude Code logs. Subscriptions, credits, web search, tools and regional pricing aren’t included. Fast mode is charged at its premium."
                    : "Fresh input, cache reads, cache writes and output, as reported in local logs. Each response is counted once, even when a transcript was copied."
            )
            if total.unpriced > 0 {
                Text(
                    "Excludes \(Readout.percent(Double(total.unpriced), of: Double(total.tokens.total))) of tokens (\(Readout.tokens(total.unpriced))) with no matching price. Select a model below to set a local rate."
                )
                .foregroundStyle(Ink.warning)
            }
        }
        .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
        .padding(18).frame(width: 340)
    }

    private func timeline(_ report: UsageReport) -> some View {
        let order = providers(report)
        let points = order.flatMap { provider in
            report.dates.map { date in
                UsagePoint(
                    provider: provider, date: date,
                    value: report.series[provider]?[date].flatMap(metric.amount) ?? 0)
            }
        }
        let unit = monitor.range == .hours ? "Hourly" : "Daily"
        return VStack(alignment: .leading, spacing: 14) {
            Text(unit + (metric == .cost ? " cost" : " processed tokens")).font(.headline)
            if metric == .cost && report.total.estimate == nil {
                ContentUnavailableView(
                    "No matching prices", systemImage: "dollarsign.circle",
                    description: Text("Select a model below to add local rates.")
                )
                .frame(height: 250)
            } else {
                UsageTimeline(
                    points: points, providers: order, range: monitor.range, metric: metric,
                    placeholder: showingSkeleton
                )
                .frame(height: 250)
            }
        }
    }

    private func totals(_ total: UsageTotal) -> some View {
        let t = total.tokens
        return VStack(alignment: .leading, spacing: 16) {
            Text("Totals").font(.system(size: 15, weight: .semibold))
            HStack(alignment: .top, spacing: 24) {
                UsageFigure("Processed tokens", Readout.tokens(t.total), value: Double(t.total))
                    .help(t.total.formatted())
                UsageFigure(
                    "Cached input", Readout.tokens(t.cached), value: Double(t.cached),
                    detail: total.cacheHitRate.map { "\(Readout.percent($0, of: 1)) hit rate" }
                )
                .help("Cache reads · \(t.cached.formatted())")
                UsageFigure(
                    "Uncached input", Readout.tokens(t.input + t.writes), value: Double(t.input + t.writes)
                )
                .help(
                    "Fresh input · \(t.input.formatted())\nCache writes, 5 min · \(t.write5m.formatted())\nCache writes, 1 hour · \(t.write1h.formatted())"
                )
                UsageFigure("Output", Readout.tokens(t.output), value: Double(t.output)).help(
                    t.output.formatted())
                UsageFigure(
                    "Cache savings", total.estimate == nil ? "—" : Readout.usd(total.cost.cacheSavings),
                    value: total.cost.cacheSavings
                )
                .help("What cached input would have cost as fresh input, less what it cost.")
            }
        }
    }

    private func typeParts(_ total: UsageTotal) -> [SharePart] {
        let t = total.tokens
        let c = total.cost
        let cost = metric == .cost
        return [
            SharePart(
                name: "Input", value: cost ? c.input : Double(t.input),
                label: cost ? Readout.usd(c.input) : Readout.tokens(t.input),
                shade: 0.3),
            SharePart(
                name: "Cache read", value: cost ? c.cacheRead : Double(t.cached),
                label: cost ? Readout.usd(c.cacheRead) : Readout.tokens(t.cached), shade: 0.5),
            SharePart(
                name: "Cache write", value: cost ? c.cacheWrite : Double(t.writes),
                label: cost ? Readout.usd(c.cacheWrite) : Readout.tokens(t.writes), shade: 0.72,
                help:
                    "5 min · \(Readout.tokens(t.write5m)) tokens\n1 hour · \(Readout.tokens(t.write1h)) tokens"),
            SharePart(
                name: "Output", value: cost ? c.output : Double(t.output),
                label: cost ? Readout.usd(c.output) : Readout.tokens(t.output), shade: 1),
        ]
    }

    private func speedParts(_ report: UsageReport) -> [SharePart] {
        UsageSpeed.allCases.compactMap { speed in
            guard let total = report.bySpeed[speed] else { return nil }
            let value = metric.amount(total) ?? 0
            return SharePart(
                name: speed == .fast ? "Fast" : "Standard", value: value, label: metric.display(total),
                shade: speed == .fast ? 1 : 0.4)
        }
    }

    // MARK: Breakdown

    private struct Row: Identifiable {
        let id: String
        let title: String
        let tint: Color?
        let total: UsageTotal
        var model: UsageModel?
        var detail: String?
    }

    private func rows(_ report: UsageReport) -> [Row] {
        func ranked(_ list: [Row]) -> [Row] {
            list.sorted {
                (metric.amount($0.total) ?? -1, $1.id) > (metric.amount($1.total) ?? -1, $0.id)
            }
        }
        switch breakdown {
        case .model:
            return ranked(
                report.byModel.map { model, total in
                    Row(id: model.id, title: model.name, tint: model.provider.tint, total: total, model: model)
                })
        case .source:
            return ranked(
                report.bySource.map { source, total in
                    let perRequest = total.requests > 0 ? total.tokens.total / Int64(total.requests) : 0
                    return Row(
                        id: source.rawValue, title: source.name, tint: nil, total: total,
                        detail: "\(Readout.tokens(perRequest)) per request"
                            + (total.cacheHitRate.map { " · \(Readout.percent($0, of: 1)) cache hits" } ?? ""))
                })
        case .day:
            return report.dates.reversed().compactMap { date in
                report.byDate[date].map {
                    Row(
                        id: date.ISO8601Format(), title: monitor.range.dateLabel(date, detail: true), tint: nil,
                        total: $0)
                }
            }
        }
    }

    private func breakdownTable(_ report: UsageReport) -> some View {
        let whole = metric.amount(report.total)
        let list = rows(report)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 15) {
                Text("#").frame(width: 22, alignment: .leading)
                Picker("Group usage by", selection: $breakdown) {
                    ForEach(Breakdown.allCases, id: \.self) { field in
                        Text(field == .day && monitor.range == .hours ? "Hour" : field.rawValue).tag(field)
                    }
                }
                .labelsHidden().pickerStyle(.menu).buttonStyle(.borderless).fixedSize()
                .help("Group by model, source or time")
                .frame(maxWidth: .infinity, alignment: .leading)
                Text("Cost").frame(width: 110, alignment: .trailing)
                Text("Share").frame(width: 64, alignment: .trailing)
                Text("Tokens").frame(width: 84, alignment: .trailing)
                Spacer().frame(width: 13)
            }
            .font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.bottom, 8)
            ForEach(Array(list.enumerated()), id: \.element.id) { index, row in
                Line()
                if let model = row.model {
                    Button {
                        rate = model
                    } label: {
                        breakdownRow(row, rank: index + 1, whole: whole).rowHover()
                    }
                    .buttonStyle(.plain).help("Rates and details for \(model.name)")
                } else {
                    breakdownRow(row, rank: index + 1, whole: whole)
                }
            }
        }
    }

    private func breakdownRow(_ row: Row, rank: Int, whole: Double?) -> some View {
        let amount = metric.amount(row.total)
        return HStack(spacing: 15) {
            Text("\(rank)").foregroundStyle(Ink.faint).frame(width: 22, alignment: .leading)
            HStack(spacing: 9) {
                if let tint = row.tint { Swatch(color: tint) }
                Text(row.title).fontWeight(.medium).truncationMode(.middle)
                if row.total.unpriced > 0 && row.total.estimate != nil {
                    Image(systemName: "info.circle").foregroundStyle(Ink.warning)
                        .help("\(Readout.tokens(row.total.unpriced)) tokens have no price")
                }
                if let detail = row.detail {
                    Text(detail).font(.system(size: 12)).foregroundStyle(Ink.faint)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ShareBar(
                fraction: (amount ?? 0) / max(whole ?? 0, .leastNormalMagnitude), tint: row.tint ?? Ink.orange
            )
            .frame(width: 85)
            .opacity(whole == nil ? 0 : 1)
            Text(row.total.estimate == nil ? "Unpriced" : Readout.usd(row.total.estimate))
                .foregroundStyle(
                    row.total.estimate == nil ? Ink.faint : (metric == .cost ? Color.primary : Ink.muted)
                )
                .contentTransition(.opacity)
                .frame(width: 110, alignment: .trailing)
            Text(amount.flatMap { a in whole.map { Readout.percent(a, of: $0) } } ?? "—")
                .foregroundStyle(Ink.muted).frame(width: 64, alignment: .trailing)
            Text(Readout.tokens(row.total.tokens.total))
                .foregroundStyle(metric == .tokens ? Color.primary : Ink.muted)
                .contentTransition(.opacity)
                .frame(width: 84, alignment: .trailing).help(row.total.tokens.total.formatted())
            Image(systemName: "chevron.right").font(.system(size: 11)).frame(width: 13).foregroundStyle(
                Ink.faint
            )
            .opacity(row.model == nil ? 0 : 1)
        }
        .monospacedDigit().font(.system(size: 14)).lineLimit(1).frame(height: 48).contentShape(Rectangle())
    }

    // MARK: Notes and empty state

    @ViewBuilder private var notes: some View {
        VStack(alignment: .leading, spacing: 8) {
            if snapshot.isPartial && !isSkeleton {
                ReportMessage(
                    message:
                        "Partial local data. \(snapshot.skippedFiles.formatted()) files and \(snapshot.skippedRecords.formatted()) records couldn’t be counted.",
                    icon: "exclamationmark.triangle")
            }
            if metric == .cost, !showingSkeleton, let report, report.total.unpriced > 0 {
                ReportMessage(
                    message:
                        "The estimate excludes \(Readout.percent(Double(report.total.unpriced), of: Double(max(1, report.total.tokens.total)))) of tokens with no matching price. Select a model to set a local rate."
                )
            }
            ReportMessage(
                message:
                    "Usage reflects records still on this Mac. Deleted sessions and activity on other machines may be missing."
            )
        }
    }

    private var empty: some View {
        VStack(spacing: 12) {
            Image(systemName: "chart.xyaxis.line").font(.system(size: 30, weight: .light)).foregroundStyle(
                Ink.faint)
            Text("No activity in this window").font(.system(size: 20, weight: .semibold))
            Text("MUTX reads local Codex sessions and Claude Code project logs.").foregroundStyle(Ink.muted)
            if monitor.usageFilter != nil || monitor.range != .quarter || selectedSource != nil {
                Button("Show everything · 90 days") {
                    monitor.usageFilter = nil
                    monitor.range = .quarter
                    source = ""
                }
            }
        }.frame(maxWidth: .infinity, minHeight: 310)
    }
}

// MARK: - Parts

struct UsageFigure: View {
    let label: String
    let text: String
    let value: Double
    var detail: String?

    init(_ label: String, _ text: String, value: Double, detail: String? = nil) {
        self.label = label
        self.text = text
        self.value = value
        self.detail = detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.system(size: 12.5)).foregroundStyle(Ink.muted)
            Text(text).font(.system(size: 22, weight: .semibold, design: .rounded)).tracking(-0.3)
                .contentTransition(.opacity)
            if let detail {
                Text(detail).font(.system(size: 11.5)).foregroundStyle(Ink.faint)
            }
        }
        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct SharePart: Identifiable {
    var id: String { name }
    let name: String
    let value: Double
    let label: String
    let shade: Double
    var help: String?
}

/// A stacked bar in a grey ramp, with a legend that carries the figures.
struct ShareSection: View {
    let title: String
    let aside: (String, String)?
    let parts: [SharePart]

    var body: some View {
        let shown = parts.filter { $0.value > 0 && $0.value.isFinite }
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline)
                Spacer()
                if let aside {
                    Text(aside.0).foregroundStyle(.secondary)
                    Text(aside.1).monospacedDigit()
                }
            }
            Chart(shown) { part in
                BarMark(x: .value("Share", part.value), stacking: .normalized)
                    .foregroundStyle(Color.primary.opacity(part.shade))
                    .accessibilityLabel(part.name)
                    .accessibilityValue(part.label)
            }
            .chartXAxis(.hidden).chartYAxis(.hidden).chartLegend(.hidden)
            .frame(height: 10).clipShape(Capsule())
            HStack(spacing: 16) {
                ForEach(shown) { part in
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(part.shade))
                            .frame(width: 8, height: 8)
                        Text(part.name).foregroundStyle(.secondary)
                        Text(part.label).monospacedDigit()
                    }
                    .fixedSize().help(part.help ?? "")
                }
            }
            .font(.callout)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct UsagePoint: Identifiable {
    var id: String { provider.rawValue + date.ISO8601Format() }
    let provider: AgentProvider
    let date: Date
    let value: Double
}

/// One monotone line per provider with a soft area, scaled to the largest single series, with hover.
struct UsageTimeline: View {
    let points: [UsagePoint]
    let providers: [AgentProvider]
    let range: TimeRange
    let metric: UsageMetric
    /// Draws a grey skeleton with no labels or hover while the first totals load.
    var placeholder = false
    @State private var hovered: Date?

    private func tint(_ provider: AgentProvider) -> Color {
        placeholder ? Color.secondary.opacity(0.5) : provider.tint
    }

    private func text(_ value: Double) -> String {
        metric == .cost ? Readout.usd(value) : Readout.tokens(Int64(min(9e18, value)))
    }

    var body: some View {
        let unit: Calendar.Component = range == .hours ? .hour : .day
        Chart {
            ForEach(points) { point in
                AreaMark(
                    x: .value("Date", point.date, unit: unit), y: .value("Value", point.value),
                    stacking: .unstacked
                )
                .interpolationMethod(.monotone)
                .foregroundStyle(
                    .linearGradient(
                        colors: [tint(point.provider).opacity(0.22), tint(point.provider).opacity(0)],
                        startPoint: .top, endPoint: .bottom)
                )
                .foregroundStyle(by: .value("Provider", point.provider.name))
                LineMark(x: .value("Date", point.date, unit: unit), y: .value("Value", point.value))
                    .interpolationMethod(.monotone)
                    .lineStyle(StrokeStyle(lineWidth: 1.75))
                    .foregroundStyle(by: .value("Provider", point.provider.name))
            }
            if let hovered {
                RuleMark(x: .value("Date", hovered, unit: unit)).foregroundStyle(.secondary.opacity(0.5))
                    .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        tooltip(hovered)
                    }
            }
        }
        .chartForegroundStyleScale(
            domain: providers.map(\.name), range: providers.map(tint)
        )
        .chartLegend(.hidden)
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let number = value.as(Double.self), !placeholder {
                        Text(metric == .cost ? Readout.axisUSD(number) : Readout.tokens(Int64(number)))
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 3)) { _ in
                AxisValueLabel(format: range == .hours ? .dateTime.hour() : .dateTime.month(.abbreviated).day())
            }
        }
        .chartXAxis(placeholder ? .hidden : .automatic)
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard !placeholder, case .active(let location) = phase, let frame = proxy.plotFrame
                        else {
                            hovered = nil
                            return
                        }
                        let x = location.x - geo[frame].origin.x
                        guard let date: Date = proxy.value(atX: x) else { return }
                        let dates = Set(points.map(\.date))
                        hovered = dates.min {
                            abs($0.timeIntervalSince(date)) < abs($1.timeIntervalSince(date))
                        }
                    }
            }
        }
    }

    private func tooltip(_ date: Date) -> some View {
        let values = points.filter { $0.date == date }
        return VStack(alignment: .leading, spacing: 5) {
            Text(range.dateLabel(date, detail: true)).foregroundStyle(.secondary)
            ForEach(values) { point in
                HStack(spacing: 6) {
                    Swatch(color: point.provider.tint)
                    Text(point.provider.name)
                    Spacer(minLength: 8)
                    Text(text(point.value)).monospacedDigit()
                }
            }
            if values.count > 1 {
                Divider()
                HStack {
                    Text("Total")
                    Spacer()
                    Text(text(values.map(\.value).reduce(0, +))).monospacedDigit()
                }
            }
        }
        .font(.caption).frame(width: 190).padding(10)
        .background(.regularMaterial, in: .rect(cornerRadius: 8))
    }
}

extension UsageSource {
    var name: String {
        switch self {
        case .codexApp: "Codex app"
        case .codexCLI: "Codex CLI"
        case .claudeCode: "Claude Code CLI"
        case .claudeDesktop: "Claude desktop"
        case .agentSDK: "Agent SDK"
        case .t3Code: "T3 Code"
        case .ide: "IDE"
        case .other: "Other"
        }
    }

    var icon: String {
        switch self {
        case .codexApp, .claudeDesktop: "macwindow"
        case .codexCLI, .claudeCode: "terminal"
        case .agentSDK: "shippingbox"
        case .t3Code: "rectangle.split.2x1"
        case .ide: "chevron.left.forwardslash.chevron.right"
        case .other: "questionmark.square.dashed"
        }
    }
}

/// Redacted, greyed and gently pulsing while the first totals load. Reduce Motion keeps it still.
private struct LoadingPlaceholder: ViewModifier {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    func body(content: Content) -> some View {
        content
            .redacted(reason: active ? .placeholder : [])
            .saturation(active ? 0 : 1)
            .opacity(active ? (dim ? 0.45 : 0.8) : 1)
            .allowsHitTesting(!active)
            .accessibilityHidden(active)
            .task(id: active && !reduceMotion) {
                guard active, !reduceMotion else {
                    withAnimation(.smooth(duration: 0.3)) { dim = false }
                    return
                }
                withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) { dim = true }
            }
    }
}

extension View {
    fileprivate func loadingPlaceholder(_ active: Bool) -> some View {
        modifier(LoadingPlaceholder(active: active))
    }
}

extension UsageSnapshot {
    /// Synthetic totals that give the loading skeleton a believable shape. Never shown unredacted.
    fileprivate static func placeholder(now: Date) -> UsageSnapshot {
        let calendar = Calendar.current
        let hour = calendar.dateInterval(of: .hour, for: now)?.start ?? now
        var samples = [UsageSample]()
        for step in stride(from: 0, to: 90 * 24, by: 3) {
            guard let time = calendar.date(byAdding: .hour, value: -step, to: hour) else { continue }
            let wave = 1.3 + 0.7 * sin(Double(step) / 70) + 0.2 * sin(Double(step) / 23)
            for (index, provider) in [AgentProvider.codex, .claude].enumerated() {
                let scale = Int64(max(0.1, wave + Double(index) * 0.4) * 400_000)
                samples.append(
                    UsageSample(
                        provider: provider, model: provider == .codex ? "gpt-5.5" : "claude-opus-5-5",
                        hour: time,
                        session: "\(provider.rawValue)\(step / 24)",
                        tokens: TokenCounts(input: scale / 4, cached: scale, output: scale / 20)))
            }
        }
        let limits = [
            CodexLimit(
                windowMinutes: 300, usedPercent: 40, resetsAt: now.addingTimeInterval(7_200), observedAt: now),
            CodexLimit(
                windowMinutes: 10_080, usedPercent: 25, resetsAt: now.addingTimeInterval(300_000),
                observedAt: now),
        ]
        return UsageSnapshot(
            samples: samples, scannedAt: now, providers: [.codex, .claude], codexLimits: limits)
    }
}
