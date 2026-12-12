import MUTXCore
import SwiftUI

struct DashboardReturn: View {
    @Environment(Studio.self) private var studio
    var body: some View {
        HStack {
            Spacer()
            Button {
                studio.section = .storage
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold))
                    Brand(size: 17)
                    Text("Overview").font(.system(size: 12, weight: .medium))
                }.padding(.horizontal, 7).frame(height: 27).rowHover()
            }.buttonStyle(.plain).help("Return to storage and usage")
        }
    }
}

struct Dashboard: View {
    @Environment(Studio.self) private var studio
    @Environment(Monitor.self) private var monitor

    var body: some View {
        @Bindable var studio = studio
        @Bindable var monitor = monitor
        VStack(spacing: 0) {
            HStack(spacing: 13) {
                Brand(size: 24)
                ChoiceStrip("View", AppSection.allCases, selected: $studio.section) { $0.rawValue }
                Text("/").font(.system(size: 15)).foregroundStyle(Ink.faint)
                sourcePicker
                Spacer(minLength: 4)
                ChoiceStrip("Time range", TimeRange.allCases, selected: $monitor.range) { $0.label }
                if monitor.active {
                    ProgressView().controlSize(.small).frame(width: 30).help(monitor.phase ?? "Working")
                } else {
                    ToolButton("Refresh (⌘R)", "arrow.clockwise") { monitor.refresh() }
                }
                SettingsLink {
                    Image(systemName: "gearshape").font(.system(size: 15)).frame(width: 28, height: 28)
                }
                .buttonStyle(.plain).help("Monitoring settings (⌘,)")
            }
            .padding(.leading, 86).padding(.trailing, 20).frame(height: 59)
            Line()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let notice = monitor.notice {
                        HStack(spacing: 12) {
                            Text(notice).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            if !monitor.receipts.isEmpty {
                                Button("Undo move") { Task { await monitor.restore() } }.disabled(
                                    monitor.active)
                            }
                            ToolButton("Dismiss notice", "xmark") { monitor.notice = nil }
                        }.padding(.horizontal, 15).padding(.vertical, 8)
                            .background(Ink.panel, in: .rect(cornerRadius: 10))
                    }
                    ForEach(monitor.warnings, id: \.self) {
                        ReportMessage(message: $0, icon: "exclamationmark.triangle")
                    }
                    if let error = monitor.bollardError {
                        ReportMessage(message: error, icon: "exclamationmark.triangle")
                    }
                    if studio.section == .storage {
                        if let storage = monitor.storage {
                            StoragePanel(snapshot: storage)
                        } else {
                            loading
                        }
                    } else if monitor.options?.usage != true {
                        UsageConsent()
                    } else if let usage = monitor.usage {
                        UsagePanel(snapshot: usage)
                    } else {
                        loading
                    }
                }
                .padding(.horizontal, 44).padding(.top, 29).padding(.bottom, 36)
                .frame(maxWidth: 1220, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .id(studio.section)
            Line()
            HStack(spacing: 10) {
                Image(systemName: monitor.active ? "arrow.triangle.2.circlepath" : "clock")
                if let phase = monitor.phase {
                    Text(phase).lineLimit(1)
                } else if monitor.moving {
                    Text("Checking files")
                } else if let time = monitor.storage?.date {
                    Text("Last scan \(time.formatted(date: .omitted, time: .shortened))")
                } else {
                    Text("Ready")
                }
                if let minutes = monitor.options?.minutes, minutes > 0 {
                    Text("·  Every \(minutes) min")
                }
                Spacer()
                if monitor.notice == nil && !monitor.receipts.isEmpty {
                    Button("Undo last move") { Task { await monitor.restore() } }.disabled(monitor.active)
                }
                if let count = monitor.activity?.count {
                    Button {
                        NSWorkspace.shared.open(BollardActivity.app)
                    } label: {
                        Label("Bollard · \(count) active folders", systemImage: "waveform.path.ecg")
                    }.buttonStyle(.plain).help("Open Bollard")
                }
                if studio.running {
                    Button("View running check") { studio.section = .projects }
                }
            }
            .font(.system(size: 12)).foregroundStyle(Ink.muted)
            .padding(.horizontal, 22).frame(height: 33)
        }.background(Ink.dashboard)
    }

    private var loading: some View {
        VStack(spacing: 18) {
            if monitor.active {
                ProgressView().controlSize(.regular)
                Text(monitor.phase ?? "Working").font(.system(size: 16, weight: .medium))
                Text("You can keep working while MUTX measures in the background.").foregroundStyle(Ink.muted)
            } else {
                Text("No measurements yet").font(.headline)
                Button("Refresh") { monitor.refresh() }
            }
        }.frame(maxWidth: .infinity, minHeight: 395)
    }

    @ViewBuilder private var sourcePicker: some View {
        @Bindable var monitor = monitor
        if studio.section == .storage {
            Picker("Source", selection: $monitor.storageFilter) {
                Text("All sources").tag(StorageGroup?.none)
                ForEach(
                    StorageGroup.allCases.filter { monitor.options?.selected.contains($0) == true }, id: \.self
                ) { group in
                    Text(group.label).tag(Optional(group))
                }
            }
            .labelsHidden().pickerStyle(.menu).buttonStyle(.borderless).fixedSize()
        } else {
            Picker("Provider", selection: $monitor.usageFilter) {
                Text("All providers").tag(AgentProvider?.none)
                ForEach(AgentProvider.allCases, id: \.self) { provider in
                    Text(provider.name).tag(Optional(provider))
                }
            }
            .labelsHidden().pickerStyle(.menu).buttonStyle(.borderless).fixedSize()
        }
    }
}

private struct UsageConsent: View {
    @Environment(Monitor.self) private var monitor
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: "chart.xyaxis.line").font(.system(size: 29, weight: .medium)).foregroundStyle(
                Ink.orange)
            Text("See your token usage").font(.system(size: 28, weight: .semibold)).tracking(-0.7)
            Text(
                "Compare Codex and Claude Code by model, date and provider. See input, cache reads and output, plus an API price estimate where rates are available."
            )
            Text(
                "MUTX reads usage events from local session files. Messages stay out of the report. Usage totals stay in memory until you quit or turn this off."
            )
            .foregroundStyle(Ink.muted)
            HStack(spacing: 16) {
                Button("Read local usage") {
                    guard var options = monitor.options else { return }
                    options.usage = true
                    monitor.configure(options)
                }.buttonStyle(PrimaryAction(emphasized: true)).disabled(monitor.moving)
                Link(
                    "How estimates work",
                    destination: URL(
                        string: "https://github.com/mutx-dev/mutx-dev/blob/main/docs/api-estimates.md")!)
            }
        }.font(.system(size: 14)).lineSpacing(3).frame(width: 435, alignment: .leading)
            .frame(maxWidth: .infinity, minHeight: 435)
    }
}

struct StatusPanel: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @Environment(Monitor.self) private var monitor
    @Environment(Studio.self) private var studio

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 7) {
                Brand(size: 19)
                Text("MUTX").font(.system(size: 14, weight: .bold)).tracking(0.7)
                Spacer()
                if monitor.active {
                    ProgressView().controlSize(.small)
                } else {
                    ToolButton("Refresh", "arrow.clockwise") { monitor.refresh() }
                }
                SettingsLink { Image(systemName: "gearshape").font(.system(size: 14)) }.buttonStyle(.plain)
            }
            if let storage = monitor.storage {
                VStack(alignment: .leading, spacing: 5) {
                    Text(monitor.freeBytes.map(Readout.size) ?? "—")
                        .font(.system(size: 31, weight: .medium)).tracking(-1).monospacedDigit()
                    Text("Available on this Mac").foregroundStyle(Ink.muted)
                    if let free = monitor.freeBytes, let all = storage.capacity, all > 0 {
                        ProgressView(value: max(0, min(1, 1 - Double(free) / Double(all))))
                            .tint(free < 20_000_000_000 ? Ink.orange : Ink.faint).padding(.vertical, 3)
                    }
                }
                let delta = monitor.history.change(
                    for: Set(storage.sizes.keys), since: .now.addingTimeInterval(-86_400))
                let review = storage.rows.reduce(Int64.zero) { $0 + $1.summary.candidateBytes }
                row(
                    "Watched folders", Readout.size(storage.rows.reduce(Int64.zero) { $0 + $1.bytes }), .storage
                )
                if let delta {
                    row(
                        "Since " + delta.from.formatted(.dateTime.hour().minute()), Readout.delta(delta.bytes),
                        .storage)
                }
                if review > 0 { row("To review", Readout.size(review), .storage) }
                if let usage = monitor.usage {
                    let today = Calendar.current.startOfDay(for: .now)
                    let tokens = usage.samples.lazy.filter { $0.hour >= today }.reduce(into: TokenCounts()) {
                        $0 += $1.tokens
                    }
                    row("Tokens today", Readout.tokens(tokens.total), .usage)
                    if let limit = usage.codexLimits.first(where: { $0.isCurrent(at: .now) }) {
                        row("Codex · \(limit.label) used", Readout.percent(limit.usedPercent, of: 100), .usage)
                    }
                }
                Text(monitor.phase ?? "Last scan \(storage.date.formatted(date: .omitted, time: .shortened))")
                    .lineLimit(1).font(.system(size: 11)).foregroundStyle(Ink.muted)
            } else {
                Text(monitor.phase ?? "Ready to scan").foregroundStyle(Ink.muted)
            }
            Divider()
            HStack {
                Button("Open MUTX") { show(.storage) }.keyboardShortcut(.return)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q").disabled(monitor.moving)
            }
        }.padding(17).frame(width: 304)
    }

    private func row(_ title: String, _ value: String, _ section: AppSection) -> some View {
        Button {
            show(section)
        } label: {
            HStack {
                Text(title)
                Spacer()
                Text(value).monospacedDigit().fontWeight(.medium)
                Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(Ink.faint)
            }.padding(.vertical, 2).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func show(_ section: AppSection) {
        dismiss()
        studio.section = section
        openWindow(id: "main")
        NSApp.activate()
    }
}

extension CodexLimit {
    func isCurrent(at date: Date) -> Bool {
        observedAt <= date && resetsAt > date && date.timeIntervalSince(observedAt) < 86_400
    }

    var label: String {
        if windowMinutes.isMultiple(of: 1440) { return "\(windowMinutes / 1440)d" }
        if windowMinutes.isMultiple(of: 60) { return "\(windowMinutes / 60)h" }
        return "\(windowMinutes)m"
    }
}
