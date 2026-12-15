import AppKit
import MUTXCore
import SwiftUI

/// The review, dial and category rows describe one immutable preview. Build it away from the render loop.
struct CleanupPreview: Sendable {
    struct Category: Identifiable, Sendable {
        let id: String
        let title: String
        let icon: String
        let items: [TidyFinding]
        let bytes: Int64
        let detail: String
    }
    let plan: NukePlan
    let categories: [Category]
    let problems: [String]
    let census: Liveness.Summary

    nonisolated static func build(
        _ level: NukeLevel, survey: TidySurvey, policy: TidyPolicy, roots: [URL],
        keeping: [URL] = [], inventory: DeveloperInventory? = nil,
        verification: DeveloperInventory.Verification = .init()
    ) async -> Self {
        let plan = NukePlan(
            level: level, survey: survey, policy: policy,
            verified: verification.verified, inventory: inventory, roots: roots, keeping: keeping)
        let relevant = survey.outcomes.filter { item in
            level.includes(item.rule)
                || (level != .sweep
                    && ["idle-build-outputs", "idle-dependencies", "worktree-report"].contains(item.rule))
        }
        let problems =
            relevant.compactMap { outcome -> String? in
                guard let problem = outcome.problem else { return nil }
                return "\(TidyEngine.rule(outcome.rule)?.title ?? outcome.rule) — \(problem)"
            } + (inventory?.problems ?? [])
            + relevant.flatMap(\.findings).filter {
                !$0.actionable
                    && ($0.path == nil || ["idle-build-outputs", "idle-dependencies"].contains($0.rule))
            }.map(\.detail)
        return Self(
            plan: plan, categories: categories(for: plan.findings), problems: Array(Set(problems)).sorted(),
            census: survey.liveness)
    }

    nonisolated static func categories(for findings: [TidyFinding]) -> [Category] {
        let groups = Dictionary(grouping: findings, by: \.rule)
        let rows: [Category] = groups.map { id, items in
            let title: String
            let icon: String
            switch id {
            case VerifiedCheckout.ruleID: (title, icon) = ("Verified GitHub projects", "checkmark.seal")
            case "developer-outputs": (title, icon) = ("Project artifacts", "shippingbox")
            case "developer-caches": (title, icon) = ("Developer caches", "hammer")
            case "browser-caches": (title, icon) = ("Browser caches", "globe")
            case "developer-worktrees": (title, icon) = ("Linked worktrees", "arrow.triangle.branch")
            case "npx-cache": (title, icon) = ("npx installs", "terminal")
            case "tool-download-caches", "download-caches":
                (title, icon) = ("Download caches", "arrow.down.to.line")
            case "codex-empty-worktrees": (title, icon) = ("Empty worktree folders", "arrow.triangle.branch")
            case "app-caches": (title, icon) = ("Agent app caches", "square.stack.3d.up")
            case "electron-app-caches": (title, icon) = ("Electron app caches", "app.dashed")
            case "temporary-tool-folders": (title, icon) = ("Temporary tool folders", "hourglass")
            case "agent-app-logs", "agent-logs", "dev-tool-logs":
                (title, icon) = (TidyEngine.rule(id)?.title ?? "Old logs", "doc.text")
            default:
                let rule = TidyEngine.rule(id)
                title = rule?.title ?? id
                icon = rule?.group.symbol ?? "folder"
            }
            let owners = Set(items.compactMap(\.owner)).sorted()
            let detail =
                owners.isEmpty
                ? (items.first?.url?.shortPath ?? "")
                : owners.prefix(4).joined(separator: ", ") + (owners.count > 4 ? " +\(owners.count - 4)" : "")
            return Category(
                id: id, title: title, icon: icon, items: items,
                bytes: items.reduce(0) { $0 &+ $1.bytes }, detail: detail)
        }
        return rows.sorted {
            let left = $0.id == VerifiedCheckout.ruleID
            let right = $1.id == VerifiedCheckout.ruleID
            if left != right { return left }
            return $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes
        }
    }
}

struct CleanupPanel: View {
    private struct Scan: Equatable {
        let revision: UInt64
        let level: NukeLevel
        let folders: [URL]
        let roots: [URL]
        let keeping: [URL]
        let waiting: Bool
        let refresh: UInt64
    }

    @Environment(TidyModel.self) private var tidy
    @Environment(CleanupSession.self) private var session
    @State private var preview: CleanupPreview?
    @State private var inventory: DeveloperInventory?
    @State private var verification = DeveloperInventory.Verification()
    @State private var folders = [URL]()
    @State private var preparing = false
    @State private var preparedScan: Scan?
    @State private var progress: SurveyProgress?
    @State private var verifying = false
    @State private var personal = false
    @State private var reviewing: ReviewRequest?
    @State private var issuesExpanded = false
    @State private var showAll = false

    private var scan: Scan {
        Scan(
            revision: tidy.revision, level: tidy.intensity,
            folders: folders, roots: session.roots, keeping: session.pinnedFolders,
            waiting: tidy.applying,
            refresh: tidy.intensity == .moab ? tidy.moabRefresh : 0)
    }

    private var plan: NukePlan? {
        preparedScan == scan ? preview?.plan : nil
    }

    private var loading: Bool {
        preparing || (plan == nil && (tidy.busy || tidy.intensity == .moab))
    }

    private var requiresRefresh: Bool {
        preview?.census.complete == false || preview?.census.bollardProblem != nil || plan?.expired() == true
    }

    private var scanProgress: SurveyProgress? {
        tidy.intensity == .moab || preparing ? progress : tidy.progress
    }

    private var scanTitle: String {
        if tidy.applying { return "Rechecking selected items" }
        if let status = scanProgress { return status.checking }
        if tidy.intensity == .moab { return "Finding projects and generated files" }
        if preparing { return "Verifying build inputs" }
        return tidy.phase ?? "Checking active processes"
    }

    var body: some View {
        @Bindable var tidy = tidy
        let scan = scan
        let empty = plan?.findings.isEmpty != false
        let rescan = requiresRefresh || empty
        let sweeping = tidy.intensity == .sweep
        VStack(alignment: .leading, spacing: 16) {
            NukeDial(
                level: $tidy.intensity, plan: plan, busy: loading || tidy.applying,
                progress: scanProgress, status: scanTitle, hint: hint, button: button,
                disabled: loading || tidy.applying || (rescan && tidy.busy) || tidy.policyProblem != nil,
                rescan: rescan,
                partial: preview.map {
                    !$0.census.complete || $0.census.bollardProblem != nil || !$0.problems.isEmpty
                } ?? false,
                review: {
                    guard let plan, !requiresRefresh else { return }
                    reviewing = ReviewRequest(
                        title: "Review \(plan.level.name)", findings: plan.findings, nuke: plan)
                }
            ) {
                guard let plan, !rescan, !plan.expired(), preview?.census.complete == true else {
                    tidy.refreshTab(); return
                }
                if sweeping {
                    Task { await tidy.apply(plan.findings, nuke: plan) }
                } else {
                    reviewing = ReviewRequest(
                        title: "Review \(plan.level.name)", findings: plan.findings, nuke: plan)
                }
            }
            if tidy.intensity == .moab {
                DeveloperScope(
                    folders: $folders, inventory: inventory, verification: verification, verifying: $verifying,
                    personal: $personal)
            }
            if let preview, let plan {
                if !preview.census.complete || preview.census.bollardProblem != nil || !preview.problems.isEmpty
                {
                    scanIssues(preview)
                }
                contents(preview, plan)
            }
        }
        .onChange(of: tidy.intensity) {
            showAll = false; issuesExpanded = false
        }
        .task(id: scan) {
            progress = nil
            preparedScan = nil
            preview = nil
            inventory = nil
            verification = .init()
            guard !scan.waiting, !tidy.applying else { preparing = false; return }
            guard scan.level == .moab || tidy.hasCurrentScope else { preparing = false; return }
            preparing = true
            let policy = tidy.policy
            let result: DeveloperInventory?
            if scan.level == .moab {
                let context = await tidy.actions.context(tidy.bollard(), scan.roots)
                guard !Task.isCancelled else { return }
                result = await NukeLevel.moabSurvey(context, folders: scan.folders, keeping: scan.keeping) {
                    value in
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        if !Task.isCancelled { progress = value }
                    }
                }
            } else if scan.level == .deep, let survey = tidy.survey {
                let context = await tidy.actions.context(tidy.bollard(), scan.roots)
                guard !Task.isCancelled else { return }
                result = await NukeLevel.deepSurvey(survey, in: context, keeping: scan.keeping)
            } else {
                result = nil
            }
            guard !Task.isCancelled else { return }
            if let survey = result?.survey ?? tidy.survey {
                let next = await CleanupPreview.build(
                    scan.level, survey: survey, policy: policy, roots: scan.roots, keeping: scan.keeping,
                    inventory: result)
                guard !Task.isCancelled else { return }
                inventory = result
                preview = next
                preparedScan = scan
            }
            preparing = false
        }
        .sheet(item: $reviewing) { TidyReview(request: $0) }
        .sheet(isPresented: $personal) { PersonalReview() }
        .sheet(isPresented: $verifying) {
            if let inventory {
                ProjectVerification(inventory: inventory, initial: verification) { proof in
                    let next = await CleanupPreview.build(
                        .moab, survey: inventory.survey, policy: tidy.policy,
                        roots: scan.roots, inventory: inventory, verification: proof)
                    guard self.inventory?.survey.date == inventory.survey.date, !Task.isCancelled else {
                        return
                    }
                    verification = proof
                    preview = next
                }
            }
        }
        .onChange(of: scan) { verifying = false }
    }

    private var button: String {
        if tidy.applying { return "Rechecking…" }
        if loading { return "Scanning…" }
        if requiresRefresh { return "Refresh preview" }
        guard let plan else { return "Scan my Mac" }
        if plan.findings.isEmpty { return "Scan again" }
        let count = plan.findings.count
        let amount = "\(count.formatted()) \(count == 1 ? "item" : "items")"
        return tidy.intensity == .sweep ? "Nuke \(amount)" : "Review \(amount)…"
    }

    private var hint: String {
        if tidy.policyProblem != nil { return "Resolve the settings error first." }
        if tidy.applying { return "Items that changed will stay in place." }
        if loading {
            if let progress = scanProgress {
                return "\(progress.completed) of \(progress.total) rules scanned"
            }
            return tidy.intensity == .moab
                ? "Local files only · GitHub verification is optional." : "Reading local metadata only."
        }
        if plan?.expired() == true { return "This preview is over four hours old." }
        if preview?.census.bollardProblem != nil { return "Bollard unavailable. Reconnect before cleaning." }
        if preview?.census.complete == false { return "Process check incomplete. All items stay put." }
        guard let plan else { return "Scanning leaves your files in place." }
        if plan.findings.isEmpty { return "Nothing was moved." }
        return tidy.intensity == .sweep
            ? "Moves to Trash immediately. Undo in Activity." : "Nothing moves until you confirm."
    }

    @ViewBuilder private func scanIssues(_ preview: CleanupPreview) -> some View {
        DisclosureGroup(isExpanded: $issuesExpanded) {
            VStack(alignment: .leading, spacing: 5) {
                if !preview.census.complete {
                    Text("MUTX couldn’t check every active process. Refresh before cleaning.")
                }
                if let problem = preview.census.bollardProblem {
                    Text(problem).textSelection(.enabled)
                    Text("Open Bollard, or turn off the connection in Settings → Monitoring. Then refresh.")
                }
                ForEach(preview.problems.indices, id: \.self) { i in
                    Text(preview.problems[i]).textSelection(.enabled)
                }
            }.foregroundStyle(Ink.muted).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 5)
        } label: {
            Label(
                preview.census.bollardProblem != nil
                    ? "Bollard couldn’t check active folders"
                    : preview.census.complete ? "Some folders were skipped" : "Activity scan incomplete",
                systemImage: "exclamationmark.triangle"
            ).foregroundStyle(Ink.warning)
        }.font(.system(size: 12))
    }

    private func contents(_ preview: CleanupPreview, _ plan: NukePlan) -> some View {
        let groups = preview.categories
        let overflow = groups.dropFirst(groups.count > 4 ? 3 : groups.count)
        let shown = showAll || overflow.isEmpty ? groups : Array(groups.prefix(3))
        return VStack(alignment: .leading, spacing: 0) {
            if preview.categories.isEmpty {
                HStack(spacing: 12) {
                    if plan.level == .moab {
                        Text("Protected, active and unverified files stay where they are.")
                    } else {
                        let next = plan.level == .sweep ? NukeLevel.deep : .moab
                        LevelGlyph(level: next).foregroundStyle(Ink.orange).accessibilityHidden(true)
                        Text(
                            next == .deep
                                ? "Deep also finds idle builds, dependencies and worktrees."
                                : "MOAB also looks for projects you can restore from GitHub.")
                        Spacer(minLength: 10)
                        Button("Try \(next.name)") { tidy.intensity = next }
                            .buttonStyle(.plain).foregroundStyle(Ink.orange).fontWeight(.medium)
                    }
                }
                .font(.system(size: 13)).foregroundStyle(Ink.muted)
                .padding(.horizontal, 4).frame(minHeight: 32)
            } else {
                HStack(spacing: 12) {
                    Text("Included").font(.system(size: 15, weight: .semibold)).tracking(-0.2)
                    if showAll && !overflow.isEmpty {
                        Button("Show less") { showAll = false }.buttonStyle(.plain).foregroundStyle(Ink.muted)
                    }
                    Spacer()
                }.padding(.bottom, 10).padding(.top, 6)
                Line()
                let total = plan.bytes
                ForEach(shown) { group in
                    Button {
                        reviewing = ReviewRequest(title: group.title, findings: group.items, nuke: plan)
                    } label: {
                        CleanupRow(group: group, total: total)
                    }.buttonStyle(.plain).disabled(tidy.applying || requiresRefresh)
                    Line()
                }
                if !overflow.isEmpty && !showAll {
                    let bytes = overflow.reduce(Int64.zero) { $0 &+ $1.bytes }
                    let remaining = overflow.reduce(0) { $0 + $1.items.count }
                    Button {
                        showAll = true
                    } label: {
                        HStack(spacing: 11) {
                            Image(systemName: "ellipsis").frame(width: 22)
                            Text("\(overflow.count) more categories").fontWeight(.medium)
                            Text("\(remaining.formatted()) items").font(.system(size: 12))
                            Spacer()
                            Text(Readout.size(bytes)).fontWeight(.semibold)
                            Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold))
                        }.monospacedDigit().foregroundStyle(Ink.muted).padding(.horizontal, 6)
                            .frame(height: 47).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityHint("Show all categories")
                    Line()
                }
                if total > 0 {
                    Text("Empty Trash to free space. Shared files may free less than shown.")
                        .font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.top, 11)
                }
            }
        }
    }

}

/// A shared icon vocabulary ties the overview to the same groups in review.
struct CleanupIcon: View {
    let name: String
    var size: CGFloat = 34
    var body: some View {
        Image(systemName: name)
            .font(.system(size: size * 0.46, weight: .medium))
            .foregroundStyle(Ink.orange)
            .frame(width: size, height: size)
            .background(Ink.selection.opacity(0.7), in: .rect(cornerRadius: size * 0.26))
            .accessibilityHidden(true)
    }
}

private struct CleanupRow: View {
    let group: CleanupPreview.Category
    let total: Int64
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 13) {
            Image(systemName: group.icon).font(.system(size: 15, weight: .medium))
                .foregroundStyle(hovered ? Ink.orange : Ink.muted).frame(width: 20)
                .accessibilityHidden(true)
            Text(group.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                .layoutPriority(1)
            Text("\(group.items.count.formatted()) \(group.items.count == 1 ? "item" : "items")")
                .font(.system(size: 12)).foregroundStyle(Ink.muted)
            Spacer(minLength: 10)
            if total > 0 {
                let fraction = Double(group.bytes) / Double(total)
                ShareBar(fraction: fraction, tint: Ink.accent.opacity(hovered ? 1 : 0.88))
                    .frame(width: 85)
                    .help(fraction.formatted(.percent.precision(.fractionLength(0...1))) + " of this cleanup")
                    .accessibilityHidden(true)
            }
            Text(Readout.size(group.bytes)).font(.system(size: 14, weight: .semibold))
                .foregroundStyle(group.bytes > 0 ? Color.primary : Ink.muted)
                .frame(width: 88, alignment: .trailing)
            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                .foregroundStyle(hovered ? Ink.orange : Ink.faint)
                .offset(x: hovered && !reduceMotion ? 2 : 0)
        }
        .monospacedDigit().padding(.horizontal, 6).frame(height: 47)
        .help(group.detail).accessibilityHint(group.detail)
        .contentShape(Rectangle())
        .background(hovered ? Color.primary.opacity(0.04) : .clear, in: .rect(cornerRadius: 9))
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovered)
        .accessibilityElement(children: .combine)
    }
}
