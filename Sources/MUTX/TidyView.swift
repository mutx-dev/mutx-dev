import AppKit
import MUTXCore
import SwiftUI

enum TidyTab: String, CaseIterable {
    case overview = "Overview"
    case worktrees = "Worktrees"
    case coverage = "Coverage"
    case activity = "Activity"
}

struct TidyView: View {
    @Environment(TidyModel.self) private var tidy
    @Environment(\.undoManager) private var undoManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var tidy = tidy
        VStack(alignment: .leading, spacing: 20) {
            if let problem = tidy.policyProblem { PolicyProblem(message: problem) }
            if let banner = tidy.banner { UndoBannerView(banner: banner) }
            switch tidy.tab {
            case .overview: TidyOverviewPanel()
            case .worktrees: WorktreePanel()
            case .coverage: CoveragePanel()
            case .activity: ActivityPanel()
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: tidy.banner?.id)
        .sheet(item: $tidy.report) { report in
            CleanupReportView(report: report, done: { tidy.report = nil }).frame(width: 720, height: 560)
        }
        .onAppear { tidy.undoManager = undoManager }
        .onChange(of: undoManager) { tidy.undoManager = undoManager }
    }
}

/// The policy file can't be read: the defaults apply and nothing is saved until the person fixes or resets it.
private struct PolicyProblem: View {
    @Environment(TidyModel.self) private var tidy
    let message: String
    @State private var confirming = false

    var body: some View {
        GroupBox {
            HStack(alignment: .firstTextBaseline) {
                Label {
                    VStack(alignment: .leading) {
                        Text("Tidy settings couldn’t be read").bold()
                        Text(message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                }
                Spacer()
                Button("Show File") { NSWorkspace.shared.activateFileViewerSelecting([TidyPolicy.file]) }
                Button("Reset to Defaults…") { confirming = true }
            }
        }
        .alert("Reset tidy settings to the defaults?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Reset") { tidy.resetPolicy() }
        } message: {
            Text(
                "MUTX keeps the unreadable file beside it as policy.invalid-….json. Your protected folders, modes and consent start over."
            )
        }
    }
}

/// "Moved 12 items to Trash · Undo". Hides itself after a few seconds; Edit › Undo keeps working after that.
struct UndoBannerView: View {
    @Environment(TidyModel.self) private var tidy
    let banner: UndoBanner

    var body: some View {
        GroupBox {
            HStack {
                Label(banner.text, systemImage: "trash")
                Button("Undo") { tidy.undoBanner() }.help("Put everything back (⌘Z)")
                Spacer()
                Button("Dismiss") { tidy.dismissBanner() }
            }
        }
        .transition(.opacity)
    }
}

/// A set of findings a person is about to review. Nothing in it is selected in advance.
struct ReviewRequest: Identifiable {
    let title: String
    let findings: [TidyFinding]
    var id: String { title + findings.map(\.id).joined() }
}

// MARK: Overview

private enum TidyPlot: String, CaseIterable {
    case reclaimed = "Reclaimed"
    case free = "Free space"
}

private struct TidyOverviewPanel: View {
    @Environment(TidyModel.self) private var tidy
    @Environment(Monitor.self) private var monitor
    @Environment(Permissions.self) private var permissions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Remembered("tidy.plot") private var plot = TidyPlot.reclaimed
    @State private var reviewing: ReviewRequest?

    var body: some View {
        let overview = tidy.overview
        VStack(alignment: .leading, spacing: 30) {
            HStack(alignment: .top, spacing: 49) {
                summary(overview).frame(width: 290, alignment: .leading)
                chart.frame(maxWidth: .infinity)
            }
            stats
            rules(overview)
        }
        .sheet(item: $reviewing) { TidyReview(request: $0) }
    }

    private func summary(_ overview: TidyOverview) -> some View {
        VStack(alignment: .leading, spacing: 17) {
            if tidy.checking {
                VStack(alignment: .leading, spacing: 9) {
                    ReadoutTitle(value: "00,0 GB", subtitle: "Ready to tidy now").loading(true)
                    HStack(spacing: 7) {
                        ProgressView().controlSize(.mini)
                        Text("Checking…").fontWeight(.medium)
                    }.font(.system(size: 12))
                }
            } else {
                ReadoutTitle(
                    value: tidy.survey == nil ? "—" : Readout.size(overview.total),
                    subtitle: tidy.survey == nil
                        ? "Not checked yet"
                        : overview.total == 0 ? "Nothing to tidy right now" : "Ready to tidy now")
            }
            VStack(spacing: 9) {
                split("Automatic", overview.automatic, Ink.orange)
                split("Needs your review", overview.review, Ink.branch(1))
                split("Reclaimed this week", tidy.reclaimedWeek, Ink.positive)
            }
            HStack(spacing: 10) {
                Button {
                    Task { await tidy.tidyNow() }
                } label: {
                    if tidy.applying {
                        Label {
                            Text("Tidying…")
                        } icon: {
                            ProgressView().controlSize(.small)
                        }
                    } else {
                        Label("Tidy Now", systemImage: "sparkles")
                    }
                }
                .buttonStyle(PrimaryAction(emphasized: true))
                // A check in progress doesn't block it: acting re-checks every item first.
                .disabled(overview.automatic == 0 || tidy.applying)
                .help("Apply every automatic finding now. MUTX re-checks each item first.")
                if overview.review > 0 {
                    Button("Review…") {
                        reviewing = ReviewRequest(title: "Needs your review", findings: overview.reviewFindings)
                    }.buttonStyle(PrimaryAction())
                }
            }
            AutomaticSwitch()
        }
        .contentTransition(.numericText()).animation(figures, value: overview.total)
    }

    private var figures: Animation? { reduceMotion ? nil : .smooth(duration: 0.35) }

    private func split(_ title: String, _ bytes: Int64, _ tint: Color) -> some View {
        HStack(spacing: 9) {
            Swatch(color: tint)
            Text(title)
            Spacer()
            Text(Readout.size(bytes)).monospacedDigit().fontWeight(.medium).loading(tidy.checking)
        }.font(.system(size: 14))
    }

    private var chart: some View {
        let dates = monitor.range.bins(ending: .now)
        let reclaimed = TidyOverview.reclaimed(tidy.runs, dates: dates, range: monitor.range)
        let free = TidyOverview.free(tidy.space, dates: dates, range: monitor.range)
        let hasReclaimed = (reclaimed.unattended + reclaimed.manual).contains { ($0 ?? 0) > 0 }
        let hasFree = free.contains { $0 != nil }
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text(plot == .reclaimed ? "Space reclaimed" : "Free space on this Mac")
                    .font(.system(size: 15, weight: .medium)).lineLimit(1)
                Spacer(minLength: 2)
                ChoiceStrip("Tidy chart", TidyPlot.allCases, selected: $plot) { $0.rawValue }
            }
            if plot == .reclaimed && !hasReclaimed {
                chartMessage(
                    "Nothing reclaimed in these \(monitor.range.caption)",
                    "Tidy runs appear here, split into scheduled runs and the ones you start.")
            } else if plot == .free && !hasFree {
                chartMessage("Free space starts now", "MUTX samples free space while it runs.")
            } else {
                ReportChart(
                    dates: dates, range: monitor.range,
                    series: plot == .reclaimed
                        ? [
                            PlotSeries(name: "On its own", tint: Ink.orange, values: reclaimed.unattended),
                            PlotSeries(name: "By you", tint: Ink.branch(1), values: reclaimed.manual),
                        ]
                        : [PlotSeries(name: "Free", tint: Ink.positive, values: free)],
                    mark: plot == .reclaimed ? .bars : .history, format: { Readout.size($0) }
                ).frame(height: 182)
            }
        }
    }

    private func chartMessage(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 6) {
            Text(title).fontWeight(.medium)
            Text(detail).foregroundStyle(Ink.muted).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity).frame(height: 182)
    }

    private var stats: some View {
        HStack(spacing: 22) {
            let pending = tidy.checking ? "Checking…" : nil
            Metric("Free now", tidy.free.map(Readout.size) ?? pending ?? "—")
            Metric(
                "Last tidy",
                tidy.lastRun.map {
                    "\(TidyFormat.relative($0.started)) · \(TidyFormat.reclaimed($0))"
                } ?? pending ?? "Never")
            Metric("Next run", tidy.nextRun(scheduled: permissions.background == .enabled))
            Metric("Checked", tidy.survey.map { checked($0.date) } ?? pending ?? "—")
            Metric("In use", tidy.survey.map { liveness($0.liveness) } ?? pending ?? "—")
        }.padding(.vertical, 4)
            .contentTransition(.numericText()).animation(figures, value: tidy.survey?.date)
    }

    /// While a survey runs over the last one's figures, say how old they are.
    private func checked(_ date: Date) -> String {
        tidy.phase == nil
            ? date.formatted(date: .omitted, time: .shortened) : "\(TidyFormat.relative(date)) · Updating…"
    }

    private func liveness(_ summary: Liveness.Summary) -> String {
        summary.complete ? "\(summary.processes) processes" : "Couldn’t check all"
    }

    @ViewBuilder private func rules(_ overview: TidyOverview) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Rules").font(.system(size: 16, weight: .medium))
                Spacer()
                Text("Same inputs, same result. No AI.").font(.system(size: 12)).foregroundStyle(Ink.muted)
            }.padding(.bottom, 12)
            if overview.rules.isEmpty {
                Empty(
                    icon: "checklist", title: "No rules in this build",
                    hint:
                        "Rules decide what MUTX may tidy. When they ship, they appear here with what each one found."
                ).frame(maxWidth: .infinity)
            }
            ForEach(TidyGroup.allCases, id: \.self) { group in
                let statuses = overview.group(group)
                if !statuses.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: group.symbol).foregroundStyle(Ink.muted).frame(width: 18)
                        Text(group.label).font(.system(size: 13, weight: .semibold))
                        Spacer()
                        let bytes = statuses.reduce(Int64.zero) { $0 &+ $1.bytes }
                        let count = statuses.reduce(0) { $0 + $1.findings.count }
                        Text(
                            count > 0
                                ? "\(count) items · \(Readout.size(bytes))"
                                : tidy.checking ? "Checking…" : "Nothing to tidy"
                        )
                        .font(.system(size: 12)).foregroundStyle(Ink.muted).monospacedDigit()
                    }.padding(.top, 18).padding(.bottom, 6)
                    ForEach(statuses) { status in
                        Line()
                        RuleRow(status: status) { reviewing = $0 }
                    }
                }
            }
        }
    }
}

/// The master switch for unattended runs, with the grace period it implies.
struct AutomaticSwitch: View {
    @Environment(TidyModel.self) private var tidy
    @Environment(Permissions.self) private var permissions

    var body: some View {
        let scheduled = permissions.background == .enabled
        VStack(alignment: .leading, spacing: 4) {
            Toggle(
                scheduled ? "Tidy automatically every hour" : "Tidy automatically",
                isOn: Binding(
                    get: { tidy.policy.automatic },
                    set: { on in
                        // Turning it on approves the automatic rules listed right below it.
                        if on {
                            tidy.acknowledge(tidy.overview.rules.filter { $0.mode == .automatic }.map(\.rule))
                        }
                        tidy.update { $0.automatic = on }
                    })
            ).toggleStyle(.switch).controlSize(.small).font(.system(size: 13, weight: .medium))
            Text(caption(scheduled: scheduled)).font(.system(size: 12)).foregroundStyle(Ink.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func caption(scheduled: Bool) -> String {
        guard tidy.policy.automatic else { return "Paused. Rules only suggest." }
        guard scheduled else { return "No hourly schedule is on. Automatic rules run when you click Tidy Now." }
        return tidy.policy.graceHours == 0
            ? "Items stay in Trash until you empty it."
            : "Items stay in Trash for \(TidyFormat.hours(tidy.policy.graceHours))."
    }
}

private struct RuleRow: View {
    @Environment(TidyModel.self) private var tidy
    let status: RuleStatus
    let review: (ReviewRequest) -> Void
    @State private var expanded = false
    @State private var confirming: TidyMode?

    var body: some View {
        let rule = status.rule
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                            .rotationEffect(.degrees(expanded ? 90 : 0)).foregroundStyle(Ink.faint).frame(
                                width: 12)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 7) {
                                Text(rule.title).fontWeight(.medium)
                                SafetyBadge(safety: rule.safety)
                            }
                            Text(rule.summary).font(.system(size: 12)).foregroundStyle(Ink.muted).lineLimit(1)
                        }
                        Spacer(minLength: 10)
                        if let problem = status.problem {
                            Image(systemName: "exclamationmark.triangle").foregroundStyle(Ink.warning).help(
                                problem)
                        }
                        Text(
                            status.mode == .off
                                ? "Off"
                                : !status.findings.isEmpty
                                    ? "\(status.findings.count) items"
                                    : tidy.checking ? "Checking…" : "Nothing yet"
                        )
                        .foregroundStyle(Ink.muted).frame(width: 90, alignment: .trailing)
                        Text(status.findings.isEmpty ? "—" : Readout.size(status.bytes)).fontWeight(.medium)
                            .frame(width: 84, alignment: .trailing)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                ModePicker(rule: rule, mode: status.mode) { mode in
                    if mode == .automatic && rule.safety == .recoverable {
                        confirming = mode
                    } else {
                        tidy.setMode(mode, for: rule)
                    }
                }
            }
            .monospacedDigit().font(.system(size: 14)).padding(.vertical, 11)
            if expanded {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 16) {
                        HoursPicker(rule: rule)
                        Spacer()
                        if !status.findings.isEmpty {
                            Button("Review \(status.findings.count) Items…") {
                                review(ReviewRequest(title: rule.title, findings: status.findings))
                            }
                        }
                    }
                    if let problem = status.problem {
                        ReportMessage(message: problem, icon: "exclamationmark.triangle")
                    }
                    if let corrections = tidy.policy.corrections[rule.id] {
                        HStack {
                            Text(
                                "You put back or protected \(corrections.count) of its items. It asks first about what"
                                    + " you put back and wherever you corrected it twice."
                            ).font(.system(size: 12)).foregroundStyle(Ink.muted)
                            Spacer()
                            Button("Forget Corrections") { tidy.forgetCorrections(of: rule.id) }.controlSize(
                                .small)
                        }
                    }
                    ForEach(status.findings.prefix(25)) { finding in
                        FindingRow(finding: finding)
                    }
                    if status.findings.count > 25 {
                        Text("And \(status.findings.count - 25) more. Review to see all of them.")
                            .font(.system(size: 12)).foregroundStyle(Ink.muted)
                    }
                }.padding(.leading, 22).padding(.bottom, 14)
            }
        }
        .alert(
            "Tidy “\(rule.title)” automatically?",
            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } })
        ) {
            Button("Cancel", role: .cancel) {}
            Button("Turn On") { tidy.setMode(.automatic, for: rule) }
        } message: {
            Text(
                "These items can be rebuilt from Git, a registry or a download, but that takes time. Whenever automatic tidying runs, MUTX will move them to Trash without asking."
            )
        }
    }
}

private struct ModePicker: View {
    let rule: any TidyRule
    let mode: TidyMode
    let choose: (TidyMode) -> Void

    var body: some View {
        Picker(
            "Mode for \(rule.title)",
            selection: Binding(get: { mode }, set: { if $0 != mode { choose($0) } })
        ) {
            ForEach(
                TidyMode.allCases.filter { $0 != .automatic || rule.safety.ceiling == .automatic }, id: \.self
            ) {
                Text($0.label).tag($0)
            }
        }
        .labelsHidden().pickerStyle(.menu).fixedSize().frame(width: 112, alignment: .trailing)
        .help(rule.safety == .irreplaceable ? "This data can’t be rebuilt, so the rule only suggests." : "")
    }
}

private struct HoursPicker: View {
    @Environment(TidyModel.self) private var tidy
    let rule: any TidyRule

    var body: some View {
        let current = tidy.policy.hours[rule.id] ?? rule.defaultHours
        let choices = Set([1, 6, 24, 72, 168, 336, 720, rule.defaultHours, current]).sorted()
        Picker(
            "Wait until untouched for",
            selection: Binding(get: { current }, set: { tidy.setHours($0, for: rule) })
        ) {
            ForEach(choices, id: \.self) { hours in
                Text(TidyFormat.hours(hours) + (hours == rule.defaultHours ? " (default)" : "")).tag(hours)
            }
        }.pickerStyle(.menu).fixedSize().font(.system(size: 12))
    }
}

struct SafetyBadge: View {
    let safety: TidySafety
    var body: some View {
        Text(safety.label).font(.system(size: 10, weight: .semibold)).foregroundStyle(safety.tint)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(safety.tint.opacity(0.12), in: .capsule)
            .help(safety.explanation)
    }
}

/// One finding with its evidence. "Why?" explains every check behind it.
struct FindingRow: View {
    let finding: TidyFinding
    var selected: Binding<Bool>?
    @State private var explaining = false

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            if let selected {
                Toggle(finding.title, isOn: selected).labelsHidden().toggleStyle(.checkbox).padding(.top, 2)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(finding.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    if let owner = finding.owner {
                        Text(owner).font(.system(size: 11, weight: .medium)).foregroundStyle(Ink.muted)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Ink.panel, in: .capsule)
                    }
                }
                if let url = finding.url {
                    Text(url.shortPath).font(.system(size: 11)).foregroundStyle(Ink.muted).lineLimit(1)
                        .truncationMode(.middle).help(url.path)
                }
                Text(finding.detail).font(.system(size: 12)).foregroundStyle(Ink.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 10)
            VStack(alignment: .trailing, spacing: 3) {
                Text(Readout.size(finding.bytes)).monospacedDigit().fontWeight(.medium)
                if finding.sharesSpace, let freeable = finding.freeable {
                    Text("frees \(Readout.size(freeable.bytes))").font(.system(size: 11)).foregroundStyle(
                        Ink.warning
                    )
                    .help(
                        freeable.reason.map { "Removing it frees \(Readout.size(freeable.bytes)): \($0)." }
                            ?? "")
                }
                if let date = finding.lastActivity {
                    Text(TidyFormat.relative(date)).font(.system(size: 11)).foregroundStyle(Ink.muted)
                }
            }.frame(width: 100, alignment: .trailing)
            ToolButton("Why?", "questionmark.circle") { explaining = true }
                .popover(isPresented: $explaining, arrowEdge: .trailing) { Explanation(finding: finding) }
            if let url = finding.url {
                ToolButton("Reveal in Finder", "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        }
        .font(.system(size: 13)).padding(.vertical, 6)
    }
}

/// Every reason MUTX believes a finding is safe, in plain words.
private struct Explanation: View {
    @Environment(TidyModel.self) private var tidy
    let finding: TidyFinding

    var body: some View {
        let rule = TidyEngine.rule(finding.rule)
        VStack(alignment: .leading, spacing: 13) {
            Text(finding.title).font(.system(size: 15, weight: .semibold))
            fact("Evidence", finding.detail)
            if let held = tidy.policy.held(finding) { fact("Asks first", held) }
            if let rule {
                fact("Rule", "\(rule.title). \(rule.summary)")
                fact("Safety", rule.safety.explanation)
                fact(
                    "Waits",
                    "Nothing inside changed for at least \(TidyFormat.hours(tidy.policy.hours[rule.id] ?? rule.defaultHours))."
                )
            }
            fact("What happens", finding.action.explanation)
            fact(
                "Right before acting",
                "MUTX checks that the item is unchanged, unprotected and not used by any process. If anything differs, it skips it."
            )
            if let path = finding.path {
                HStack {
                    Button("Always Keep This") { tidy.protect(path) }
                    Spacer()
                    Button("Copy Path") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(path, forType: .string)
                    }
                }.controlSize(.small).padding(.top, 4)
            }
        }
        .padding(18).frame(width: 360, alignment: .leading)
    }

    private func fact(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.muted)
            Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true).textSelection(
                .enabled)
        }
    }
}

// MARK: Review & apply

struct TidyReview: View {
    @Environment(TidyModel.self) private var tidy
    @Environment(\.dismiss) private var dismiss
    let request: ReviewRequest
    @State private var chosen = Set<String>()
    @State private var confirming = false
    @State private var result: String?
    /// The findings with what each frees, once measured; until then their apparent sizes.
    @State private var measured: [TidyFinding]?

    var body: some View {
        if let id = result, let report = tidy.report, report.id == id {
            CleanupReportView(report: report) {
                tidy.report = nil
                dismiss()
            }
            .frame(width: 760, height: 580)
        } else {
            review
        }
    }

    private var review: some View {
        let findings = measured ?? request.findings
        let selected = findings.filter { chosen.contains($0.id) }
        let bytes = selected.reduce(Int64.zero) { $0 &+ $1.bytes }
        let frees = selected.reduce(Int64.zero) { $0 &+ $1.promised }
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text(request.title).font(.system(size: 21, weight: .semibold)).lineLimit(1)
                Spacer()
                Text(Readout.size(findings.reduce(Int64.zero) { $0 &+ $1.bytes }))
                    .font(.system(size: 19, weight: .medium)).monospacedDigit()
            }
            ReportMessage(
                message:
                    "Nothing is selected. Choose what to tidy. MUTX re-checks each item right before acting, and you can put trashed items back from Activity."
            )
            HStack {
                Button("Select All") { chosen = Set(findings.map(\.id)) }
                Button("Clear") { chosen = [] }.disabled(chosen.isEmpty)
                Spacer()
            }.controlSize(.small)
            Line()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(findings) { finding in
                        FindingRow(
                            finding: finding,
                            selected: Binding(
                                get: { chosen.contains(finding.id) },
                                set: { if $0 { chosen.insert(finding.id) } else { chosen.remove(finding.id) } })
                        )
                        Line()
                    }
                }
            }
            HStack {
                Text(
                    selected.isEmpty
                        ? "Nothing selected"
                        : "\(selected.count) selected · \(Readout.size(bytes))"
                            + (frees < bytes ? ", frees \(Readout.size(frees)) once Trash is emptied" : "")
                )
                .foregroundStyle(Ink.muted).monospacedDigit()
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Tidy \(selected.count) Items…") { confirming = true }
                    .buttonStyle(PrimaryAction(emphasized: true)).disabled(selected.isEmpty || tidy.applying)
            }
        }
        .padding(25).frame(width: 760, height: 580).background(Ink.dashboard)
        .task { measured = await TidyEngine.freeable(request.findings) }
        .alert("Tidy \(selected.count) \(selected.count == 1 ? "item" : "items")?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Tidy") {
                Task {
                    // The report replaces this list, inside the same sheet.
                    if let run = await tidy.apply(selected, report: false) {
                        await tidy.show(run)
                        result = run.id
                    } else {
                        dismiss()
                    }
                }
            }
        } message: {
            Text(
                "\(Readout.size(bytes)). Items go to Trash, clean worktrees included, and can be put back. Anything that changed or is in use is skipped."
            )
        }
    }
}

// MARK: Worktrees

private struct WorktreePanel: View {
    @Environment(TidyModel.self) private var tidy
    @State private var reviewing: ReviewRequest?

    var body: some View {
        let statuses = tidy.overview.group(.worktrees)
        let findings = statuses.flatMap(\.findings).sorted { $0.bytes > $1.bytes }
        let owners = Dictionary(grouping: findings) { $0.owner ?? "Other" }
        VStack(alignment: .leading, spacing: 28) {
            HStack(alignment: .bottom, spacing: 40) {
                ReadoutTitle(
                    value: tidy.survey == nil || statuses.isEmpty
                        ? "—" : Readout.size(findings.reduce(Int64.zero) { $0 &+ $1.bytes }),
                    subtitle: findings.isEmpty
                        ? "No finished worktrees right now"
                        : "\(findings.count) finished \(findings.count == 1 ? "worktree" : "worktrees") you can remove"
                )
                Spacer()
                if !findings.isEmpty {
                    Button("Review Worktrees…") {
                        reviewing = ReviewRequest(title: "Worktrees", findings: findings)
                    }.buttonStyle(PrimaryAction(emphasized: true))
                }
            }
            ReportMessage(
                message:
                    "A worktree qualifies only when it’s clean, its commits are pushed or merged, and no agent or process is using it. Anything that changed since you reviewed it is kept."
            )
            if statuses.isEmpty {
                Empty(
                    icon: "arrow.triangle.branch", title: "No worktree rules in this build",
                    hint:
                        "Worktrees from Codex, Claude Code, Cursor and T3 will appear here, grouped by the tool that made them."
                ).frame(maxWidth: .infinity)
            }
            ForEach(owners.keys.sorted(), id: \.self) { owner in
                let items = owners[owner] ?? []
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text(owner).font(.system(size: 15, weight: .medium))
                        Spacer()
                        Text("\(items.count) · \(Readout.size(items.reduce(Int64.zero) { $0 &+ $1.bytes }))")
                            .foregroundStyle(Ink.muted).monospacedDigit()
                    }.padding(.bottom, 8)
                    ForEach(items) { finding in
                        Line()
                        FindingRow(finding: finding)
                    }
                }
            }
            if !statuses.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Worktree rules").font(.system(size: 15, weight: .medium)).padding(.bottom, 8)
                    ForEach(statuses) { status in
                        Line()
                        RuleRow(status: status) { reviewing = $0 }
                    }
                }
            }
        }
        .sheet(item: $reviewing) { TidyReview(request: $0) }
    }
}

// MARK: Coverage

private struct CoveragePanel: View {
    @Environment(TidyModel.self) private var tidy
    @Environment(Studio.self) private var studio
    @Environment(Permissions.self) private var permissions
    @State private var unreadable = false

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            if let report = tidy.coverage, report.measured > 0 {
                content(report)
            } else {
                VStack(spacing: 14) {
                    if tidy.measuringCoverage {
                        ProgressView()
                        Text("Measuring every folder on your Mac…").foregroundStyle(Ink.muted)
                    } else {
                        Empty(
                            icon: "chart.pie", title: "How much can MUTX explain?",
                            hint:
                                "Coverage measures every folder on your Mac’s data volume, sorts each byte into what rules explain, your projects, your own files, apps and system data, and shows how it adds up to the space macOS reports as used."
                        )
                        Button("Measure Coverage") { tidy.measureCoverage() }.buttonStyle(
                            PrimaryAction(emphasized: true))
                    }
                }.frame(maxWidth: .infinity, minHeight: 380)
            }
        }
        // Without Full Disk Access a walk of home could reach folders that raise privacy prompts, so it waits for a click.
        .task { if tidy.coverage == nil && permissions.fullDisk == .granted { tidy.measureCoverage() } }
    }

    /// The categories in display order, with their colors. Unexplained comes last.
    private func categories(_ report: CoverageReport) -> [(String, Int64, Color)] {
        [
            ("Explained by rules", report.explained, Ink.positive), ("Projects", report.project, Ink.orange),
            ("Your files", report.personal, Ink.muted),
            ("Apps and system", report.system, Ink.faint.opacity(0.45)),
            ("Unexplained", report.unexplainedBytes, Ink.warning),
        ]
    }

    @ViewBuilder private func content(_ report: CoverageReport) -> some View {
        HStack(alignment: .bottom, spacing: 40) {
            ReadoutTitle(
                value: report.coverage.formatted(.percent.precision(.fractionLength(0))),
                subtitle: "of \(Readout.size(report.measured)) measured is accounted for")
            Spacer()
            Button {
                tidy.measureCoverage()
            } label: {
                Label("Measure Again", systemImage: "arrow.clockwise")
            }.disabled(tidy.measuringCoverage)
        }
        GeometryReader { geo in
            HStack(spacing: 2) {
                ForEach(categories(report), id: \.0) { _, bytes, color in
                    Capsule().fill(color).frame(
                        width: max(
                            bytes > 0 ? 4 : 0, geo.size.width * Double(bytes) / Double(max(1, report.measured)))
                    )
                }
            }
        }.frame(height: 8)
        HStack(spacing: 22) {
            ForEach(categories(report), id: \.0) { name, bytes, color in
                HStack(alignment: .top, spacing: 7) {
                    Swatch(color: color).padding(.top, 5)
                    Metric(name, Readout.size(bytes))
                }
            }
        }
        if let reconciliation = report.reconciliation { reconciled(reconciliation) }
        if !report.unreadable.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    DisclosureGroup(
                        "\(report.unreadable.count) places couldn’t be read", isExpanded: $unreadable
                    ) {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(report.unreadable.prefix(40), id: \.self) {
                                Text(($0 as NSString).abbreviatingWithTildeInPath).textSelection(.enabled)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                    }
                    if permissions.fullDisk != .granted {
                        Button("Grant Full Disk Access") { FullDiskAccess.openSettings() }.controlSize(.small)
                    }
                }
            }.font(.system(size: 12)).foregroundStyle(Ink.muted)
        }
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Largest areas").font(.system(size: 16, weight: .medium))
                Spacer()
                Text("Measured \(report.date.formatted(date: .omitted, time: .shortened))")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
            }.padding(.bottom, 12)
            ForEach(report.areas) { area in
                Line()
                areaRow(area, total: report.measured)
            }
        }
    }

    /// Every line that makes up the container's used space, with what it is, and whether it matches macOS.
    private func reconciled(_ reconciliation: Reconciliation) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("How \(Readout.size(reconciliation.used)) used adds up").font(
                    .system(size: 16, weight: .medium))
                Spacer()
                Text(
                    reconciliation.balanced
                        ? "Matches macOS within \(Readout.size(reconciliation.tolerance))"
                        : "\(Readout.size(abs(reconciliation.difference))) off what macOS reports"
                ).font(.system(size: 12)).foregroundStyle(reconciliation.balanced ? Ink.muted : Ink.warning)
            }.padding(.bottom, 10)
            ForEach(reconciliation.lines) { line in
                Line()
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(line.title).fontWeight(.medium)
                        Text(line.detail).font(.system(size: 11)).foregroundStyle(Ink.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if line.source != .measured {
                        Text(line.source.label).font(.system(size: 11)).foregroundStyle(Ink.faint)
                    }
                    Text(Readout.size(line.bytes)).monospacedDigit().frame(width: 90, alignment: .trailing)
                }.font(.system(size: 13)).padding(.vertical, 7)
            }
            if let purgeable = reconciliation.purgeable, purgeable > 0 {
                Text(
                    "macOS can purge \(Readout.size(purgeable)) of this on demand. It’s already counted above."
                )
                .font(.system(size: 11)).foregroundStyle(Ink.muted).padding(.top, 8)
            }
        }
    }

    private func areaRow(_ area: CoverageReport.Area, total: Int64) -> some View {
        let url = URL(filePath: area.path)
        let titles = area.rules.map { TidyEngine.rule($0)?.title ?? $0 }
        let protected = tidy.policy.protects(url)
        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Swatch(color: area.unexplained * 2 > area.bytes ? Ink.warning : Ink.positive)
                    Text(url.shortPath).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(area.path)
                    if protected {
                        Image(systemName: "lock.fill").font(.system(size: 11)).foregroundStyle(Ink.muted)
                            .help("Protected")
                    }
                }
                Text(titles.isEmpty ? Self.category(area) : titles.joined(separator: " · "))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted).lineLimit(1)
                ShareBar(
                    fraction: Double(area.bytes) / Double(max(1, total)),
                    tint: area.unexplained * 2 > area.bytes ? Ink.warning : Ink.positive)
            }
            Text(Readout.size(area.bytes)).monospacedDigit().fontWeight(.medium).frame(
                width: 100, alignment: .trailing)
            Menu {
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                if protected {
                    Button("Stop Protecting") { tidy.unprotect(area.path) }
                } else {
                    Button("Protect — Never Tidy This") { tidy.protect(area.path) }
                }
                if area.rules.isEmpty && !Discovery.contains(studio.catalog.roots, url) {
                    Button("Add as Project Folder") {
                        studio.catalog.configure(studio.catalog.roots + [url], github: studio.catalog.connected)
                        tidy.refresh()
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
        .font(.system(size: 14)).frame(height: 58)
    }
}

extension CoveragePanel {
    /// What accounts for most of an area no rule names.
    fileprivate static func category(_ area: CoverageReport.Area) -> String {
        let parts = [
            (area.project, "Project work"), (area.personal, "Your files"),
            (area.system, "Apps and system data"),
            (area.unexplained, "Not explained by any rule"),
        ]
        return parts.max { $0.0 < $1.0 }?.1 ?? "Not explained by any rule"
    }
}

// MARK: Activity

private struct ActivityPanel: View {
    @Environment(TidyModel.self) private var tidy
    @Remembered("tidy.activity.expanded") private var expanded = Set<String>()

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(alignment: .bottom) {
                ReadoutTitle(
                    value: Readout.size(tidy.reclaimedWeek),
                    subtitle: "Reclaimed in the past 7 days · \(tidy.runs.count) runs recorded")
                Spacer()
                AutomaticSwitch().frame(width: 280, alignment: .leading)
            }
            if tidy.runs.isEmpty {
                Empty(
                    icon: "clock.arrow.circlepath", title: "No tidy runs yet",
                    hint:
                        "Every run is recorded here with what moved and why. Anything trashed can be put back."
                ).frame(maxWidth: .infinity, minHeight: 300)
            }
            VStack(spacing: 0) {
                ForEach(tidy.runs) { run in
                    Line()
                    runRow(run)
                }
            }
        }
    }

    private func runRow(_ run: TidyRun) -> some View {
        let open = expanded.contains(run.id)
        let restorable = run.entries.filter { $0.state == .trashed }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                Button {
                    if open { expanded.remove(run.id) } else { expanded.insert(run.id) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                            .rotationEffect(.degrees(open ? 90 : 0)).foregroundStyle(Ink.faint).frame(width: 12)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(run.started.formatted(date: .abbreviated, time: .shortened)).fontWeight(
                                .medium)
                            Text(
                                [String?](
                                    arrayLiteral:
                                        run.trigger.label,
                                    "\(run.entries.count) \(run.entries.count == 1 ? "item" : "items")",
                                    run.skipped.isEmpty ? nil : "\(run.skipped.count) skipped",
                                    run.finished == nil ? "Didn’t finish" : nil
                                ).compactMap(\.self).joined(separator: " · ")
                            ).font(.system(size: 12)).foregroundStyle(Ink.muted)
                            if let space = Tidier.space(run) {
                                Text(space).font(.system(size: 11)).foregroundStyle(Ink.faint).lineLimit(2)
                            }
                        }
                        Spacer()
                        Text(Readout.size(TidyOverview.reclaimed(run))).monospacedDigit().fontWeight(.medium)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                Button("Report…") { Task { await tidy.show(run) } }
                    .help(
                        restorable.isEmpty
                            ? "What this run moved, kept and couldn’t do."
                            : "What this run moved, kept and couldn’t do, with Put Back All")
            }
            .font(.system(size: 14)).padding(.vertical, 11)
            if open {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(run.entries) { entry in
                        entryRow(entry)
                    }
                    ForEach(run.skipped, id: \.self) { skip in
                        HStack(alignment: .firstTextBaseline, spacing: 9) {
                            Image(systemName: "forward").foregroundStyle(Ink.faint)
                            Text(skip.finding.split(separator: "\u{1F}").last.map(String.init) ?? skip.finding)
                                .lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(skip.reason).foregroundStyle(Ink.muted).lineLimit(2)
                        }.font(.system(size: 12)).padding(.vertical, 6)
                    }
                }.padding(.leading, 22).padding(.bottom, 12)
            }
        }
    }

    private func entryRow(_ entry: TidyEntry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: entry.state.symbol).foregroundStyle(Ink.muted).frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text((entry.original as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(
                    .middle
                )
                .help(entry.original)
                Text(
                    [TidyEngine.rule(entry.rule)?.title ?? entry.rule, entry.label].joined(
                        separator: " · ")
                ).font(.system(size: 11)).foregroundStyle(Ink.muted)
                if let restore = entry.restore, entry.state == .removed {
                    Text(restore).font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.muted)
                        .textSelection(.enabled).lineLimit(2)
                }
            }
            Spacer()
            Text(Readout.size(entry.bytes)).monospacedDigit()
            if entry.state == .trashed {
                Button("Put Back") { Task { await tidy.restore([entry]) } }.controlSize(.small).disabled(
                    tidy.applying)
            } else if let restore = entry.restore, entry.state == .removed {
                Button("Copy Command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(restore, forType: .string)
                }.controlSize(.small)
            }
        }.font(.system(size: 13)).padding(.vertical, 6)
    }
}

// MARK: Cleanup report

/// What one run did: failures first, then what moved with Undo per row and Put Back All, then what was kept and why.
struct CleanupReportView: View {
    @Environment(TidyModel.self) private var tidy
    let report: CleanupReport
    let done: () -> Void

    var body: some View {
        let trashed = report.removed.filter { $0.state == .trashed }
        VStack(alignment: .leading) {
            Text("Cleanup Report").font(.title2)
            Text(summary).foregroundStyle(.secondary)
            if let space = Tidier.space(report.run) { Text(space).font(.callout).foregroundStyle(.secondary) }
            List {
                if !report.failures.isEmpty {
                    Section("Failed") {
                        ForEach(rows(report.failures, "failed")) { row in skipRow(row.skip) }
                    }
                }
                Section {
                    if report.removed.isEmpty { Text("Nothing was moved.").foregroundStyle(.secondary) }
                    ForEach(report.removed) { entry in entryRow(entry) }
                } header: {
                    HStack {
                        Text("Removed")
                        Spacer()
                        if !trashed.isEmpty {
                            Button("Put Back All") { Task { await tidy.restore(trashed) } }.disabled(
                                tidy.applying)
                        }
                    }
                }
                if !report.kept.isEmpty {
                    Section("Kept") {
                        ForEach(rows(report.kept, "kept")) { row in skipRow(row.skip) }
                    }
                }
            }
            HStack {
                Spacer()
                Button("Done", action: done).keyboardShortcut(.defaultAction)
            }
        }
        .padding()
    }

    private var summary: String {
        let run = report.run
        var parts = [
            run.started.formatted(date: .abbreviated, time: .shortened), run.trigger.label,
            Readout.size(TidyOverview.reclaimed(run)),
            "\(report.removed.count) removed", "\(report.kept.count) kept",
        ]
        if !report.failures.isEmpty { parts.append("\(report.failures.count) failed") }
        return parts.joined(separator: " · ")
    }

    private func entryRow(_ entry: TidyEntry) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text((entry.original as NSString).lastPathComponent)
                Text(
                    [
                        (entry.original as NSString).abbreviatingWithTildeInPath,
                        TidyEngine.rule(entry.rule)?.title ?? entry.rule, entry.label,
                    ].joined(separator: " · ")
                )
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                .help(entry.original)
            }
            Spacer()
            Text(Readout.size(entry.bytes)).monospacedDigit()
            if entry.state == .trashed {
                Button("Undo") { Task { await tidy.restore([entry]) } }.disabled(tidy.applying)
            }
        }
    }

    /// Skips carry no id of their own, and List rows need ids that are unique across all sections.
    private struct SkipRow: Identifiable {
        let id: String
        let skip: TidyRun.Skip
    }

    private func rows(_ skips: [TidyRun.Skip], _ section: String) -> [SkipRow] {
        skips.enumerated().map { SkipRow(id: "\(section)-\($0.offset)", skip: $0.element) }
    }

    private func skipRow(_ skip: TidyRun.Skip) -> some View {
        let path = skip.finding.split(separator: "\u{1F}").last.map(String.init) ?? skip.finding
        return VStack(alignment: .leading) {
            Text(path.isEmpty ? "This run" : (path as NSString).abbreviatingWithTildeInPath).lineLimit(1)
                .truncationMode(.middle).help(path)
            Text(skip.reason).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }
}

// MARK: Labels

enum TidyFormat {
    static func hours(_ hours: Int) -> String {
        switch hours {
        case 0: "no wait"
        case 168: "1 week"
        case 336: "2 weeks"
        case let h where h % 24 == 0: h == 24 ? "1 day" : "\(h / 24) days"
        default: hours == 1 ? "1 hour" : "\(hours) hours"
        }
    }

    static func reclaimed(_ run: TidyRun) -> String {
        let bytes = TidyOverview.reclaimed(run)
        return bytes > 0 ? Readout.size(bytes) : "Nothing to tidy"
    }

    static func relative(_ date: Date) -> String {
        date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
    }
}

extension TidyGroup {
    var label: String {
        switch self {
        case .agents: "Agent sessions and logs"
        case .temporary: "Temporary files"
        case .worktrees: "Worktrees"
        case .dependencies: "Dependencies"
        case .caches: "Caches"
        case .simulators: "Simulators and devices"
        case .captures: "Screenshots and captures"
        case .system: "System"
        }
    }

    var symbol: String {
        switch self {
        case .agents: "sparkles"
        case .temporary: "hourglass"
        case .worktrees: "arrow.triangle.branch"
        case .dependencies: "shippingbox"
        case .caches: "archivebox"
        case .simulators: "iphone"
        case .captures: "camera.viewfinder"
        case .system: "gearshape.2"
        }
    }
}

extension TidySafety {
    var label: String {
        switch self {
        case .regenerable: "Rebuilds itself"
        case .recoverable: "Can be rebuilt"
        case .irreplaceable: "Can’t be rebuilt"
        }
    }

    var tint: Color {
        switch self {
        case .regenerable: Ink.positive
        case .recoverable: Ink.warning
        case .irreplaceable: Ink.negative
        }
    }

    var explanation: String {
        switch self {
        case .regenerable: "Scratch or cache data its tool recreates on its own. May run automatically."
        case .recoverable:
            "Can be rebuilt from Git, a registry or a download, at a cost in time. Automatic only if you turn it on."
        case .irreplaceable: "History, evidence or your own work. MUTX only suggests; you always confirm."
        }
    }
}

extension TidyMode {
    var label: String {
        switch self {
        case .off: "Off"
        case .review: "Review"
        case .automatic: "Automatic"
        }
    }
}

extension TidyTrigger {
    var label: String {
        switch self {
        case .manual: "By you"
        case .scheduled: "Scheduled"
        case .cli: "Command line"
        case .mcp: "Agent via MCP"
        case .hook: "Session hook"
        }
    }
}

extension TidyAction {
    var explanation: String {
        switch kind {
        case .trash: "Moves it to Trash. You can put it back from Activity."
        case .removeWorktree:
            "Moves the clean worktree to Trash with Git’s record of it, only if nothing changed since review. Undo puts both back."
        case .pruneWorktrees: "Removes Git’s records of worktrees that no longer exist. Files aren’t touched."
        case .command:
            "Runs \(arguments.first.map { ($0 as NSString).lastPathComponent } ?? "a vendor tool") with fixed arguments."
        case .system:
            "MUTX’s system helper checks it again as root and moves it to a holding folder. Undo puts it back; after the grace period the helper deletes it."
        case .report: "Nothing. It’s listed so you know about it."
        }
    }
}

extension TidyEntry {
    /// Held system items have no Trash: they wait in the helper's holding folder.
    var label: String {
        guard held else { return state.label }
        switch state {
        case .trashed: return "Held by MUTX"
        case .purged: return "Deleted after the grace period"
        default: return state.label
        }
    }
}

extension TidyEntry.State {
    var label: String {
        switch self {
        case .trashed: "In Trash"
        case .removed: "Removed"
        case .purged: "Emptied from Trash"
        case .restored: "Put back"
        }
    }

    var symbol: String {
        switch self {
        case .trashed: "trash"
        case .removed: "arrow.triangle.branch"
        case .purged: "xmark.bin"
        case .restored: "arrow.uturn.backward"
        }
    }
}

extension TidyModel {
    /// The first survey of this launch is still running, so there is nothing true to show yet.
    fileprivate var checking: Bool { survey == nil && phase != nil }
}
