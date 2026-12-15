import MUTXCore
import SwiftUI

struct RulesPanel: View {
    private enum Filter: String, CaseIterable {
        case all = "All", found = "Found", automatic = "Automatic", problems = "Issues"
    }

    @Environment(TidyModel.self) private var tidy
    @State private var query = ""
    @State private var filter = Filter.all
    @State private var reviewing: ReviewRequest?
    @State private var opened = Set<TidyGroup>()

    var body: some View {
        let visible = tidy.overview.rules.filter(matches)
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 16) {
                AutomaticSwitch()
                Spacer()
                let items = tidy.overview.automaticFindings
                if !items.isEmpty {
                    Button("Review automatic items…") {
                        reviewing = ReviewRequest(
                            title: "Automatic items", findings: items, created: tidy.survey?.date ?? .now)
                    }.disabled(!tidy.canReviewSurvey)
                        .help("Review all items eligible under the automatic rules.")
                }
            }
            HStack {
                SearchBox(prompt: "Find a rule or tool", query: $query).frame(maxWidth: 255)
                Spacer(minLength: 12)
                ChoiceStrip("Filter rules", Filter.allCases, selected: $filter) { $0.rawValue }
            }
            if visible.isEmpty {
                Empty(
                    icon: "checklist", title: filter == .problems ? "No issues found" : "No matching rules",
                    hint: "Try a different search or filter."
                ).frame(maxWidth: .infinity, minHeight: 160)
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(TidyGroup.allCases, id: \.self) { group in
                    let statuses = visible.filter { $0.rule.group == group }
                    if !statuses.isEmpty {
                        let filtering = !query.isEmpty || filter != .all
                        let open = filtering || opened.contains(group)
                        let count = statuses.reduce(0) { $0 + $1.findings.count }
                        let bytes = statuses.reduce(Int64.zero) { $0 &+ $1.bytes }
                        let problems = statuses.filter { $0.problem != nil }.count
                        Line()
                        Button {
                            if !opened.insert(group).inserted { opened.remove(group) }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: group.symbol).foregroundStyle(Ink.orange).frame(width: 21)
                                Text(group.label).font(.system(size: 14, weight: .semibold))
                                Text("\(statuses.count) \(statuses.count == 1 ? "rule" : "rules")")
                                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                                Spacer()
                                if problems > 0 {
                                    Label("\(problems)", systemImage: "exclamationmark.triangle")
                                        .foregroundStyle(Ink.warning).help("Rules with incomplete results")
                                }
                                if count > 0 {
                                    Text("\(count) \(count == 1 ? "item" : "items") · \(Readout.size(bytes))")
                                        .font(.system(size: 12)).foregroundStyle(Ink.muted).monospacedDigit()
                                }
                                if !filtering {
                                    Image(systemName: "chevron.right").font(
                                        .system(size: 11, weight: .semibold)
                                    )
                                    .rotationEffect(.degrees(open ? 90 : 0)).foregroundStyle(Ink.faint)
                                }
                            }.frame(height: 48).padding(.horizontal, 6).contentShape(Rectangle()).rowHover()
                        }.buttonStyle(.plain).disabled(filtering)
                            .accessibilityValue(open ? "Expanded" : "Collapsed")
                        if open {
                            ForEach(statuses) { status in
                                Line().padding(.leading, 32)
                                RuleRow(status: status) { reviewing = $0 }.padding(.leading, 30)
                            }
                        }
                    }
                }
            }
        }
        .sheet(item: $reviewing) { TidyReview(request: $0) }
    }

    private func matches(_ row: RuleStatus) -> Bool {
        guard row.matches(query) else { return false }
        switch filter {
        case .all: return true
        case .found: return !row.findings.isEmpty || !row.reports.isEmpty
        case .automatic: return row.mode == .automatic
        case .problems: return row.problem != nil
        }
    }
}

extension RuleStatus {
    func matches(_ query: String) -> Bool {
        if query.isEmpty { return true }
        if [rule.title, rule.summary, id, rule.group.label].contains(where: {
            $0.localizedStandardContains(query)
        }) {
            return true
        }
        func match(_ item: TidyFinding) -> Bool {
            item.owner?.localizedStandardContains(query) == true || item.title.localizedStandardContains(query)
                || item.path?.localizedStandardContains(query) == true
                || item.detail.localizedStandardContains(query)
        }
        return reports.contains(where: match) || findings.contains(where: match)
    }
}

struct WorktreePanel: View {
    private enum Filter: String, CaseIterable {
        case all = "All", ready = "Ready", kept = "Kept"
    }

    @Environment(TidyModel.self) private var tidy
    @State private var reviewing: ReviewRequest?
    @State private var query = ""
    @State private var filter = Filter.all
    @State private var expanded = false

    var body: some View {
        let statuses = tidy.overview.group(.worktrees)
        let ready = statuses.flatMap(\.findings).filter { $0.action.kind == .removeWorktree }
        let reports = statuses.filter { $0.id == "worktree-report" }.flatMap(\.reports)
        let kept = reports.filter { $0.path != nil }
        let grouped = Dictionary(grouping: statuses.filter { $0.problem != nil }) { $0.problem ?? "" }
        let reasons = grouped.keys.sorted().map { reason in
            let names = grouped[reason, default: []].map(\.rule.title).joined(separator: ", ")
            return reason + " " + names
        }
        let issues = reasons + reports.filter { $0.path == nil }.map(\.detail)
        let partial = !issues.isEmpty || tidy.survey?.liveness.complete == false
        let noData = ready.isEmpty && kept.isEmpty
        let shown = (filter == .kept ? [] : ready) + (filter == .ready ? [] : kept)
        let visible = shown.filter { $0.matches(query) }.sorted {
            if $0.actionable != $1.actionable { return $0.actionable }
            return $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes
        }
        let eligible = visible.filter(\.actionable)
        return VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .center, spacing: 26) {
                ReadoutTitle(
                    value: tidy.survey == nil || partial && noData
                        ? "—" : Readout.size(ready.reduce(Int64(0)) { $0 &+ $1.bytes }),
                    subtitle: "\(ready.count) ready for review · \(kept.count) kept")
                Spacer()
                if !eligible.isEmpty && tidy.canReviewSurvey {
                    Button("Review \(eligible.count) worktree\(eligible.count == 1 ? "" : "s")…") {
                        reviewing = ReviewRequest(
                            title: "Review worktrees", findings: eligible, created: tidy.survey?.date ?? .now)
                    }.buttonStyle(PrimaryAction(emphasized: true))
                } else if !tidy.busy && (partial || !tidy.canReviewSurvey) {
                    Button("Retry scan") { tidy.refresh() }
                }
            }
            if partial {
                DisclosureGroup(isExpanded: $expanded) {
                    VStack(alignment: .leading, spacing: 6) {
                        if tidy.survey?.liveness.complete == false {
                            Text("Activity for some processes was unavailable. Refresh before cleaning.")
                        }
                        ForEach(issues.indices, id: \.self) { n in
                            Text(issues[n]).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        }
                    }.font(.system(size: 12)).foregroundStyle(Ink.muted)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                } label: {
                    Label("Worktree scan incomplete", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Ink.warning)
                }
            } else {
                ReportMessage(
                    message:
                        "Active, modified and protected worktrees stay in place. Clean worktrees move to Trash with their Git records. Branches stay in Git.",
                    icon: "checkmark.shield")
            }
            HStack {
                SearchBox(prompt: "Search project, agent or reason", query: $query).frame(maxWidth: 290)
                Spacer()
                ChoiceStrip("Worktrees", Filter.allCases, selected: $filter) { $0.rawValue }
            }
            if visible.isEmpty {
                Empty(
                    icon: "arrow.triangle.branch",
                    title: tidy.checking
                        ? "Scanning worktrees…"
                        : noData
                            ? (partial ? "Results unavailable" : "No worktrees found")
                            : "No matching worktrees",
                    hint: tidy.checking
                        ? "Review will be available when the scan finishes."
                        : noData
                            ? (partial
                                ? "Refresh to try the missing folders again."
                                : "Add developer folders in Settings → General or enable a worktree rule.")
                            : "Try another name or filter."
                )
                .frame(maxWidth: .infinity, minHeight: 165)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(visible) { item in
                        Line()
                        HStack(alignment: .top, spacing: 10) {
                            Text(item.actionable ? "Ready" : "Kept")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(item.actionable ? Ink.positive : Ink.muted)
                                .frame(width: 50, height: 21)
                                .background(
                                    item.actionable ? Ink.positive.opacity(0.1) : Ink.panel, in: .capsule
                                )
                                .padding(.top, 9)
                            FindingRow(finding: item)
                        }
                    }
                }
            }
        }.sheet(item: $reviewing) { TidyReview(request: $0) }
    }
}

extension TidyFinding {
    func matches(_ query: String) -> Bool {
        query.isEmpty
            || [title, detail, path ?? "", owner ?? "", rule].contains { $0.localizedStandardContains(query) }
    }
}
