import MUTXCore
import SwiftUI

private enum StoragePlot: String, CaseIterable {
    case modified = "Modified"
    case history = "History"
}

private enum StorageOrder: String, CaseIterable {
    case size = "Size"
    case growth = "Growth"
    case recent = "Modified"
}

private struct StorageBreakdown: Identifiable {
    let source: StorageRow
    let modified: Int64
    let growth: Int64?
    var id: String { source.id }
}

private struct StorageReport {
    let dates: [Date]
    let rows: [StorageRow]
    let groups: [StorageGroup]
    let buckets: [StorageGroup: [Date: Int64]]
    let ids: Set<String>
    let total: Int64
    let change: (from: Date, bytes: Int64)?
    let recent: Int64
    let entries: [StorageBreakdown]
    let review: [InventoryCandidate]

    init(snapshot: StorageSnapshot, filter: StorageGroup?, range: TimeRange, history: StorageHistory) {
        let calendar = Calendar.current
        let bins = range.bins(ending: snapshot.date, calendar: calendar)
        let start = bins.first ?? snapshot.date
        dates = bins
        let selected = snapshot.rows.filter { filter == nil || $0.group == filter }
        rows = selected
        let keys = Set(selected.map(\.id))
        ids = keys
        total = selected.reduce(0) { $0 + $1.bytes }
        let bySource = Dictionary(grouping: selected, by: \.group)
        groups = StorageGroup.allCases.filter { bySource[$0] != nil }
        change = history.change(for: keys, since: start)
        var series = [StorageGroup: [Date: Int64]]()
        var values = [StorageBreakdown]()
        for row in selected {
            var modified: Int64 = 0
            for (hour, bytes) in row.summary.buckets where hour >= start && hour <= snapshot.date {
                let key = range == .hours ? hour : calendar.startOfDay(for: hour)
                series[row.group, default: [:]][key, default: 0] += bytes
                modified += bytes
            }
            values.append(
                StorageBreakdown(
                    source: row, modified: modified,
                    growth: history.change(for: [row.id], since: start)?.bytes))
        }
        entries = values
        recent = values.reduce(0) { $0 + $1.modified }
        buckets = series
        review = selected.flatMap(\.summary.candidates).sorted { $0.bytes > $1.bytes }
    }

    func plot(_ kind: StoragePlot, history: StorageHistory) -> [PlotSeries] {
        groups.map { group in
            let values: [Double?]
            switch kind {
            case .modified:
                values = dates.map { Double(buckets[group]?[$0] ?? 0) }
            case .history:
                values = history.series(for: Set(rows.filter { $0.group == group }.map(\.id)), dates: dates)
            }
            return PlotSeries(name: group.label, tint: group.tint, values: values)
        }
    }
}

struct StoragePanel: View {
    @Environment(Monitor.self) private var monitor
    let snapshot: StorageSnapshot
    @State private var plot = StoragePlot.modified
    @State private var order = StorageOrder.size
    @State private var detail: StorageRow?
    @State private var reviewing = false
    @State private var issues = false

    var body: some View {
        let report = StorageReport(
            snapshot: snapshot, filter: monitor.storageFilter, range: monitor.range, history: monitor.history)
        VStack(alignment: .leading, spacing: 27) {
            if report.rows.isEmpty {
                empty
            } else {
                HStack(alignment: .top, spacing: 49) {
                    summary(report).frame(width: 290, alignment: .leading)
                    timeline(report).frame(maxWidth: .infinity)
                }
                stats(report)
                breakdown(report)
                ReportMessage(
                    message:
                        "Sizes show allocated space. Shared blocks, snapshots and Trash can affect how much space becomes available."
                )
            }
            if !snapshot.issues.isEmpty {
                DisclosureGroup(
                    "\(snapshot.issues.count) locations could only be measured in part", isExpanded: $issues
                ) {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(snapshot.issues) { row in
                            Text(
                                "\(row.location.root.url.shortPath) — \(row.summary.issues.joined(separator: " · "))"
                            )
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                }.font(.callout).foregroundStyle(Ink.muted)
            }
        }
        .sheet(item: $detail) { row in StorageDetail(row: row) }
        .sheet(isPresented: $reviewing) { ReviewFiles(candidates: report.review) }
    }

    private func summary(_ report: StorageReport) -> some View {
        VStack(alignment: .leading, spacing: 17) {
            let count = report.rows.reduce(0) { $0 + $1.summary.fileCount }
            ReadoutTitle(
                value: Readout.size(report.total),
                subtitle:
                    "\(count.formatted()) files · \(snapshot.issues.isEmpty ? "Measured on disk" : "Partial measurement")"
            )
            VStack(spacing: 9) {
                ForEach(report.groups, id: \.self) { group in
                    let bytes = report.rows.filter { $0.group == group }.reduce(Int64.zero) { $0 + $1.bytes }
                    Button {
                        monitor.storageFilter = monitor.storageFilter == group ? nil : group
                    } label: {
                        HStack(spacing: 9) {
                            Swatch(color: group.tint)
                            Text(group.label).fontWeight(.medium)
                            Spacer()
                            Text(Readout.size(bytes)).monospacedDigit()
                        }.font(.system(size: 14)).padding(.vertical, 1).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .help(monitor.storageFilter == group ? "Show all sources" : "Filter by \(group.label)")
                }
            }
            if !report.review.isEmpty {
                Button {
                    reviewing = true
                } label: {
                    Label(
                        "Review \(Readout.size(report.review.reduce(0) { $0 + $1.bytes }))",
                        systemImage: "checklist")
                }.buttonStyle(PrimaryAction(emphasized: true))
                    .help("Review individual old images and logs. Nothing is selected in advance.")
            } else {
                SettingsLink { Label("Manage folders", systemImage: "folder.badge.gearshape") }
                    .buttonStyle(.plain).foregroundStyle(Ink.orange).fontWeight(.medium)
            }
        }
    }

    private func timeline(_ report: StorageReport) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text(plot == .modified ? "Files by last modification" : "Measured storage")
                    .font(.system(size: 15, weight: .medium)).lineLimit(1).minimumScaleFactor(0.86)
                Spacer(minLength: 2)
                ChoiceStrip("Storage chart", StoragePlot.allCases, selected: $plot) { $0.rawValue }
            }
            if plot == .history && report.change == nil {
                chartMessage(
                    "History starts with this scan", "After the next scan, compare actual sizes across time.")
            } else if plot == .modified && report.recent == 0 {
                chartMessage(
                    "No recent changes",
                    "No measured files have a modification date in these \(monitor.range.caption).")
            } else {
                ReportChart(
                    dates: report.dates, range: monitor.range,
                    series: report.plot(plot, history: monitor.history),
                    mark: plot == .modified ? .bars : .history, format: { Readout.size($0) }
                ).frame(height: 182)
            }
            Text(
                plot == .modified
                    ? "Current size of files last edited in each interval. Switch to History to see growth."
                    : "Each point is the latest scan in that interval. Blank intervals have no measurement."
            )
            .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func chartMessage(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 6) {
            Text(title).fontWeight(.medium)
            Text(detail).foregroundStyle(Ink.muted)
        }.frame(maxWidth: .infinity).frame(height: 182)
    }

    private func stats(_ report: StorageReport) -> some View {
        HStack(spacing: 22) {
            Metric("Mac available", monitor.freeBytes.map(Readout.size) ?? "—")
            Metric("Modified · \(monitor.range.label)", Readout.size(report.recent))
            Metric("Build folders", Readout.size(report.rows.reduce(Int64.zero) { $0 + $1.summary.buildBytes }))
            Metric(
                report.change.map {
                    "Since " + $0.from.formatted(.dateTime.month(.abbreviated).day().hour().minute())
                } ?? "Change",
                Readout.delta(report.change?.bytes))
            Metric("Reviewable files", report.review.count.formatted())
        }.padding(.vertical, 4)
    }

    private func breakdown(_ report: StorageReport) -> some View {
        let rows = report.entries.sorted { a, b in
            switch order {
            case .size: return a.source.bytes > b.source.bytes
            case .growth: return (a.growth ?? .min) > (b.growth ?? .min)
            case .recent: return a.modified > b.modified
            }
        }
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Locations").font(.system(size: 16, weight: .medium))
                Spacer()
                ChoiceStrip("Sort locations", StorageOrder.allCases, selected: $order) { $0.rawValue }
            }.padding(.bottom, 14)
            HStack(spacing: 14) {
                Text("Source").frame(maxWidth: .infinity, alignment: .leading)
                Text("Files").frame(width: 78, alignment: .trailing)
                Text("Modified · \(monitor.range.label)").frame(width: 115, alignment: .trailing)
                Text("Growth").frame(width: 102, alignment: .trailing)
                Text("On disk").frame(width: 103, alignment: .trailing)
                Spacer().frame(width: 17)
            }.font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.bottom, 8)
            ForEach(rows) { item in
                let row = item.source
                Line()
                Button {
                    detail = row
                } label: {
                    HStack(spacing: 14) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 9) {
                                Swatch(color: row.group.tint)
                                Text(row.location.name).fontWeight(.medium).truncationMode(.middle)
                                if row.location.name != row.group.label {
                                    Text(row.group.label).foregroundStyle(Ink.muted).font(.system(size: 12))
                                }
                                if !row.summary.candidates.isEmpty {
                                    Image(systemName: "checklist").foregroundStyle(Ink.orange).help(
                                        "Items available for review")
                                }
                                if !row.summary.isComplete {
                                    Image(systemName: "exclamationmark.triangle").foregroundStyle(Ink.warning)
                                }
                            }
                            ShareBar(
                                fraction: Double(row.bytes) / Double(max(1, report.total)), tint: row.group.tint
                            )
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Text(row.summary.fileCount.formatted()).frame(width: 78, alignment: .trailing)
                            .foregroundStyle(Ink.muted)
                        Text(Readout.size(item.modified)).frame(width: 115, alignment: .trailing)
                        Text(Readout.delta(item.growth)).frame(width: 102, alignment: .trailing)
                            .foregroundStyle((item.growth ?? 0) > 0 ? Ink.orange : Ink.muted)
                        Text(Readout.size(row.bytes)).fontWeight(.medium).frame(
                            width: 103, alignment: .trailing)
                        Image(systemName: "chevron.right").font(.system(size: 11)).frame(width: 17)
                            .foregroundStyle(Ink.faint)
                    }
                    .lineLimit(1).monospacedDigit().font(.system(size: 14)).frame(height: 46).contentShape(
                        Rectangle()
                    )
                    .rowHover()
                }.buttonStyle(.plain).help(row.location.root.url.shortPath)
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 12) {
            Image(systemName: "internaldrive").font(.system(size: 30)).foregroundStyle(Ink.faint)
            Text("No files measured here").font(.system(size: 20, weight: .semibold))
            Text("Choose other folders or check the selected source.").foregroundStyle(Ink.muted)
            SettingsLink { Text("Choose folders…") }
        }.frame(maxWidth: .infinity, minHeight: 340)
    }
}
