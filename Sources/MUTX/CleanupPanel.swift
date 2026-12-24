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
            level.includes(item.rule) || item.rule == "worktree-report"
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
            case "personal-media": (title, icon) = ("Music, movies and downloads", "film")
            case "personal-apps": (title, icon) = ("Large apps", "app")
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
                bytes: items.reduce(0) { $0 &+ $1.promised }, detail: detail)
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
        let roots: [URL]
        let keeping: [URL]
        let waiting: Bool
        let refresh: UInt64
    }

    @Environment(TidyModel.self) private var tidy
    @Environment(CleanupSession.self) private var session
    /// One MOAB-wide scan. Each level is a filter over it, so switching levels never scans again.
    @State private var previews = [NukeLevel: CleanupPreview]()
    private var preview: CleanupPreview? { previews[tidy.intensity] }
    /// A scan is running. The last results stay on screen, and can be acted on, until its own are ready.
    @State private var preparing = false
    /// Finished results that wait for an open confirmation, so it never changes under the pointer.
    @State private var next: [NukeLevel: CleanupPreview]?
    @State private var preparedScan: Scan?
    @State private var progress: SurveyProgress?
    /// Everything is in by default. People only ever take things out.
    @State private var excluded = Set<String>()
    @State private var expanded: String?
    @State private var confirming = false

    private var scan: Scan {
        Scan(
            revision: tidy.revision, roots: session.roots,
            keeping: session.pinnedFolders,
            waiting: tidy.applying, refresh: tidy.cleanupRefresh)
    }

    private var plan: NukePlan? {
        preparedScan == scan ? preview?.plan : nil
    }

    private var chosen: [TidyFinding] {
        plan?.findings.filter { !excluded.contains($0.id) } ?? []
    }

    /// Simulators, Docker data and Git's worktree records are deleted by their own tools, so Undo can't bring them back.
    private var permanent: Int {
        chosen.count { $0.action.kind == .command || $0.action.kind == .pruneWorktrees }
    }

    /// What can be rebuilt, downloaded or checked out again skips Trash, so its space comes back at once.
    private var deleting: Int {
        chosen.count { TidyEngine.removesForGood($0, policy: tidy.policy) }
    }

    private var confirmation: String {
        let personal = chosen.filter { $0.rule.hasPrefix("personal-") }.reduce(Int64(0)) { $0 &+ $1.promised }
        var lines = ["Anything in use or changed since the scan stays put."]
        if personal > 0 {
            lines.append(
                "This includes \(Readout.size(personal)) of your music, movies, renders, downloads and apps.")
        }
        if deleting > 0 {
            lines.append(
                "\(deleting.formatted()) \(deleting == 1 ? "item" : "items") you can rebuild, download or check out again \(deleting == 1 ? "is" : "are") deleted for good."
            )
        }
        if permanent > 0 {
            lines.append(
                "\(permanent.formatted()) \(permanent == 1 ? "item" : "items"), such as simulators and Docker data, can’t be put back."
            )
        }
        lines.append(
            permanent + deleting == 0 ? "Put things back from History." : "Everything else can, from History.")
        return lines.joined(separator: " ")
    }

    /// There is nothing to act on before the running scan ends.
    private var loading: Bool {
        guard let plan else { return true }
        return preparing && (requiresRefresh || plan.findings.isEmpty)
    }

    /// What the running scan has found for this level so far.
    private var found: Int64 {
        progress?.found.reduce(0) { tidy.intensity.includes($1.key) ? $0 &+ $1.value : $0 } ?? 0
    }

    private var requiresRefresh: Bool {
        preview?.census.complete == false || preview?.census.bollardProblem != nil || plan?.expired() == true
    }

    private var scanTitle: String {
        if tidy.applying { return "Cleaning up" }
        if let status = progress { return status.checking }
        return "Finding everything you can clear"
    }

    var body: some View {
        @Bindable var tidy = tidy
        let chosen = chosen
        let bytes = chosen.reduce(Int64.zero) { $0 &+ $1.promised }
        let rescan = requiresRefresh || plan?.findings.isEmpty != false
        VStack(alignment: .leading, spacing: 16) {
            NukeDial(
                level: $tidy.intensity, plan: plan, count: chosen.count, bytes: bytes,
                busy: loading || tidy.applying, progress: progress, found: found, status: scanTitle, hint: hint,
                button: button(chosen.count, bytes),
                disabled: loading || tidy.applying || (rescan && (tidy.busy || preparing))
                    || tidy.policyProblem != nil
                    || (!rescan && chosen.isEmpty),
                rescan: rescan,
                partial: preview.map {
                    !$0.census.complete || $0.census.bollardProblem != nil || !$0.problems.isEmpty
                } ?? false
            ) {
                guard let plan, !rescan, !plan.expired(), preview?.census.complete == true else {
                    tidy.refreshTab(); return
                }
                if plan.level == .sweep {
                    Task { await tidy.apply(chosen, nuke: plan) }
                } else {
                    confirming = true
                }
            }
            if let preview, let plan { contents(preview, plan) }
        }
        .confirmationDialog(
            "Nuke \(Readout.size(bytes))?", isPresented: $confirming, titleVisibility: .visible
        ) {
            Button("Nuke \(chosen.count.formatted()) items", role: .destructive) {
                guard let plan else { return }
                Task { await tidy.apply(chosen, nuke: plan) }
            }
        } message: {
            Text(confirmation)
        }
        .onChange(of: tidy.intensity) { expanded = nil }
        .onChange(of: confirming) {
            if !confirming, let next { show(next) }
        }
        // The panel is open, so someone is waiting for this scan.
        .task(id: scan, priority: .attended) {
            progress = nil
            preparedScan = nil
            previews = [:]
            next = nil
            excluded = []
            guard !scan.waiting, !tidy.applying else { preparing = false; return }
            preparing = true
            let policy = tidy.policy
            // Build every level's list at once, so switching levels never waits.
            func build(_ inventory: DeveloperInventory) async -> [NukeLevel: CleanupPreview] {
                await withTaskGroup(of: CleanupPreview.self) { group in
                    for level in NukeLevel.allCases {
                        group.addTask {
                            await CleanupPreview.build(
                                level, survey: inventory.survey, policy: policy, roots: scan.roots,
                                keeping: scan.keeping, inventory: inventory)
                        }
                    }
                    var all = [NukeLevel: CleanupPreview]()
                    for await preview in group { all[preview.plan.level] = preview }
                    return all
                }
            }
            let saved = await Task.detached(priority: .attended) { SavedCleanup.load() }.value
                .flatMap { $0.roots == scan.roots && $0.keeping == scan.keeping ? $0.inventory : nil }
            if let saved {
                let built = await build(saved)
                guard !Task.isCancelled else { return }
                show(built)
            }
            let context = await tidy.actions.context(tidy.bollard(), scan.roots)
            guard !Task.isCancelled else { return }
            let found = await NukeLevel.moab.survey(context, keeping: scan.keeping) { value in
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    if !Task.isCancelled { progress = value }
                }
            }
            guard !Task.isCancelled else { return }
            var result = found
            if let saved { result = found.with(found.survey.carrying(saved.survey)) }
            let built = await build(result)
            guard !Task.isCancelled else { return }
            show(built)
            preparing = false
            save(result)
            // Then correct the sizes to what deleting really frees: clones and hard links elsewhere keep their share.
            let measured = await TidyEngine.freeable(
                built[.moab]?.plan.findings ?? [], seconds: 20, budget: 120)
            guard !Task.isCancelled else { return }
            let corrected = result.with(result.survey.with(measured))
            let final = await build(corrected)
            guard !Task.isCancelled else { return }
            show(final)
            save(corrected)
        }
    }

    private func save(_ inventory: DeveloperInventory) {
        let record = SavedCleanup(roots: scan.roots, keeping: scan.keeping, inventory: inventory)
        Task.detached(priority: .unattended) { record.save() }
    }

    /// Puts `built` on screen. What the person took out stays out, and so does anything new in a category they
    /// took out completely.
    private func show(_ built: [NukeLevel: CleanupPreview]) {
        guard !confirming else { next = built; return }
        next = nil
        let off = (previews[.moab]?.categories ?? []).filter { group in
            group.items.allSatisfy { excluded.contains($0.id) }
        }.map(\.id)
        for group in built[.moab]?.categories ?? [] where off.contains(group.id) {
            excluded.formUnion(group.items.map(\.id))
        }
        previews = built
        preparedScan = scan
    }

    private func button(_ count: Int, _ bytes: Int64) -> String {
        if tidy.applying { return "Moving…" }
        if loading { return "Scanning…" }
        if requiresRefresh { return "Scan again" }
        guard let plan else { return "Scan my Mac" }
        if plan.findings.isEmpty { return "Scan again" }
        if count == 0 { return "Nothing selected" }
        return "Nuke \(bytes > 0 ? Readout.size(bytes) : "\(count.formatted()) items")"
    }

    private var hint: String {
        if tidy.policyProblem != nil { return "Resolve the settings error first." }
        if tidy.applying { return "Anything that changed stays in place." }
        if loading {
            if let progress { return "\(progress.completed) of \(progress.total) areas scanned" }
            return "Scanning moves nothing."
        }
        if preparing, let preview {
            return
                "As of \(preview.plan.created.formatted(date: .omitted, time: .shortened)). Checking for changes…"
        }
        if plan?.expired() == true { return "This scan is over four hours old." }
        if preview?.census.bollardProblem != nil {
            return "Bollard is unavailable. Reconnect, then scan again."
        }
        if preview?.census.complete == false { return "MUTX couldn’t check running apps. Scan again." }
        guard let plan else { return "Scanning moves nothing." }
        if plan.findings.isEmpty { return "Nothing to clear." }
        if permanent > 0 {
            return deleting > 0
                ? "Simulators, Docker data and what you can rebuild or download again are deleted. Everything else goes to the Trash."
                : "Simulators and Docker data are deleted. Everything else goes to the Trash."
        }
        if deleting > 0 {
            return
                "What you can rebuild or download again is deleted for good. Everything else goes to the Trash."
        }
        return "Everything goes to the Trash. Put it back from History."
    }

    private func contents(_ preview: CleanupPreview, _ plan: NukePlan) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if preview.categories.isEmpty {
                if plan.level != .moab {
                    let next = plan.level == .sweep ? NukeLevel.deep : .moab
                    HStack(spacing: 12) {
                        LevelGlyph(level: next).foregroundStyle(Ink.orange).accessibilityHidden(true)
                        Text(next.explanation)
                        Spacer(minLength: 10)
                        Button("Try \(next.name)") { tidy.intensity = next }
                            .buttonStyle(.plain).foregroundStyle(Ink.orange).fontWeight(.medium)
                    }
                    .font(.system(size: 13)).foregroundStyle(Ink.muted)
                    .padding(.horizontal, 4).frame(minHeight: 32)
                }
            } else {
                Line()
                ForEach(preview.categories) { group in
                    let ids = group.items.map(\.id)
                    let left = ids.filter { !excluded.contains($0) }.count
                    CleanupRow(
                        group: group, included: left, expanded: expanded == group.id,
                        toggle: {
                            if left == 0 { excluded.subtract(ids) } else { excluded.formUnion(ids) }
                        },
                        open: { expanded = expanded == group.id ? nil : group.id }
                    ).disabled(tidy.applying)
                    if expanded == group.id {
                        CleanupItems(
                            items: group.items, byFolder: group.id == "personal-media", excluded: $excluded
                        ).disabled(tidy.applying)
                    }
                    Line()
                }
            }
        }
    }
}

/// The largest items of one category, each with its own switch. Media files are listed by folder, so an album or a
/// season is one line.
private struct CleanupItems: View {
    private struct Row: Identifiable {
        let id: String
        let title: String
        let detail: String
        let bytes: Int64
        let ids: [String]
    }

    let items: [TidyFinding]
    let byFolder: Bool
    @Binding var excluded: Set<String>
    private let limit = 200

    private var rows: [Row] {
        guard byFolder else {
            return items.map {
                Row(
                    id: $0.id, title: $0.title, detail: $0.url?.shortPath ?? $0.detail, bytes: $0.promised,
                    ids: [$0.id])
            }
        }
        let folders = Dictionary(grouping: items) { $0.url?.deletingLastPathComponent().path ?? $0.id }
        return folders.map { path, files in
            let folder = URL(filePath: path)
            return Row(
                id: path,
                title: files.count == 1 ? files[0].title : "\(folder.lastPathComponent) · \(files.count) files",
                detail: files.count == 1 ? (files[0].url?.shortPath ?? path) : folder.shortPath,
                bytes: files.reduce(0) { $0 &+ $1.bytes }, ids: files.map(\.id))
        }.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
    }

    var body: some View {
        let rows = rows
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(rows.prefix(limit)) { row in
                Toggle(
                    isOn: Binding(
                        get: { row.ids.contains { !excluded.contains($0) } },
                        set: { on in
                            if on { excluded.subtract(row.ids) } else { excluded.formUnion(row.ids) }
                        })
                ) {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.title).font(.system(size: 13)).lineLimit(1)
                            Text(row.detail).font(.system(size: 11))
                                .foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 10)
                        Text(Readout.size(row.bytes)).font(.system(size: 12, weight: .medium)).monospacedDigit()
                    }
                }
                .toggleStyle(.checkbox).padding(.leading, 39).padding(.trailing, 30).frame(minHeight: 34)
            }
            if rows.count > limit {
                Text("\((rows.count - limit).formatted()) smaller items follow the category switch.")
                    .font(.system(size: 11)).foregroundStyle(Ink.muted).padding(.leading, 39).frame(
                        minHeight: 28)
            }
        }.padding(.bottom, 6)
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
    let included: Int
    let expanded: Bool
    let toggle: () -> Void
    let open: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 13) {
            Toggle(
                "Include \(group.title)",
                isOn: Binding(get: { included > 0 }, set: { _ in toggle() })
            ).labelsHidden().toggleStyle(.switch).controlSize(.mini)
            Button(action: open) {
                HStack(spacing: 13) {
                    Image(systemName: group.icon).font(.system(size: 15, weight: .medium))
                        .foregroundStyle(hovered ? Ink.orange : Ink.muted).frame(width: 20)
                        .accessibilityHidden(true)
                    Text(group.title).font(.system(size: 14, weight: .medium)).lineLimit(1).layoutPriority(1)
                    Text(
                        included == group.items.count
                            ? "\(group.items.count.formatted()) \(group.items.count == 1 ? "item" : "items")"
                            : "\(included.formatted()) of \(group.items.count.formatted())"
                    ).font(.system(size: 12)).foregroundStyle(Ink.muted)
                    Spacer(minLength: 10)
                    Text(Readout.size(group.bytes)).font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(included > 0 ? Color.primary : Ink.muted)
                        .frame(width: 88, alignment: .trailing)
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(hovered ? Ink.orange : Ink.faint).frame(width: 12)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(group.detail).accessibilityHint(group.detail)
        }
        .monospacedDigit().padding(.horizontal, 6).frame(height: 47)
        .background(hovered ? Color.primary.opacity(0.04) : .clear, in: .rect(cornerRadius: 9))
        .onHover { hovered = $0 }
    }
}
