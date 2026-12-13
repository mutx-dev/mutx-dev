import MUTXCore
import SwiftUI

struct DashboardReturn: View {
    @Environment(Studio.self) private var studio
    var body: some View {
        HStack {
            Spacer()
            Button {
                studio.section = .tidy
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold))
                    Brand(size: 17)
                    Text("Overview").font(.system(size: 12, weight: .medium))
                }.padding(.horizontal, 7).frame(height: 27).rowHover()
            }.buttonStyle(.plain).help("Return to Tidy")
        }
    }
}

struct Dashboard: View {
    @Environment(Studio.self) private var studio
    @Environment(Monitor.self) private var monitor
    @Environment(TidyModel.self) private var tidy

    var body: some View {
        @Bindable var studio = studio
        @Bindable var monitor = monitor
        @Bindable var tidy = tidy
        VStack(spacing: 0) {
            HStack(spacing: 13) {
                Brand(size: 24)
                ChoiceStrip("View", AppSection.allCases, selected: $studio.section) { $0.rawValue }
                Text("/").font(.system(size: 15)).foregroundStyle(Ink.faint)
                if studio.section == .tidy {
                    ChoiceStrip("Tidy view", TidyTab.allCases, selected: $tidy.tab) { $0.rawValue }
                } else {
                    sourcePicker
                }
                Spacer(minLength: 4)
                if studio.section != .tidy || tidy.tab == .overview {
                    ChoiceStrip("Time range", TimeRange.allCases, selected: $monitor.range) { $0.label }
                }
                if studio.section == .tidy ? tidy.busy : monitor.active {
                    ProgressView().controlSize(.small).frame(width: 30)
                        .help((studio.section == .tidy ? tidy.phase : monitor.phase) ?? "Working")
                } else {
                    ToolButton("Refresh (⌘R)", "arrow.clockwise") {
                        if studio.section == .tidy { tidy.refresh() } else { monitor.refresh() }
                    }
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
                    if let notice = tidy.notice {
                        HStack(spacing: 12) {
                            Text(notice).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            if tidy.tab != .activity && tidy.lastRun != nil {
                                Button("Show Activity") { tidy.tab = .activity }
                            }
                            ToolButton("Dismiss notice", "xmark") { tidy.notice = nil }
                        }.padding(.horizontal, 15).padding(.vertical, 8)
                            .background(Ink.panel, in: .rect(cornerRadius: 10))
                    }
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
                    if studio.section == .tidy {
                        TidyView()
                    } else if studio.section == .storage {
                        if let storage = monitor.storage {
                            StoragePanel(snapshot: storage)
                        } else if monitor.active {
                            StoragePlaceholder(progress: monitor.progress)
                        } else {
                            loading
                        }
                    } else if monitor.options?.usage != true {
                        UsageConsent()
                    } else {
                        UsagePanel(snapshot: monitor.usage)
                    }
                }
                .padding(.horizontal, 44).padding(.top, 29).padding(.bottom, 36)
                .frame(maxWidth: 1220, alignment: .leading)
                .frame(maxWidth: .infinity)
                .remembersScroll(
                    "dashboard." + (studio.section == .tidy ? tidy.tab.rawValue : studio.section.rawValue))
            }
            .id(studio.section == .tidy ? tidy.tab.rawValue : studio.section.rawValue)
            Line()
            HStack(spacing: 10) {
                Image(systemName: monitor.active ? "arrow.triangle.2.circlepath" : "clock")
                if let phase = tidy.phase ?? monitor.phase {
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
                Text(tidy.policy.automatic ? "·  Automatic tidy on" : "·  Automatic tidy paused")
                Spacer()
                if monitor.notice == nil && !monitor.receipts.isEmpty {
                    Button("Undo last move") { Task { await monitor.restore() } }.disabled(monitor.active)
                }
                if let activity = monitor.activity {
                    Button {
                        Bollard.open()
                    } label: {
                        Label(Bollard.running(activity), systemImage: "waveform.path.ecg")
                    }.buttonStyle(.plain).help("Open Bollard")
                }
                if studio.running {
                    Button("View running check") { studio.section = .projects }
                }
            }
            .font(.system(size: 12)).foregroundStyle(Ink.muted)
            .padding(.horizontal, 22).frame(height: 33)
        }.background(Ink.dashboard).tint(Ink.orange)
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
                "MUTX reads usage events from local session files. Messages stay out of the report. Hourly token counts, model names and hashed session ids are cached on this Mac so Usage opens at once."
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

/// Placeholder content while data loads: redacted shapes with a slow pulse, still when Reduce Motion is on.
private struct LoadingPlaceholder: ViewModifier {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dimmed = false

    func body(content: Content) -> some View {
        content
            .redacted(reason: active ? .placeholder : [])
            .opacity(active && dimmed ? 0.45 : 1)
            .animation(
                active && !reduceMotion
                    ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true) : .default,
                value: dimmed
            )
            .onAppear { dimmed = active && !reduceMotion }
            .onChange(of: active) { _, now in dimmed = now && !reduceMotion }
            .accessibilityHidden(active)
    }
}

extension View {
    func loading(_ active: Bool) -> some View { modifier(LoadingPlaceholder(active: active)) }
}

/// What Storage shows before its first location is measured: the shape of the report, not a blank page.
struct StoragePlaceholder: View {
    let progress: StorageProgress?

    var body: some View {
        VStack(alignment: .leading, spacing: 27) {
            HStack(alignment: .top, spacing: 49) {
                VStack(alignment: .leading, spacing: 17) {
                    VStack(alignment: .leading, spacing: 9) {
                        ReadoutTitle(value: "000,0 GB", subtitle: "0.000.000 files · Measured on disk")
                            .loading(true)
                        StorageProgressLine(progress: progress)
                    }
                    VStack(spacing: 9) {
                        ForEach(StorageGroup.allCases.prefix(5), id: \.self) { group in
                            HStack(spacing: 9) {
                                Swatch(color: group.tint)
                                Text(group.label).fontWeight(.medium)
                                Spacer()
                                Text("00,0 GB")
                            }.font(.system(size: 14))
                        }
                    }.loading(true)
                }.frame(width: 290, alignment: .leading)
                RoundedRectangle(cornerRadius: 8).fill(Ink.panel).frame(height: 230).frame(maxWidth: .infinity)
                    .loading(true)
            }
            VStack(spacing: 0) {
                ForEach(0..<6, id: \.self) { _ in LocationPlaceholder() }
            }
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("Measuring storage")
    }
}

/// A location row that has not been measured yet.
struct LocationPlaceholder: View {
    var body: some View {
        Line()
        HStack {
            Text("Location name").fontWeight(.medium)
            Spacer()
            Text("000.000")
            Text("00,0 GB").frame(width: 103, alignment: .trailing)
        }.font(.system(size: 14)).frame(height: 46).loading(true)
    }
}

/// "Updating… 12 of 38 locations" and the location being measured, while a scan runs.
struct StorageProgressLine: View {
    let progress: StorageProgress?
    var fallback: String?

    var body: some View {
        let measured = progress.map { "\($0.finished) of \($0.total) locations" }
        let current = progress.flatMap { progress in
            progress.name.map { name in
                progress.bytes > 0 ? "\(name) · \(Readout.size(progress.bytes)) so far" : name
            }
        }
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            ProgressView().controlSize(.mini).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 2 }
            VStack(alignment: .leading, spacing: 2) {
                Text(["Updating…", measured].compactMap { $0 }.joined(separator: " ")).fontWeight(.medium)
                if let detail = current ?? fallback {
                    Text(detail).foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.middle)
                }
            }
        }
        .font(.system(size: 12)).monospacedDigit().accessibilityElement(children: .combine)
    }
}
