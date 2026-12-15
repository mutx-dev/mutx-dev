import MUTXCore
import SwiftUI

private enum StoragePlot: String, CaseIterable {
    case modified = "Modified"
    case history = "History"
}

private enum StorageOrder {
    case size, growth, recent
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
        change = history.change(for: snapshot.comparable(filter), since: start)
        var series = [StorageGroup: [Date: Int64]]()
        var values = [StorageBreakdown]()
        for row in selected {
            var modified: Int64 = 0
            for (bin, bytes) in zip(bins, row.summary.modified(in: bins, through: snapshot.date))
            where bytes > 0 {
                series[row.group, default: [:]][bin, default: 0] += bytes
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
    @Environment(TidyModel.self) private var tidy
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let snapshot: StorageSnapshot
    @Remembered("storage.plot") private var plot = StoragePlot.modified
    @Remembered("storage.order") private var order = StorageOrder.size
    @Remembered("storage.detail") private var detail: (row: StorageRow, list: StorageDetailList)? = nil
    @State private var reviewing = false
    @State private var issues = false
    @Remembered("storage.showTrends") private var showTrends = false

    var body: some View {
        let report = StorageReport(
            snapshot: snapshot, filter: monitor.storageFilter, range: monitor.range, history: monitor.history)
        VStack(alignment: .leading, spacing: 27) {
            if report.rows.isEmpty {
                if monitor.active
                    && (monitor.storageFilter.map(snapshot.isPending) ?? !snapshot.pending.isEmpty)
                {
                    StoragePlaceholder()
                } else {
                    empty
                }
            } else {
                summary(report)
                if showTrends {
                    HStack(alignment: .top, spacing: 49) {
                        sources(report).frame(width: 265, alignment: .leading)
                        timeline(report).frame(maxWidth: .infinity)
                    }
                    stats(report)
                }
                breakdown(report)
                let protected = report.rows.flatMap(\.summary.protected)
                if !protected.isEmpty { ProtectedNote(paths: protected) }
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
        .sheet(
            isPresented: Binding(get: { detail != nil }, set: { if !$0 { detail = nil } })
        ) {
            if let detail { StorageDetail(row: detail.row, list: detail.list) }
        }
        .sheet(isPresented: $reviewing) { ReviewFiles(candidates: report.review) }
    }

    private func summary(_ report: StorageReport) -> some View {
        HStack(alignment: .center, spacing: 20) {
            let count = report.rows.reduce(0) { $0 + $1.summary.fileCount }
            VStack(alignment: .leading, spacing: 9) {
                ReadoutTitle(
                    value: Readout.size(report.total),
                    subtitle:
                        "\(count.formatted()) files · \(snapshot.issues.isEmpty ? "Measured on disk" : "Partial measurement")"
                )
                if snapshot.updating {
                    StorageProgressLine(
                        fallback:
                            "Showing the scan from \(snapshot.date.formatted(date: .abbreviated, time: .shortened))"
                    )
                    .help("Rows marked with a clock still show the previous scan.")
                }
            }
            Spacer()
            Button {
                showTrends.toggle()
            } label: {
                Label(showTrends ? "Hide trends" : "Show trends", systemImage: "chart.xyaxis.line")
            }.buttonStyle(.plain).foregroundStyle(Ink.muted)
                .accessibilityValue(showTrends ? "Expanded" : "Collapsed")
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
        .contentTransition(.numericText()).animation(figures, value: report.total)
    }

    private func sources(_ report: StorageReport) -> some View {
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
    }

    /// Figures roll as locations finish, and simply change under Reduce Motion.
    private var figures: Animation? { reduceMotion ? nil : .smooth(duration: 0.35) }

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
            Metric(
                "Mac available",
                (tidy.free ?? monitor.freeBytes).map(Readout.size) ?? (monitor.active ? "Checking…" : "—"))
            Metric("Modified · \(monitor.range.label)", Readout.size(report.recent))
            Metric("Build folders", Readout.size(report.rows.reduce(Int64.zero) { $0 + $1.summary.buildBytes }))
            Metric(
                report.change.map {
                    "Since " + $0.from.formatted(.dateTime.month(.abbreviated).day().hour().minute())
                } ?? "Change",
                Readout.delta(report.change?.bytes))
            Metric(
                "Reviewable files",
                snapshot.updating && report.review.isEmpty ? "Checking…" : report.review.count.formatted())
        }.padding(.vertical, 4)
            .contentTransition(.numericText()).animation(figures, value: report.total)
    }

    private func sort(_ key: StorageOrder, _ title: String, width: CGFloat) -> some View {
        let active = order == key
        return Button {
            order = key
        } label: {
            HStack(spacing: 5) {
                if active {
                    Image(systemName: "arrow.down").font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Ink.orange)
                }
                Text(title).foregroundStyle(active ? Color.primary : Ink.muted)
            }
            .frame(width: width, height: 25, alignment: .trailing)
            .contentShape(Rectangle()).rowHover()
        }
        .buttonStyle(.plain)
        .help("Sort by \(title), largest first")
        .accessibilityLabel("Sort by \(title)")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func breakdown(_ report: StorageReport) -> some View {
        let rows = report.entries.sorted { a, b in
            switch order {
            case .size: return a.source.bytes > b.source.bytes
            case .growth: return (a.growth ?? .min) > (b.growth ?? .min)
            case .recent: return a.modified > b.modified
            }
        }
        let hasGrowth = order == .growth || rows.contains { $0.growth != nil }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                Text("Location").frame(maxWidth: .infinity, alignment: .leading)
                Text("Files").frame(width: 78, alignment: .trailing)
                sort(.recent, "Modified · \(monitor.range.label)", width: 122)
                if hasGrowth { sort(.growth, "Growth", width: 102) }
                sort(.size, "On disk", width: 103)
                Spacer().frame(width: 17)
            }
            .font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.muted)
            .padding(.bottom, 6)
            ForEach(rows) { item in
                let row = item.source
                let stale = snapshot.pending.contains(row.id)
                Line()
                Button {
                    detail = (row, .items)
                } label: {
                    HStack(spacing: 14) {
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
                            if stale {
                                Image(systemName: "clock").font(.system(size: 11)).foregroundStyle(
                                    Ink.faint
                                )
                                .help("From the previous scan. Measuring again.")
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        ShareBar(
                            fraction: Double(row.bytes) / Double(max(1, report.total)), tint: row.group.tint
                        )
                        .frame(width: 85)
                        Text(row.summary.fileCount.formatted()).frame(width: 78, alignment: .trailing)
                            .foregroundStyle(Ink.muted)
                        Text(Readout.size(item.modified)).frame(width: 122, alignment: .trailing)
                            .foregroundStyle(order == .recent ? Color.primary : Ink.muted)
                        if hasGrowth {
                            Text(Readout.delta(item.growth)).frame(width: 102, alignment: .trailing)
                                .foregroundStyle((item.growth ?? 0) > 0 ? Ink.orange : Ink.muted)
                        }
                        Text(Readout.size(row.bytes)).fontWeight(.semibold).frame(
                            width: 103, alignment: .trailing
                        )
                        .foregroundStyle(stale ? Ink.muted : Color.primary)
                        Image(systemName: "chevron.right").font(.system(size: 11)).frame(width: 17)
                            .foregroundStyle(Ink.faint)
                    }
                    .lineLimit(1).monospacedDigit().font(.system(size: 14)).frame(height: 46).contentShape(
                        Rectangle()
                    )
                    .rowHover()
                }.buttonStyle(.plain).help(row.location.root.url.shortPath)
                if row.group == .temporary && !row.summary.families.isEmpty {
                    DisclosureGroup("Temporary file groups") { families(row) }
                        .font(.system(size: 12)).foregroundStyle(Ink.muted)
                        .padding(.leading, 18).padding(.bottom, 8)
                }
            }
            // Locations never measured before hold their place below the finished ones.
            let waiting =
                monitor.storageFilter == nil
                ? snapshot.pending.subtracting(snapshot.rows.map(\.id)).subtracting(snapshot.sizes.keys).count
                : 0
            ForEach(0..<min(waiting, 4), id: \.self) { _ in LocationPlaceholder() }
        }
    }

    /// The largest name families of a temporary folder, such as `pytest-of-*` or mktemp workspaces.
    @ViewBuilder private func families(_ row: StorageRow) -> some View {
        let shown = row.summary.families.filter { $0.bytes * 50 >= row.bytes && $0.bytes > 0 }.prefix(4)
        if !shown.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(shown)) { family in
                    FamilyRow(root: row.location.root.url, family: family, total: row.bytes, compact: true)
                }
                if row.summary.families.count > shown.count {
                    Button("All \(row.summary.families.count) name families…") { detail = (row, .families) }
                        .buttonStyle(.plain).foregroundStyle(Ink.orange).font(
                            .system(size: 12, weight: .medium)
                        )
                        .padding(.vertical, 6)
                }
            }
            .padding(.leading, 17).padding(.trailing, 31).padding(.bottom, 6)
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
