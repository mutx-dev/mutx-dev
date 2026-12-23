import AppKit
import MUTXCore
import SwiftUI

enum TidyTab: String, CaseIterable {
    case overview = "Cleanup"
    case rules = "Rules"
    case worktrees = "Worktrees"
    case coverage = "Coverage"
    case activity = "History"
}

struct TidyView: View {
    @Environment(TidyModel.self) private var tidy
    @Environment(\.undoManager) private var undoManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var tidy = tidy
        VStack(alignment: .leading, spacing: 20) {
            if let problem = tidy.policyProblem { PolicyProblem(message: problem) }
            if let banner = tidy.banner, tidy.cleanupRun == nil || tidy.tab != .overview {
                UndoBannerView(banner: banner)
            }
            switch tidy.tab {
            case .overview:
                if let run = tidy.cleanupRun { CleanupRunView(run: run) } else { CleanupPanel() }
            case .rules: RulesPanel()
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
    let id = UUID()
    let nuke: NukePlan?
    let created: Date

    init(title: String, findings: [TidyFinding], nuke: NukePlan? = nil, created: Date = .now) {
        self.nuke = nuke
        self.created = nuke?.created ?? created
        self.title = title
        self.findings = findings.filter(\.actionable)
    }
}

// MARK: Rules

/// The master switch for unattended runs, with the grace period it implies, and whether anything skips Trash.
struct AutomaticSwitch: View {
    @Environment(TidyModel.self) private var tidy
    @Environment(Permissions.self) private var permissions

    var body: some View {
        let scheduled = permissions.background == .enabled
        VStack(alignment: .leading, spacing: 4) {
            Toggle(
                "Allow automatic cleanup",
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
            Text(
                TidyFormat.permission(
                    automatic: tidy.policy.automatic, scheduled: scheduled,
                    grace: tidy.policy.graceHours)
            ).font(.system(size: 12)).foregroundStyle(Ink.muted)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(
                "Keep everything in Trash",
                isOn: Binding(
                    get: { tidy.policy.keepInTrash }, set: { on in tidy.update { $0.keepInTrash = on } })
            ).toggleStyle(.switch).controlSize(.small).font(.system(size: 13, weight: .medium)).padding(.top, 8)
            Text(
                tidy.policy.keepInTrash
                    ? "What you can rebuild or download again goes to Trash too, so you can put it back. Its space comes back when you empty Trash."
                    : "What you can rebuild, download or check out again is deleted for good, so its space comes back at once. Everything else goes to Trash. Scheduled runs only delete caches and scratch."
            ).font(.system(size: 12)).foregroundStyle(Ink.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct RuleRow: View {
    @Environment(TidyModel.self) private var tidy
    let status: RuleStatus
    let review: (ReviewRequest) -> Void
    @State private var expanded = false
    @State private var confirming: TidyMode?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let rule = status.rule
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                            .rotationEffect(.degrees(expanded ? 90 : 0)).foregroundStyle(Ink.faint).frame(
                                width: 12)
                        Text(rule.title).fontWeight(.medium).help(rule.summary)
                        Spacer(minLength: 10)
                        if let problem = status.problem {
                            Image(systemName: "exclamationmark.triangle").foregroundStyle(Ink.warning).help(
                                problem)
                        }
                        if !status.findings.isEmpty {
                            Text(
                                "\(status.findings.count) \(status.findings.count == 1 ? "item" : "items") · \(Readout.size(status.bytes))"
                            )
                            .font(.system(size: 12)).foregroundStyle(Ink.muted)
                        } else if !status.reports.isEmpty {
                            Text("Report only").font(.system(size: 12)).foregroundStyle(Ink.muted)
                        }
                        Text(
                            rule.id == "dot-worktrees" && status.mode != .off
                                ? "Always review" : status.mode.label
                        )
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(status.mode == .automatic ? Ink.orange : Ink.muted)
                        .frame(width: 98, alignment: .trailing)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            .monospacedDigit().font(.system(size: 14)).padding(.vertical, 11)
            if expanded {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Text(rule.summary).font(.system(size: 12)).foregroundStyle(Ink.muted)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        if rule.id != "dot-worktrees" { SafetyBadge(safety: rule.safety) }
                    }
                    HStack(spacing: 16) {
                        ModePicker(rule: rule, mode: status.mode) { mode in
                            if mode == .automatic && (rule.safety == .recoverable || rule.removesDirectly) {
                                confirming = mode
                            } else {
                                tidy.setMode(mode, for: rule)
                            }
                        }
                        HoursPicker(rule: rule)
                        Spacer()
                        if !status.findings.isEmpty {
                            Button("Review \(status.findings.count) Items…") {
                                guard tidy.canReviewSurvey, let date = tidy.survey?.date, status.problem == nil
                                else { return }
                                review(
                                    ReviewRequest(title: rule.title, findings: status.findings, created: date))
                            }.disabled(!tidy.canReviewSurvey || status.problem != nil)
                                .help(
                                    tidy.canReviewSurvey && status.problem == nil
                                        ? "Review this rule’s findings."
                                        : "Refresh the scan before reviewing these items.")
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
                    if !status.reports.isEmpty {
                        Text("Kept for reference").font(.headline)
                        ForEach(status.reports.prefix(25)) { finding in FindingRow(finding: finding) }
                        if status.reports.count > 25 {
                            Text("\(status.reports.count - 25) more kept items in Worktrees.").foregroundStyle(
                                Ink.muted)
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
                rule.removesDirectly
                    ? "This rule can delete items directly without asking each time. Items removed by a tool skip Trash and can’t be undone in MUTX."
                    : "MUTX will move these items to Trash without asking each time. Rebuilding or downloading them again can take time."
            )
        }
    }
}

private extension TidyRule {
    var removesDirectly: Bool {
        guard let kinds = (self as? any TidyActionKinds)?.actions else { return false }
        return kinds.contains(.command) || kinds.contains(.pruneWorktrees)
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
                TidyMode.allCases.filter { $0 != .automatic || rule.permitsAutomatic }, id: \.self
            ) {
                Text($0.label).tag($0)
            }
        }
        .labelsHidden().pickerStyle(.menu).fixedSize().frame(width: 112, alignment: .trailing)
        .help(rule.permitsAutomatic ? "" : "This rule always requires your review.")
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
    var compact = false
    @State private var explaining = false

    private var displayTitle: String {
        guard compact, let url = finding.url else { return finding.title }
        if finding.rule == "npx-cache" { return "npx · " + url.lastPathComponent }
        if finding.title.contains(url.shortPath) || finding.title.contains(url.path) {
            return url.lastPathComponent
        }
        return finding.title
    }

    var body: some View {
        HStack(alignment: compact ? .center : .top, spacing: 11) {
            if let selected {
                ReviewCheckbox(title: finding.title, isOn: selected)
                    .padding(.top, compact ? 0 : 2)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(displayTitle).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        .help(finding.title)
                    if let owner = finding.owner, !displayTitle.localizedCaseInsensitiveContains(owner),
                        finding.rule != "npx-cache"
                    {
                        Text(owner).font(.system(size: 11, weight: .medium)).foregroundStyle(Ink.muted)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Ink.panel, in: .capsule)
                    }
                }
                if let url = finding.url {
                    Text(url.shortPath).font(.system(size: 11.5)).foregroundStyle(Ink.muted).lineLimit(1)
                        .truncationMode(.middle).help(url.path)
                }
                if !compact {
                    Text(finding.detail).font(.system(size: 12)).foregroundStyle(Ink.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 10)
            VStack(alignment: .trailing, spacing: 3) {
                Text(Readout.size(finding.bytes)).monospacedDigit().fontWeight(.medium)
                if let estimate = TidyFormat.measurement(finding) {
                    Text(estimate.label).font(.system(size: 11)).foregroundStyle(Ink.warning)
                        .monospacedDigit().help(estimate.help)
                }
                if let date = finding.lastActivity {
                    Text(TidyFormat.relative(date)).font(.system(size: 11)).foregroundStyle(Ink.muted)
                }
            }.frame(width: 100, alignment: .trailing)
            ToolButton("Why is this included?", "info.circle") { explaining = true }
                .foregroundStyle(Ink.muted)
                .accessibilityHint(finding.detail)
                .popover(isPresented: $explaining, arrowEdge: .trailing) { Explanation(finding: finding) }
            if let url = finding.url {
                ToolButton("Reveal in Finder", "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        }
        .font(.system(size: 13)).padding(.horizontal, compact ? 7 : 0).padding(.vertical, 10)
        .background(
            selected?.wrappedValue == true ? Ink.selection.opacity(0.52) : .clear, in: .rect(cornerRadius: 7))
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
                if finding.actionable {
                    fact("Safety", rule.safety.explanation)
                    fact("Usual idle time", TidyFormat.hours(tidy.policy.hours[rule.id] ?? rule.defaultHours))
                }
            }
            fact(
                "What happens",
                TidyEngine.removesForGood(finding, policy: tidy.policy)
                    ? "Deletes it for good, so the space comes back at once. You can rebuild, download or check it out again."
                    : finding.action.explanation)
            if finding.actionable {
                fact(
                    "Right before acting",
                    "MUTX checks that the item is unchanged, unprotected and not used by any process. If anything differs, it skips it."
                )
            }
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

// MARK: Coverage

private struct CoveragePanel: View {
    @Environment(TidyModel.self) private var tidy
    @Environment(CleanupSession.self) private var session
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
                if area.rules.isEmpty && Discovery.canAdd(url) && !Discovery.contains(session.roots, url) {
                    Button("Add to Developer Folders") {
                        session.setRoots(session.roots + [url])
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

/// Use the same calendar boundaries for the headline, chart and run history.
struct ActivityPresentation {
    let dates: [Date]
    let runs: [TidyRun]
    let older: [TidyRun]
    let estimate: Int64
    let free: [Double?]

    init(
        runs: [TidyRun], space: [SpaceSample]?, range: TimeRange, now: Date = .now,
        calendar: Calendar = .current
    ) {
        let dates = range.bins(ending: now, calendar: calendar)
        let first = dates.first ?? now
        let current = runs.filter { $0.started >= first && $0.started <= now }
        self.dates = dates
        self.runs = current
        older = runs.filter { $0.started < first }
        estimate = current.reduce(0) { $0 &+ TidyOverview.reclaimed($1) }
        if let space {
            free = TidyOverview.free(
                space.filter { $0.date >= first && $0.date <= now },
                dates: dates, range: range, calendar: calendar)
        } else {
            free = []
        }
    }
}

private enum TidyPlot: String, CaseIterable {
    case estimate = "Cleanup estimate"
    case free = "Free space"
}

private struct ActivityPanel: View {
    @Environment(TidyModel.self) private var tidy
    @Environment(Monitor.self) private var monitor
    @Remembered("tidy.activity.expanded") private var expanded = Set<String>()
    @Remembered("tidy.plot") private var plot = TidyPlot.free
    @State private var showOlder = false
    @Remembered("tidy.activity.showChart") private var showChart = false

    var body: some View {
        let activity = ActivityPresentation(
            runs: tidy.runs, space: showChart && plot == .free ? tidy.space : nil, range: monitor.range)
        let count = activity.runs.count
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .center, spacing: 20) {
                if count > 0 {
                    ReadoutTitle(
                        value: Readout.size(activity.estimate),
                        subtitle:
                            "Cleanup estimate · \(monitor.range.caption) · \(count) \(count == 1 ? "run" : "runs")"
                    )
                } else if !activity.older.isEmpty {
                    previous(activity)
                }
                Spacer()
                Button {
                    showChart.toggle()
                } label: {
                    Label(showChart ? "Hide chart" : "Show chart", systemImage: "chart.xyaxis.line")
                }.buttonStyle(.plain).foregroundStyle(Ink.muted)
                    .accessibilityValue(showChart ? "Expanded" : "Collapsed")
            }
            if showChart { chart(activity) }
            if count == 0 && !showOlder && !showChart {
                VStack(spacing: 12) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 34, weight: .medium)).foregroundStyle(Ink.orange)
                        .accessibilityHidden(true).padding(.bottom, 6)
                    Text("No cleanups in the last \(monitor.range.caption)")
                        .font(.system(size: 20, weight: .semibold)).tracking(-0.4)
                    Text("Your reports and recovery options will appear here.")
                        .font(.system(size: 14)).foregroundStyle(Ink.muted)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 340)
            }
            if count > 0 {
                HStack {
                    Text("Cleanup history").font(.system(size: 16, weight: .semibold))
                    Spacer()
                    if !activity.older.isEmpty { previous(activity) }
                }
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                rows(activity.runs)
                if showOlder && !activity.older.isEmpty {
                    Text("Before this range").font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Ink.muted).padding(.vertical, 12)
                    rows(activity.older)
                }
            }
        }
        .onChange(of: monitor.range) { showOlder = false }
    }

    private func previous(_ activity: ActivityPresentation) -> some View {
        Button(showOlder ? "Hide older runs" : "Show older runs (\(activity.older.count))") {
            showOlder.toggle()
        }
        .controlSize(.small)
        .accessibilityValue(showOlder ? "Expanded" : "Collapsed")
    }

    private func chart(_ activity: ActivityPresentation) -> some View {
        let volume = plot == .free
        let latest = activity.free.reversed().lazy.compactMap { $0 }.first
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                if volume {
                    Text(latest.map { "\(Readout.size($0)) free at last sample" } ?? "Volume free space")
                        .font(.system(size: 15, weight: .medium)).monospacedDigit().lineLimit(1)
                } else {
                    Swatch(color: Ink.orange)
                    Text("Other runs")
                    Swatch(color: Ink.branch(1)).padding(.leading, 7)
                    Text("By you")
                }
                Spacer(minLength: 2)
                ChoiceStrip("Activity chart", TidyPlot.allCases, selected: $plot) { $0.rawValue }
            }
            if volume && latest == nil {
                chartMessage("No free-space samples yet", "MUTX records available space while it runs.")
            } else if !volume && activity.estimate == 0 {
                chartMessage(
                    "No estimated savings in this range",
                    "Restored items and fully shared files add nothing to the estimate.")
            } else {
                ReportChart(
                    dates: activity.dates, range: monitor.range,
                    series: volume
                        ? [PlotSeries(name: "Free space", tint: Ink.positive, values: activity.free)]
                        : cleanupSeries(activity),
                    mark: volume ? .history : .bars, format: { Readout.size($0) }
                ).frame(height: 166)
            }
            Text(
                volume
                    ? "Volume free space reflects all apps. Files in Trash still take up space."
                    : "Estimates exclude items put back. Space in Trash becomes available only after deletion."
            )
            .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
        }.padding(16).background(Ink.panel, in: .rect(cornerRadius: 13))
    }

    private func cleanupSeries(_ activity: ActivityPresentation) -> [PlotSeries] {
        let estimates = TidyOverview.reclaimed(activity.runs, dates: activity.dates, range: monitor.range)
        return [
            PlotSeries(name: "Other runs", tint: Ink.orange, values: estimates.unattended),
            PlotSeries(name: "By you", tint: Ink.branch(1), values: estimates.manual),
        ]
    }

    private func chartMessage(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 6) {
            Text(title).fontWeight(.medium)
            Text(detail).foregroundStyle(Ink.muted).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity).frame(height: 166)
    }

    private func rows(_ runs: [TidyRun]) -> some View {
        ForEach(runs) { run in
            Line()
            ActivityRunRow(run: run, expanded: $expanded)
        }
    }
}

private struct ActivityRunRow: View {
    @Environment(TidyModel.self) private var tidy
    let run: TidyRun
    @Binding var expanded: Set<String>

    var body: some View {
        let open = expanded.contains(run.id)
        let receipt = ActivityReceipt(run)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                Button {
                    if open { expanded.remove(run.id) } else { expanded.insert(run.id) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                            .rotationEffect(.degrees(open ? 90 : 0)).foregroundStyle(Ink.faint).frame(width: 12)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(receipt.date).fontWeight(.medium)
                            Text(receipt.outcome).font(.system(size: 12)).foregroundStyle(Ink.muted)
                            if let change = receipt.volume {
                                Text(change).font(.system(size: 11)).foregroundStyle(Ink.muted)
                            }
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 3) {
                            Text(Readout.size(receipt.estimate)).monospacedDigit().fontWeight(.medium)
                            Text("Cleanup estimate").font(.system(size: 11)).foregroundStyle(Ink.muted)
                        }
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityValue(open ? "Expanded" : "Collapsed")
                Button("Report…") { Task { await tidy.show(run) } }
                    .help("Review this cleanup and its recovery options.")
            }
            .font(.system(size: 14)).padding(.vertical, 13)
            if open {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !run.entries.isEmpty { RecoveryButton(run: run.id).padding(.vertical, 6) }
                    ForEach(run.entries) { entry in
                        ReceiptEntry(entry: entry) { Task { await tidy.restore([entry]) } }
                    }
                    ForEach(run.skipped.indices, id: \.self) { i in
                        ReceiptSkip(skip: run.skipped[i])
                    }
                }.padding(.leading, 22).padding(.bottom, 12)
            }
        }
    }
}

/// Receipt sizes refer to the current journal state. The volume change is a historical observation.
struct ActivityReceipt {
    let date: String
    let outcome: String
    let estimate: Int64
    let volume: String?

    init(_ run: TidyRun) {
        date = run.started.formatted(date: .abbreviated, time: .shortened) + " · " + run.trigger.label
        estimate = TidyOverview.reclaimed(run)
        var trash = 0, held = 0, removed = 0, restored = 0, purged = 0, deleted = 0, retained = 0
        for entry in run.entries {
            switch entry.state {
            case .trashed where entry.held: held += 1
            case .trashed: trash += 1
            case .restored: restored += 1
            case .purged: purged += 1
            case .removed: removed += 1
            case .deleted: deleted += 1
            case .retained: retained += 1
            }
        }
        var parts = [String]()
        if deleted > 0 { parts.append("\(deleted) deleted for good") }
        if retained > 0 { parts.append("\(retained) not fully deleted") }
        if trash > 0 { parts.append("\(trash) in Trash") }
        if held > 0 { parts.append("\(held) held by MUTX") }
        if removed > 0 { parts.append("\(removed) removed") }
        if restored > 0 { parts.append("\(restored) put back") }
        if purged > 0 { parts.append("\(purged) permanently deleted") }
        if !run.skipped.isEmpty { parts.append("\(run.skipped.count) skipped") }
        if run.finished == nil { parts.append("Unfinished") }
        if parts.isEmpty && run.purge == nil { parts.append("No items moved") }
        var changes = [String]()
        if let purge = run.purge {
            parts.append("\(purge.items) deleted after grace period")
            changes.append("Volume free space \(Readout.delta(purge.freed)) during deletion")
        }
        if let change = run.space?.freed {
            changes.append("Volume free space \(Readout.delta(change)) during run")
        }
        outcome = parts.joined(separator: " · ")
        volume = changes.isEmpty ? nil : changes.joined(separator: " · ")
    }
}

// MARK: Cleanup report

extension CleanupReport {
    /// Review sheets hold the original result. Resolve it against the current journal after every Put Back.
    func updated(in runs: [TidyRun]) -> CleanupReport {
        guard let latest = runs.first(where: { $0.id == run.id }) else { return self }
        return CleanupReport(run: latest, failed: failed)
    }
}

struct CleanupReportView: View {
    @Environment(TidyModel.self) private var tidy
    let report: CleanupReport
    let done: () -> Void
    @State private var restoring = false
    @State private var notice: String?

    var body: some View {
        let current = report.updated(in: tidy.runs)
        let receipt = ActivityReceipt(current.run)
        let trashed = current.removed.filter { $0.state == .trashed }
        let failures = current.failures
        let kept = current.kept
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("Cleanup report").font(.system(size: 21, weight: .semibold)).tracking(-0.45)
                Spacer()
                if !current.removed.isEmpty { RecoveryButton(run: current.id) }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("\(receipt.date) · \(receipt.outcome)").fontWeight(.medium)
                Text("Cleanup estimate \(Readout.size(receipt.estimate))")
                    .font(.system(size: 14, weight: .semibold)).monospacedDigit()
                if let change = receipt.volume { Text(change).foregroundStyle(Ink.muted) }
                if current.removed.contains(where: { $0.state == .deleted }) {
                    Text("Items that rebuild themselves were deleted for good, so their space is free already.")
                        .foregroundStyle(Ink.muted)
                }
                if current.removed.contains(where: { $0.state == .retained }) {
                    Text(
                        "MUTX couldn’t delete some items completely, so their space isn’t free. It tries again next launch."
                    )
                    .foregroundStyle(Ink.muted)
                }
                if trashed.contains(where: { !$0.held }) {
                    Text("Items in Trash still take up space. You can put them back until Trash is emptied.")
                        .foregroundStyle(Ink.muted)
                }
            }.font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            Line()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !failures.isEmpty {
                        Text("Failed (\(failures.count))").fontWeight(.semibold).foregroundStyle(Ink.negative)
                        ForEach(failures.indices, id: \.self) { i in ReceiptSkip(skip: failures[i]) }
                    }
                    if !current.removed.isEmpty {
                        HStack {
                            Text("Items (\(current.removed.count))").fontWeight(.semibold)
                            Spacer()
                            if !trashed.isEmpty {
                                Button("Put Back All") { putBack(trashed) }.controlSize(.small)
                            }
                        }.padding(.vertical, 6)
                        ForEach(current.removed) { entry in
                            ReceiptEntry(entry: entry) { putBack([entry]) }
                            Line()
                        }
                    }
                    if !kept.isEmpty {
                        Text("Kept (\(kept.count))").fontWeight(.semibold).padding(.vertical, 6)
                        ForEach(kept.indices, id: \.self) { i in ReceiptSkip(skip: kept[i]) }
                    }
                    if current.removed.isEmpty && kept.isEmpty && failures.isEmpty {
                        Text(current.run.purge == nil ? "Nothing was moved." : "No new items were moved.")
                            .foregroundStyle(Ink.muted).padding(.vertical, 12)
                    }
                }
            }
            .disabled(tidy.applying || restoring)
            Line()
            HStack(spacing: 12) {
                if restoring {
                    ProgressView().controlSize(.small)
                    Text("Putting items back…")
                } else if let notice {
                    Text(notice).font(.system(size: 12)).foregroundStyle(Ink.muted)
                        .lineLimit(2).help(notice).textSelection(.enabled)
                }
                Spacer()
                Button("Done", action: done).keyboardShortcut(.defaultAction).disabled(restoring)
            }
        }.padding(23).background(Ink.dashboard).interactiveDismissDisabled(restoring)
    }

    private func putBack(_ items: [TidyEntry]) {
        guard !restoring, !tidy.applying else { return }
        restoring = true
        Task {
            await tidy.restore(items)
            notice = tidy.notice
            restoring = false
        }
    }
}

private struct RecoveryButton: View {
    let run: String
    @State private var copied = false

    var body: some View {
        if let command = TidyFormat.recoveryCommand(for: run) {
            Button {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(command, forType: .string)
            } label: {
                Label(
                    copied ? "Copied" : "Copy recovery command",
                    systemImage: copied ? "checkmark" : "doc.on.doc")
            }.controlSize(.small)
                .help("Copy a read-only command for this version of MUTX. It lists recovery options as JSON.")
        }
    }
}

private struct ReceiptEntry: View {
    @Environment(TidyModel.self) private var tidy
    let entry: TidyEntry
    let putBack: () -> Void

    var body: some View {
        let rule = TidyEngine.rule(entry.rule)?.title ?? entry.rule
        let path = (entry.original as NSString).abbreviatingWithTildeInPath
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: entry.state.symbol).foregroundStyle(Ink.muted).frame(width: 16)
            VStack(alignment: .leading, spacing: 3) {
                // Older vendor receipts store command arguments in the original field.
                if entry.state == .removed {
                    Text(rule).fontWeight(.medium)
                    Text(entry.label).foregroundStyle(Ink.muted).font(.system(size: 11))
                } else {
                    Text(path).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(entry.original)
                        .textSelection(.enabled)
                    Text("\(rule) · \(entry.label)").foregroundStyle(Ink.muted).font(.system(size: 11))
                }
                if let revision = TidyFormat.revision(entry) {
                    Text(revision).font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.muted)
                        .lineLimit(3).truncationMode(.middle).help(revision).textSelection(.enabled)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(Readout.size(entry.bytes)).monospacedDigit().help("Item size when this run started")
            if entry.state == .trashed {
                Button("Put Back", action: putBack).controlSize(.small).disabled(tidy.applying)
            }
        }.font(.system(size: 13)).padding(.vertical, 9)
    }
}

struct ReceiptSkip: View {
    let skip: TidyRun.Skip

    var body: some View {
        let path = skip.finding.split(separator: "\u{1F}").last.map(String.init) ?? skip.finding
        VStack(alignment: .leading, spacing: 3) {
            Text(path.isEmpty ? "This run" : (path as NSString).abbreviatingWithTildeInPath)
                .lineLimit(1).truncationMode(.middle).help(path)
            Text(skip.reason).font(.system(size: 12)).foregroundStyle(Ink.muted)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }.padding(.vertical, 7)
    }
}

// MARK: Labels

enum TidyFormat {
    static func permission(automatic: Bool, scheduled: Bool, grace: Int) -> String {
        let schedule = scheduled ? "Hourly schedule on." : "Hourly schedule off."
        guard automatic else {
            return "\(schedule) Automatic rules are paused for scheduled runs, the command line and agents."
        }
        let expiry =
            grace == 0
            ? "MUTX leaves Trash alone."
            : "Default Trash grace period for automatic moves is \(hours(grace))."
        return "\(schedule) The command line and agents can also run automatic rules. \(expiry)"
    }

    static func measurement(_ finding: TidyFinding) -> (label: String, help: String)? {
        guard let value = finding.freeable else { return nil }
        guard value.measured else {
            return ("Size only", "MUTX couldn’t measure how much space deleting this item would free.")
        }
        guard value.bytes == 0 || finding.sharesSpace else { return nil }
        let detail = value.reason.map { " \($0.prefix(1).uppercased())\($0.dropFirst())." } ?? ""
        return ("Est. \(Readout.size(value.bytes))", "Estimated space available after deletion." + detail)
    }

    static func recoveryCommand(for id: String, executable: URL? = Bundle.main.executableURL) -> String? {
        guard id.utf8.count == 36, let uuid = UUID(uuidString: id), uuid.uuidString == id.uppercased(),
            let executable, executable.isFileURL, executable.host?.isEmpty != false,
            executable.path.hasPrefix("/"),
            !executable.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        let quoted = "'" + executable.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "\(quoted) --recovery \(id) --json"
    }

    static func revision(_ entry: TidyEntry) -> String? {
        if let repo = entry.repository {
            return "GitHub \(repo.owner)/\(repo.name) · \(repo.branch) · \(repo.head)"
        }
        if let tree = entry.worktree {
            return "Git \(tree.common) · \(tree.branch ?? "Detached HEAD") · \(tree.head)"
        }
        return nil
    }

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
        return run.entries.isEmpty ? "No items moved" : "≈ \(Readout.size(bytes))"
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
        case .trash: "Moves it to Trash. You can put it back from History."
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
        case .deleted: "Deleted for good"
        case .retained: "Not fully deleted"
        }
    }

    var symbol: String {
        switch self {
        case .trashed: "trash"
        case .removed: "arrow.triangle.branch"
        case .purged: "xmark.bin"
        case .restored: "arrow.uturn.backward"
        case .deleted: "trash.slash"
        case .retained: "exclamationmark.triangle"
        }
    }
}

extension TidyModel {
    /// The first survey of this launch is still running, so there is nothing true to show yet.
    var checking: Bool { survey == nil && phase != nil }
}
