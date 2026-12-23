import MUTXCore
import SwiftUI

/// A checkbox changes totals, but not which items pass the policy or which rows match the filter.
final class ReviewCache {
    private var source: (request: UUID, measured: [TidyFinding]?, policy: TidyPolicy)?
    private var findings = [TidyFinding]()
    private var positions = [String: Int]()
    private var rows: ReviewRows?
    private var last: (chosen: Set<String>, selection: ReviewSelection)?

    func selection(
        _ request: ReviewRequest, measured: [TidyFinding]?, chosen: Set<String>, query: String,
        policy: TidyPolicy
    ) -> ReviewSelection {
        if source?.request != request.id || source?.measured != measured
            || source?.policy.home != policy.home || source?.policy.modes != policy.modes
            || source?.policy.protected != policy.protected || source?.policy.keepInTrash != policy.keepInTrash
        {
            source = (request.id, measured, policy)
            findings = (measured ?? request.findings).filter { item in
                guard item.actionable, policy.modes[item.rule] != .off else { return false }
                return item.url.map { !policy.protects($0, checkingMarkers: false) } ?? true
            }
            positions = Dictionary(
                findings.indices.map { (findings[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
            rows = nil
        }
        let current: ReviewRows
        if let rows, rows.query == query {
            current = rows
        } else {
            current = ReviewRows(findings, query: query, grouped: request.nuke != nil)
            rows = current
            last = nil
        }
        if let last, last.chosen == chosen { return last.selection }
        // Keep the plan's order, even when the user selected items in a different order.
        let indices = chosen.compactMap { positions[$0] }
        let selected = indices.count == findings.count ? findings : indices.sorted().map { findings[$0] }
        let result = ReviewSelection(current, selected: selected, policy: policy)
        last = (chosen, result)
        return result
    }
}

final class ReviewRows {
    let query: String
    let findings: [TidyFinding]
    let visible: [TidyFinding]
    let visibleIDs: Set<String>?
    let selectable: Set<String>
    let sections: [CleanupPreview.Category]
    let hasProjects: Bool

    init(_ findings: [TidyFinding], query: String, grouped: Bool) {
        self.query = query
        self.findings = findings
        hasProjects = findings.contains { $0.rule == VerifiedCheckout.ruleID }
        visible = query.isEmpty ? findings : findings.filter { $0.matches(query) }
        visibleIDs = query.isEmpty ? nil : Set(visible.map(\.id))
        sections = grouped ? CleanupPreview.categories(for: visible) : []
        // Bulk selection never approves a project, personal file, helper operation or irreversible command.
        selectable = Set(
            visible.compactMap { item in
                guard item.rule != VerifiedCheckout.ruleID, !item.rule.hasPrefix("personal-"),
                    item.action.kind == .trash || item.action.kind == .removeWorktree
                else { return nil }
                return item.id
            })
    }
}

struct ReviewSelection {
    let rows: ReviewRows
    var findings: [TidyFinding] { rows.findings }
    var visible: [TidyFinding] { rows.visible }
    var selectable: Set<String> { rows.selectable }
    var sections: [CleanupPreview.Category] { rows.sections }
    var hasProjects: Bool { rows.hasProjects }
    let selected: [TidyFinding]
    let hasUnmeasured: Bool
    let hiddenCount: Int
    let bytes: Int64
    let estimate: Int64
    let repos: [TidyFinding]
    let commands: [TidyFinding]
    let held: Int
    /// Items deleted for good instead of moved to Trash.
    let deleting: Int

    init(_ rows: ReviewRows, selected: [TidyFinding], policy: TidyPolicy) {
        self.rows = rows
        self.selected = selected
        hiddenCount = rows.visibleIDs.map { ids in selected.count { !ids.contains($0.id) } } ?? 0
        hasUnmeasured = selected.contains { $0.freeable?.measured == false }
        bytes = selected.reduce(0) { $0 &+ $1.bytes }
        estimate = selected.reduce(0) { $0 &+ $1.promised }
        repos = selected.filter { $0.rule == VerifiedCheckout.ruleID }
        commands = selected.filter { $0.action.kind == .pruneWorktrees || $0.action.kind == .command }
        held = selected.count { $0.action.kind == .system }
        deleting = selected.count { TidyEngine.removesForGood($0, policy: policy) }
    }

    var confirmation: String {
        var lines = [String]()
        let trash = selected.count - commands.count - held - deleting
        if deleting > 0 {
            lines.append(
                "\(deleting) \(deleting == 1 ? "item" : "items") you can rebuild, download or check out again \(deleting == 1 ? "is" : "are") deleted for good, so the space comes back at once."
            )
        }
        if trash > 0 {
            lines.append(
                "\(trash) \(trash == 1 ? "item goes" : "items go") to Trash. Undo works until Trash is emptied."
            )
        }
        if !repos.isEmpty {
            lines.append(
                "Whole projects will be checked against GitHub again. After emptying Trash, recovery depends on the remote remaining accessible."
            )
            lines += repos.map { "• \($0.title)  \($0.url?.shortPath ?? "")" }
        }
        if held > 0 { lines.append("\(held) system items will be held until their grace period ends.") }
        if !commands.isEmpty {
            lines.append("\(commands.count) operations can’t be undone.")
            lines += commands.map { "• \($0.title)" }
        }
        if hiddenCount > 0 { lines.append("\(hiddenCount) selected items are outside your filter.") }
        return lines.joined(separator: "\n")
    }
}

struct TidyReview: View {
    @Environment(TidyModel.self) private var tidy
    @Environment(\.dismiss) private var dismiss
    let request: ReviewRequest
    @State private var chosen = Set<String>()
    @State private var confirming = false
    @State private var result: CleanupReport?
    @State private var query = ""
    @State private var cache = ReviewCache()
    @State private var measured: [TidyFinding]?
    @State private var applying = false

    var body: some View {
        Group {
            if let result {
                CleanupReportView(report: result) { dismiss() }
            } else {
                review(
                    cache.selection(
                        request, measured: measured, chosen: chosen, query: query, policy: tidy.policy))
            }
        }
        .frame(width: 756, height: 562).background(Ink.dashboard)
        .interactiveDismissDisabled(applying)
    }

    @ViewBuilder private func reviewRows(_ rows: [TidyFinding]) -> some View {
        ForEach(rows) { item in
            if item.rule == VerifiedCheckout.ruleID {
                Label("Whole project · GitHub required", systemImage: "externaldrive.badge.icloud")
                    .font(.caption.weight(.medium)).foregroundStyle(Ink.orange).padding(.top, 8)
            } else if [.command, .pruneWorktrees, .system].contains(item.action.kind) {
                Label(item.action.explanation, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(Ink.warning).padding(.top, 8)
            }
            FindingRow(
                finding: item,
                selected: Binding(
                    get: { chosen.contains(item.id) },
                    set: { if $0 { chosen.insert(item.id) } else { chosen.remove(item.id) } }),
                compact: request.nuke != nil && item.action.kind == .trash
                    && item.rule != VerifiedCheckout.ruleID)
            Line()
        }
    }

    private func reviewTable(_ list: ReviewSelection) -> some View {
        let sections = list.sections
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                if list.visible.isEmpty {
                    VStack(spacing: 9) {
                        Image(systemName: "magnifyingglass").font(.system(size: 24))
                        Text(
                            list.findings.isEmpty
                                ? "These items are now protected or disabled." : "No results for this filter."
                        )
                        .foregroundStyle(Ink.muted)
                        if !query.isEmpty { Button("Clear filter") { query = "" } }
                    }.frame(maxWidth: .infinity).padding(.vertical, 60)
                } else if sections.count < 2 {
                    reviewRows(list.visible)
                } else {
                    ForEach(sections) { group in
                        Section {
                            reviewRows(group.items)
                        } header: {
                            HStack(spacing: 9) {
                                Image(systemName: group.icon).foregroundStyle(Ink.orange).frame(width: 17)
                                Text(group.title).fontWeight(.semibold)
                                Text(group.items.count.formatted()).foregroundStyle(Ink.muted)
                                Spacer()
                                Text(Readout.size(group.bytes)).fontWeight(.semibold).monospacedDigit()
                            }
                            .font(.system(size: 12))
                            .padding(.horizontal, 10).frame(height: 32)
                            .background(Ink.panel, in: .rect(cornerRadius: 7))
                            .padding(.vertical, 4)
                            .background(Ink.dashboard)
                        }
                    }
                }
            }.padding(.trailing, 7)
        }
    }

    private func review(_ list: ReviewSelection) -> some View {
        let count = list.selected.count
        let irreversible = !list.commands.isEmpty
        let verb =
            request.nuke != nil
            ? "Nuke" : irreversible || list.held > 0 || list.deleting > 0 ? "Apply" : "Move to Trash"
        return VStack(alignment: .leading, spacing: 13) {
            HStack(alignment: .center, spacing: 11) {
                if let level = request.nuke?.level {
                    LevelGlyph(level: level).foregroundStyle(Ink.orange)
                        .frame(width: 30, height: 30).background(Ink.selection, in: .rect(cornerRadius: 8))
                        .accessibilityHidden(true)
                }
                Text(request.title).font(.system(size: 21, weight: .semibold)).tracking(-0.45).lineLimit(1)
                Spacer()
                Text("\(list.visible.count.formatted()) \(list.visible.count == 1 ? "item" : "items")")
                    .foregroundStyle(Ink.muted).monospacedDigit()
            }
            Text(
                list.hasProjects
                    ? "Choose whole projects individually. Each project must still match GitHub at cleanup."
                    : "Choose what to clean up. Files that change or come into use will stay in place."
            )
            .foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                SearchBox(prompt: "Filter by tool, folder or project", query: $query).frame(maxWidth: 292)
                Spacer()
                Button(
                    list.selectable.count == list.visible.count ? "Select visible" : "Select reversible items"
                ) {
                    chosen.formUnion(list.selectable)
                }.disabled(list.selectable.isEmpty || list.selectable.isSubset(of: chosen))
                Button("Clear selection") { chosen.removeAll() }.disabled(chosen.isEmpty)
            }.disabled(applying)
            reviewTable(list)
                .disabled(applying)
                .overlay(alignment: .bottom) { Line() }
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(count == 0 ? "Nothing selected" : "\(count) selected · \(Readout.size(list.bytes))")
                        .font(.system(size: 14, weight: .semibold)).monospacedDigit()
                    if list.hiddenCount > 0 {
                        Text("\(list.hiddenCount) selected outside this filter").foregroundStyle(Ink.warning)
                    } else if irreversible {
                        Text("Some operations can’t be undone.").foregroundStyle(Ink.warning)
                    } else if list.hasUnmeasured {
                        Text("Some sizes include shared blocks. Space freed may be lower.").foregroundStyle(
                            Ink.muted)
                    } else if list.estimate < list.bytes {
                        Text("About \(Readout.size(list.estimate)) after emptying Trash").foregroundStyle(
                            Ink.muted)
                    } else if count > 0 && measured == nil {
                        Text("Checking for shared storage…").foregroundStyle(Ink.muted)
                    }
                }.font(.system(size: 12))
                Spacer()
                if applying {
                    MoveStatus()
                } else {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("\(verb)…") { confirming = true }
                        .buttonStyle(PrimaryAction(emphasized: true))
                        .disabled(count == 0 || tidy.applying || tidy.policyProblem != nil)
                }
            }.frame(minHeight: 39)
        }
        .padding(23)
        .task(priority: .attended) {
            let findings = await TidyEngine.freeable(request.findings)
            if !Task.isCancelled { measured = findings }
        }
        .confirmationDialog(
            "\(verb) · \(count) \(count == 1 ? "item" : "items") · \(Readout.size(list.bytes))",
            isPresented: $confirming, titleVisibility: .visible
        ) {
            Button("\(verb) \(count) \(count == 1 ? "item" : "items")", role: .destructive) {
                applying = true
                if let plan = request.nuke {
                    let chosen = list.selected
                    dismiss()
                    Task { await tidy.apply(chosen, nuke: plan) }
                    return
                }
                Task {
                    defer { applying = false }
                    guard
                        let run = await tidy.apply(
                            list.selected, report: false, created: request.created)
                    else {
                        dismiss()
                        return
                    }
                    result = await tidy.makeReport(run)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(list.confirmation)
        }
    }
}

struct MoveStatus: View {
    @Environment(TidyModel.self) private var tidy
    var body: some View {
        HStack(spacing: 9) {
            if let count = tidy.moveCount, count.total > 0 {
                ProgressView(value: Double(count.completed), total: Double(count.total)).frame(width: 85)
                Text("\(count.completed) of \(count.total)").monospacedDigit()
            } else {
                ProgressView().controlSize(.small)
                Text("Verifying files…")
            }
            Button(tidy.stopping ? "Stopping…" : "Stop") { tidy.stopMoving() }
                .disabled(tidy.stopping).help("Finish the current item and keep everything else in place.")
        }
    }
}
