import Darwin
import Foundation

extension TidyEngine {
    static var worktreeRules: [any TidyRule] {
        [
            PrunableWorktreesRule(), AgentWorktreeRule(.landed), AgentWorktreeRule(.abandoned),
            AgentWorktreeRule(.dot), OrphanWorktreeFoldersRule(), ProjectOrphanWorktreesRule(),
            GitTempObjectsRule(), WorktreeReportRule(),
        ]
    }
}

private func territory(_ context: TidyContext) -> [URL] {
    WorktreeCensus.harnessRoots(home: context.home).map(\.0) + localClaudeWorktrees(context.projectFolders)
}

/// `.claude/worktrees` folders of checkouts in the project folders, as deep as the census looks (three levels).
/// Directory listings only; a checkout's insides aren't searched.
func localClaudeWorktrees(_ folders: [URL]) -> [URL] {
    var found = [URL]()
    func visit(_ url: URL, _ level: Int) {
        let entries = Toolchain.list(url) { name, type in type == DT_DIR || name == ".git" }
        if entries.contains(where: { $0.name == ".git" }) {
            let local = url.appending(path: ".claude/worktrees", directoryHint: .isDirectory)
            if Toolchain.isDirectory(local) { found.append(local) }
            return
        }
        guard level < 3 else { return }
        for entry in entries where entry.isDirectory && !entry.name.hasPrefix(".") {
            visit(entry.url, level + 1)
        }
    }
    for folder in folders { visit(StorageLocation.physical(folder.resolvingSymlinksInPath()), 0) }
    return found
}

/// "5 hours" or "3 days".
func idle(_ seconds: TimeInterval) -> String {
    let hours = max(0, Int(seconds / 3600))
    if hours < 48 { return hours == 1 ? "1 hour" : "\(hours) hours" }
    return "\(hours / 24) days"
}

private func title(_ record: WorktreeRecord) -> String {
    "\(record.name) in \(record.repository)"
}

/// Everything that keeps `record`, strongest first: a process or protection, what the checkout itself holds (see
/// `WorktreeRecord.holds`), then where it lives and whether MUTX could measure it.
package func worktreeHolds(
    _ record: WorktreeRecord, _ context: TidyContext, shared: URL = WorktreeCensus.sharedTemporary
) -> [WorktreeRecord.Hold] {
    var holds = [WorktreeRecord.Hold]()
    if let holder = context.liveness.holder(of: record.path) {
        holds.append(
            .init(
                .inUse,
                holder.pid == 0 ? "Process census incomplete" : "In use by \(holder.name) (\(holder.pid))"))
    } else if let blocker = context.blocker(for: record.path) {
        holds.append(.init(.protected, blocker == "It’s protected." ? "Protected" : String(blocker.dropLast())))
    }
    // Removal keeps a branch's commits in the repository, and the executor pins a detached HEAD under refs/mutx/
    // first, so neither loses anything while the repository is durable. In a temporary folder the volatile hold
    // below keeps them.
    holds += record.holds.filter(\.kind.keeps)
    if let place = volatileLocation(record.path, context, shared: shared) {
        if record.dirty {
            holds.append(.init(.volatile, "In \(place): uncommitted work is lost when macOS clears it"))
        } else if record.unpushed > 0 && !record.landed
            && volatileLocation(record.commonDir, context, shared: shared) != nil
        {
            holds.append(
                .init(
                    .volatile, "In \(place) with its repository: unpushed commits are lost when macOS clears it"
                ))
        }
    }
    if WorktreeCensus.synced(record.path, home: context.home)
        || WorktreeCensus.synced(record.commonDir, home: context.home)
    {
        holds.append(.init(.synced, "In an iCloud folder"))
    }
    if (record.sized && !record.measured) || record.lastActivity == nil {
        holds.append(.init(.unmeasured, "Couldn’t measure all of it"))
    }
    if record.harness == .human {
        let reason =
            record.branch == nil ? "Detached HEAD with no verified agent owner" : "No verified agent owner"
        holds.append(.init(.unattributed, reason))
    } else if holds.isEmpty, let last = record.lastActivity {
        var rule = AgentWorktreeRule(record.harness == .dot ? .dot : record.landed ? .landed : .abandoned)
        rule.shared = shared
        let quiet = context.now.timeIntervalSince(last)
        let hours = rule.hours(record, context)
        if context.policy.mode(for: rule) == .off {
            holds.append(.init(.ruleOff, "\(rule.title) is off"))
        } else if quiet < TimeInterval(hours) * 3600 {
            holds.append(
                .init(.recent, "Idle for \(idle(quiet)) of the required \(idle(TimeInterval(hours) * 3600))"))
        } else if TidyExecutor.young(record.path, now: context.now) {
            holds.append(.init(.recent, "Created less than an hour ago"))
        }
    }
    return holds
}

/// The temporary folder `url` is in, named for people, or nil. macOS empties `/private/tmp` and `$TMPDIR` at startup,
/// and deletes files in `/private/tmp` that nobody read or changed for three days (see docs/tidy.md, Coverage).
func volatileLocation(_ url: URL, _ context: TidyContext, shared: URL) -> String? {
    let path = StorageLocation.physical(url).path
    if CoverageReport.contains(StorageLocation.physical(shared).path, path) { return "/private/tmp" }
    if CoverageReport.contains(StorageLocation.physical(context.temporary).path, path) {
        return "the temporary folder ($TMPDIR)"
    }
    return nil
}

/// Which default branch landing was checked against, and how old the remote-tracking copy is. MUTX never fetches.
private func checked(_ record: WorktreeRecord, _ context: TidyContext) -> String {
    guard let base = record.base else { return "no default branch" }
    guard base.hasPrefix("origin/") else { return base }
    guard let fetched = record.fetched else { return "\(base), last fetch unknown" }
    return "\(base), fetched \(idle(context.now.timeIntervalSince(fetched))) ago"
}

/// Git still lists worktrees whose folders are gone, typically `/private/tmp` checkouts after a restart.
/// Entries on a volume that isn't mounted are never listed, and a finding names the exact admin entries
/// (`arguments[1...]`) so revalidation refuses if the set Git would prune changed.
struct PrunableWorktreesRule: TidyRule, TidyActionKinds {
    let actions: Set<TidyAction.Kind> = [.pruneWorktrees]
    var shared = WorktreeCensus.sharedTemporary
    let id = "prunable-worktrees"
    let title = "Missing worktrees"
    let summary =
        "Git entries for linked worktrees whose folders no longer exist. Pruning removes only Git’s records."
    let group = TidyGroup.worktrees
    let safety = TidySafety.regenerable
    let defaultHours = 0

    func territory(in context: TidyContext) -> [URL] { [] }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        try await WorktreeCensus.survey(context, shared: shared).prunable.compactMap { set in
            guard !WorktreeCensus.synced(set.commonDir, home: context.home),
                context.blocker(for: set.commonDir) == nil, let fingerprint = set.fingerprint
            else { return nil }
            let count = set.paths.count
            let noun = count == 1 ? "worktree" : "worktrees"
            return TidyFinding(
                rule: id, path: set.commonDir.appending(path: "worktrees").path,
                title: "\(count) missing \(noun) of \(set.mainCheckout.lastPathComponent)",
                detail:
                    "Git lists \(count) \(noun) whose folder is gone, such as \(set.paths[0]); pruning removes only Git’s records.",
                bytes: 0, lastActivity: nil, owner: "Git",
                action: TidyAction(.pruneWorktrees, [set.commonDir.path] + set.ids),
                fingerprint: fingerprint)
        }
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard let admin = finding.url, let path = finding.action.arguments.first else {
            throw Failure("The finding has no repository.")
        }
        let common = URL(filePath: path, directoryHint: .isDirectory)
        try Fingerprint.verify(admin, finding.fingerprint)
        if let blocker = context.blocker(for: common) { throw Failure(blocker) }
        let repo = try await WorktreeCensus.load(common)
        guard let set = WorktreeCensus.prunable(repo) else {
            throw Failure("Git no longer lists missing worktrees here.")
        }
        guard set.ids == Array(finding.action.arguments.dropFirst()) else {
            throw Failure("Different worktrees are missing now.")
        }
    }
}

private func linkedFinding(_ record: WorktreeRecord, rule: String, detail: String) -> TidyFinding? {
    guard let fingerprint = record.fingerprint else { return nil }
    var finding = TidyFinding(
        rule: rule, path: record.path.path, title: title(record), detail: detail, bytes: record.bytes,
        lastActivity: record.lastActivity, owner: record.harness.owner,
        action: TidyAction(.removeWorktree, [record.commonDir.path, record.head, record.stamp]),
        fingerprint: fingerprint)
    finding.rebuilds = IgnoredFiles.onlyOutputs(record.rebuildable, in: record.path)
    return finding
}

/// Reinspect only the chosen worktree, outside the survey cache. The action binds its common Git directory,
/// commit and the identities of HEAD and the index.
private func revalidatedWorktree(_ finding: TidyFinding, _ context: TidyContext, shared: URL) async throws
    -> WorktreeRecord
{
    guard let url = finding.url, finding.action.kind == .removeWorktree else {
        throw Failure("The worktree finding is incomplete.")
    }
    try Fingerprint.verify(url, finding.fingerprint)
    let record = try await WorktreeCensus.record(at: url, context, shared: shared)
    guard finding.action.arguments.first == record.commonDir.path else {
        throw Failure("It belongs to a different repository now.")
    }
    guard finding.action.arguments.dropFirst() == [record.head, record.stamp] else {
        throw Failure("Its commit or index changed after MUTX found it.")
    }
    guard let then = finding.lastActivity, let now = record.lastActivity, now <= then else {
        throw Failure("It was used after MUTX found it.")
    }
    return record
}

/// Clean linked worktrees an agent harness made and nobody has touched since.
struct AgentWorktreeRule: TidyRule, TidyActionKinds {
    let actions: Set<TidyAction.Kind> = [.removeWorktree]
    enum Kind { case landed, abandoned, dot }
    let kind: Kind
    var shared = WorktreeCensus.sharedTemporary

    init(_ kind: Kind) { self.kind = kind }

    var id: String {
        switch kind {
        case .landed: "landed-agent-worktrees"
        case .abandoned: "abandoned-agent-worktrees"
        case .dot: "dot-worktrees"
        }
    }
    var title: String {
        switch kind {
        case .landed: "Landed agent worktrees"
        case .abandoned: "Abandoned agent worktrees"
        case .dot: "Dot worktrees"
        }
    }
    var summary: String {
        switch kind {
        case .landed:
            "Clean agent worktrees whose changes are already in the default branch, including squash merges."
        case .abandoned:
            "Clean agent worktrees that never landed, idle for a week. Their commits stay on their branch in the repository."
        case .dot:
            "Clean linked worktrees with Dot folder and branch names in your project folders. Always reviewed after the landed or abandoned idle period."
        }
    }
    let group = TidyGroup.worktrees
    var safety: TidySafety { kind == .dot ? .irreplaceable : .recoverable }
    var defaultHours: Int { kind == .abandoned ? 168 : 24 }

    func territory(in context: TidyContext) -> [URL] {
        kind == .dot ? WorktreeCensus.dotTerritory(context) : MUTXCore.territory(context)
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        try await WorktreeCensus.survey(context, shared: shared).records.compactMap { record in
            guard refusal(record, context) == nil else { return nil }
            return linkedFinding(record, rule: id, detail: evidence(record, context))
        }
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        let record = try await revalidatedWorktree(finding, context, shared: shared)
        if let refusal = refusal(record, context) { throw Failure(refusal) }
    }

    /// Why `record` doesn't qualify, or nil when it does.
    func refusal(_ record: WorktreeRecord, _ context: TidyContext) -> String? {
        guard record.harness != .human else { return "MUTX couldn’t verify an agent owner." }
        guard (kind == .dot) == (record.harness == .dot) else {
            return "It belongs to a different worktree rule."
        }
        switch kind {
        case .landed:
            guard record.landed else {
                return record.base.map { "Its changes aren’t in \($0)." }
                    ?? "It has no default branch to land in."
            }
        case .abandoned:
            if record.landed { return "It already landed." }
        case .dot:
            guard WorktreeCensus.inProjects(record.path, context) else {
                return "It’s outside your project folders."
            }
        }
        if let hold = worktreeHolds(record, context, shared: shared).first { return hold.text + "." }
        return nil
    }

    /// Idle hours before `record` qualifies. In a temporary folder at most 48: macOS deletes files there that nobody
    /// touched for three days, so waiting longer leaves only a broken checkout. Its commits are in the repository.
    func hours(_ record: WorktreeRecord, _ context: TidyContext) -> Int {
        let hours = context.hours(for: self)
        if kind == .dot {
            return max(hours, context.hours(for: AgentWorktreeRule(record.landed ? .landed : .abandoned)))
        }
        return volatileLocation(record.path, context, shared: shared) == nil ? hours : min(hours, 48)
    }

    private func evidence(_ record: WorktreeRecord, _ context: TidyContext) -> String {
        let quiet = idle(context.now.timeIntervalSince(record.lastActivity ?? context.now))
        let kept =
            record.unpushed == 0
            ? "every commit is on a remote"
            : record.branch.map {
                let branch = $0.hasPrefix("refs/heads/") ? String($0.dropFirst(11)) : $0
                return record.unpushed == 1
                    ? "1 unpushed commit stays on \(branch)"
                    : "\(record.unpushed) unpushed commits stay on \(branch)"
            }
                ?? "MUTX pins its commits under refs/mutx/"
        let state =
            record.landed
            ? "landed in \(checked(record, context))" : "\(kept), not in \(checked(record, context))"
        let gone = record.upstreamGone ? ", upstream branch gone" : ""
        var parts = ["Clean, \(state)\(gone), idle \(quiet), \(record.harness.origin)"]
        if case .settled(let title, let since, let archived)? = record.t3 {
            let when = since.map { " \(idle(context.now.timeIntervalSince($0))) ago" } ?? ""
            parts.append("T3 thread ‘\(title)’ \(archived ? "archived" : "settled")\(when)")
        }
        if !record.rebuildable.isEmpty {
            parts.append("also deletes rebuildable \(WorktreeCensus.listed(record.rebuildable))")
        }
        return parts.joined(separator: "; ") + "."
    }
}

/// The ordinary survey and MOAB use different rules to present the same census.
private func incompleteSurvey(_ survey: WorktreeSurvey, rule: String) -> TidyFinding? {
    guard survey.skipped > 0 else { return nil }
    let areas = survey.skipped == 1 ? "1 checkout or repository" : "\(survey.skipped) checkouts or repositories"
    return TidyFinding(
        rule: rule, path: nil, title: "Incomplete worktree survey",
        detail: "MUTX couldn’t inspect \(areas).", bytes: 0, lastActivity: nil, owner: "Git",
        action: TidyAction(.report, [WorktreeRecord.Hold.Kind.unmeasured.rawValue]), fingerprint: "")
}

/// Only MOAB asks about ordinary linked checkouts. Git's two-way registration and a durable common
/// repository provide the recovery path, even when no agent can be attributed to a checkout.
struct DeveloperWorktreeRule: TidyRule, TidyActionKinds {
    var shared = WorktreeCensus.sharedTemporary
    let id = "developer-worktrees"
    let title = "Linked developer worktrees"
    let summary = "Clean, idle linked worktrees in your project folders. Commits stay in the local repository."
    let actions: Set<TidyAction.Kind> = [.removeWorktree, .report]
    let group = TidyGroup.worktrees
    let safety = TidySafety.irreplaceable
    let defaultHours = 1

    func territory(in context: TidyContext) -> [URL] {
        context.projectFolders.compactMap { root in
            let folder = StorageLocation.physical(root.standardizedFileURL)
            guard folder.isFileURL, folder.path != "/", folder.path != context.home.path,
                !folder.path.utf8.contains(0), Toolchain.physical(folder)?.path == folder.path
            else { return nil }
            return folder
        }
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        let roots = territory(in: context).map(\.path)
        guard !roots.isEmpty, context.policy.mode(for: self) != .off else { return [] }
        let census = try await WorktreeCensus.survey(context, shared: shared)
        var findings: [TidyFinding] = try census.records.compactMap { record in
            try Task.checkCancellation()
            guard refusal(record, in: roots, context) == nil, let last = record.lastActivity else { return nil }
            let kept =
                record.branch.map { "Branch \($0) stays in the local repository." }
                ?? "MUTX pins the detached commit in the local repository."
            var detail = "Clean linked worktree, idle \(idle(context.now.timeIntervalSince(last))). \(kept)"
            if !record.rebuildable.isEmpty {
                detail += " Includes rebuildable \(WorktreeCensus.listed(record.rebuildable))."
            }
            return linkedFinding(record, rule: id, detail: detail)
        }
        if let warning = incompleteSurvey(census, rule: id) { findings.append(warning) }
        return findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        let roots = territory(in: context).map(\.path)
        guard finding.rule == id, context.policy.mode(for: self) != .off, let path = finding.path,
            roots.contains(where: { CoverageReport.contains($0, path) })
        else { throw Failure("This worktree is no longer in scope.") }
        let record = try await revalidatedWorktree(finding, context, shared: shared)
        if let reason = refusal(record, in: roots, context) { throw Failure(reason) }
    }

    private func refusal(_ record: WorktreeRecord, in roots: [String], _ context: TidyContext) -> String? {
        for folder in [record.path, record.commonDir] {
            guard roots.contains(where: { CoverageReport.contains($0, folder.path) }) else {
                return "The worktree or its repository is outside your project folders."
            }
            guard volatileLocation(folder, context, shared: shared) == nil else {
                return "The worktree or its repository is in a temporary folder."
            }
        }
        if let hold = worktreeHolds(record, context, shared: shared).first(where: { $0.kind != .unattributed })
        {
            return hold.text + "."
        }
        guard let last = record.lastActivity,
            context.now.timeIntervalSince(last) >= Double(max(1, context.hours(for: self))) * 3600,
            !TidyExecutor.young(record.path, now: context.now)
        else { return "The worktree was used recently." }
        guard !CoverageReport.contains(record.path.path, record.mainCheckout.path),
            !CoverageReport.contains(record.path.path, record.commonDir.path),
            !CoverageReport.contains(record.commonDir.path, record.path.path),
            !record.stamp.split(separator: ",").contains("-"),
            WorktreeCensus.commonDirectory(ofCheckout: record.path)?.path == record.commonDir.path,
            let admin = TidyExecutor.admin(of: record.path, common: record.commonDir)
        else { return "MUTX couldn’t verify the linked worktree’s Git records." }
        if let reason = context.blocker(for: admin) { return reason }
        guard (try? TreeStats.forRemoval(admin)) != nil else {
            return "The worktree’s Git records are protected or unreadable."
        }
        return nil
    }
}

/// Harness folders whose `.git` file points at a Git directory that no longer exists. Git can't say whether
/// they hold unique work, so they are irreplaceable: listed for review and moved to the Trash, never automatic.
struct OrphanWorktreeFoldersRule: TidyRule {
    var shared = WorktreeCensus.sharedTemporary
    let id = "orphan-worktree-folders"
    let title = "Orphaned worktree folders"
    let summary = "Agent worktree folders whose Git link is broken. Review their files before removing them."
    let group = TidyGroup.worktrees
    let safety = TidySafety.irreplaceable
    let defaultHours = 72

    func territory(in context: TidyContext) -> [URL] { MUTXCore.territory(context) }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        try await WorktreeCensus.survey(context, shared: shared).orphans.compactMap { orphan in
            guard !orphan.kept, refusal(orphan.path, orphan.measured, orphan.lastActivity, context) == nil,
                let fingerprint = orphan.fingerprint
            else { return nil }
            let quiet = idle(context.now.timeIntervalSince(orphan.lastActivity ?? context.now))
            return TidyFinding(
                rule: id, path: orphan.path.path, title: orphan.path.lastPathComponent,
                detail:
                    "Its Git link points to \(orphan.gitdir), which no longer exists, so Git can’t vouch for its files; idle \(quiet), \(orphan.harness.origin). If you moved the repository, run git worktree repair in it instead.",
                bytes: orphan.bytes, lastActivity: orphan.lastActivity, owner: orphan.harness.owner,
                action: .trash,
                fingerprint: fingerprint)
        }
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard let url = finding.url else { throw Failure("The finding has no path.") }
        try Fingerprint.verify(url, finding.fingerprint)
        let stats = TreeStats.measure(url, deadline: Date().addingTimeInterval(30))
        guard !stats.kept else { throw Failure("Something inside it is protected.") }
        if let refusal = refusal(url, stats.complete, stats.newest, context) { throw Failure(refusal) }
        guard let then = finding.lastActivity, let now = stats.newest, now <= then else {
            throw Failure("It was used after MUTX found it.")
        }
    }

    private func refusal(_ url: URL, _ measured: Bool, _ last: Date?, _ context: TidyContext) -> String? {
        guard WorktreeCensus.deadLink(url) != nil else { return "Its Git link works again." }
        let harness = WorktreeCensus.harness(
            of: url, home: context.home, temporaries: [], t3: T3State.roots(home: context.home))
        guard ![.human, .tmp].contains(harness) else { return "No agent harness owns this folder." }
        guard measured, let last else { return "MUTX couldn’t measure all of it." }
        if WorktreeCensus.synced(url, home: context.home) { return "It’s in an iCloud folder." }
        let quiet = context.now.timeIntervalSince(last)
        if quiet < TimeInterval(context.hours(for: self)) * 3600 { return "It was used \(idle(quiet)) ago." }
        return context.blocker(for: url)
    }
}

/// Checkouts in the chosen project folders or temporary folders whose `.git` file points at a Git directory that no
/// longer exists, typically worktrees whose records were pruned or whose repository was deleted. Nobody can say
/// whether they hold unique work, so they wait a week and always need review.
struct ProjectOrphanWorktreesRule: TidyRule {
    var shared = WorktreeCensus.sharedTemporary
    let id = "project-orphan-worktrees"
    let title = "Orphaned project worktrees"
    let summary =
        "Worktree folders in your project or temporary folders whose Git link is broken. Review their files before removing them."
    let group = TidyGroup.worktrees
    let safety = TidySafety.irreplaceable
    let defaultHours = 168

    /// Only the broken checkouts themselves, so Coverage never counts a whole project folder as explained.
    func territory(in context: TidyContext) -> [URL] {
        let roots =
            context.projectFolders.map { StorageLocation.physical($0.resolvingSymlinksInPath()) }
            + WorktreeCensus.temporaries(context, shared)
        var seen = Set<String>()
        return roots.flatMap { WorktreeCensus.checkouts(under: $0, depth: 3) }.filter {
            seen.insert($0.path).inserted && WorktreeCensus.deadLink($0) != nil
        }
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        try await WorktreeCensus.survey(context, shared: shared).orphans.compactMap { orphan in
            guard !orphan.kept, refusal(orphan.path, orphan.measured, orphan.lastActivity, context) == nil,
                let fingerprint = orphan.fingerprint
            else { return nil }
            let quiet = idle(context.now.timeIntervalSince(orphan.lastActivity ?? context.now))
            let place = orphan.harness == .tmp ? "in a temporary folder" : "in your project folders"
            return TidyFinding(
                rule: id, path: orphan.path.path, title: orphan.path.lastPathComponent,
                detail:
                    "Its Git link points to \(orphan.gitdir), which no longer exists, so Git can’t vouch for its files; idle \(quiet), \(place). Anything uncommitted in it exists nowhere else. If you moved the repository, run git worktree repair in it instead.",
                bytes: orphan.bytes, lastActivity: orphan.lastActivity, owner: nil,
                action: .trash,
                fingerprint: fingerprint)
        }
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let url = finding.url else { throw Failure("The finding has no path.") }
        try Fingerprint.verify(url, finding.fingerprint)
        let stats = TreeStats.measure(url, deadline: Date().addingTimeInterval(30))
        guard !stats.kept else { throw Failure("Something inside it is protected.") }
        if let refusal = refusal(url, stats.complete, stats.newest, context) { throw Failure(refusal) }
        guard let then = finding.lastActivity, let now = stats.newest, now <= then else {
            throw Failure("It was used after MUTX found it.")
        }
    }

    private func refusal(_ url: URL, _ measured: Bool, _ last: Date?, _ context: TidyContext) -> String? {
        guard WorktreeCensus.deadLink(url) != nil else { return "Its Git link works again." }
        // A chosen folder can itself sit in temporary storage, so exclude it before looking at the location.
        let chosen = context.projectFolders.map { StorageLocation.physical($0.resolvingSymlinksInPath()).path }
        guard !chosen.contains(url.path) else { return "It’s one of your project folders." }
        let harness = WorktreeCensus.harness(
            of: url, home: context.home, temporaries: WorktreeCensus.temporaries(context, shared),
            t3: T3State.roots(home: context.home))
        switch harness {
        case .tmp: break
        case .human:
            guard WorktreeCensus.inProjects(url, context) else { return "It’s outside your project folders." }
        default: return "An agent harness owns this folder."
        }
        guard measured, let last else { return "MUTX couldn’t measure all of it." }
        if WorktreeCensus.synced(url, home: context.home) { return "It’s in an iCloud folder." }
        let quiet = context.now.timeIntervalSince(last)
        if quiet < TimeInterval(context.hours(for: self)) * 3600 { return "It was used \(idle(quiet)) ago." }
        return context.blocker(for: url)
    }
}

/// Linked worktrees MUTX keeps, with their size and reasons. Each finding's
/// `action.arguments` are its reasons' stable ids (`WorktreeRecord.Hold.Kind`), strongest first, so a view can group
/// by them; `reasons(_:)` totals them.
struct WorktreeReportRule: TidyRule {
    var shared = WorktreeCensus.sharedTemporary
    let id = "worktree-report"
    let title = "Kept worktrees"
    let summary =
        "Linked worktrees that are recent, in use, protected or contain work to keep, and project worktrees without a verified agent owner. Listed for inspection only."
    let group = TidyGroup.worktrees
    let safety = TidySafety.irreplaceable
    let defaultHours = 0

    func territory(in context: TidyContext) -> [URL] { MUTXCore.territory(context) }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        let survey = try await WorktreeCensus.survey(context, shared: shared)
        var findings: [TidyFinding] = survey.records.compactMap { record in
            guard record.harness != .human || WorktreeCensus.inProjects(record.path, context),
                let fingerprint = record.fingerprint
            else { return nil }
            let holds = worktreeHolds(record, context, shared: shared)
            guard !holds.isEmpty else { return nil }
            var kinds = [String]()
            for hold in holds where !kinds.contains(hold.kind.rawValue) { kinds.append(hold.kind.rawValue) }
            let origin = record.harness.origin
            let source =
                record.harness == .human ? "" : " \(origin.prefix(1).uppercased() + origin.dropFirst())."
            let size = record.sized ? "" : " Size not measured."
            return TidyFinding(
                rule: id, path: record.path.path, title: MUTXCore.title(record),
                detail: "Kept: \(holds.map(\.text).joined(separator: "; ")).\(source)\(size)",
                bytes: record.bytes, lastActivity: record.lastActivity, owner: record.harness.owner,
                action: TidyAction(.report, kinds),
                fingerprint: fingerprint)
        }
        if let warning = incompleteSurvey(survey, rule: id) { findings.append(warning) }
        return findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        throw Failure("MUTX only reports kept worktrees; it never acts on them.")
    }

    /// Why worktrees are kept, most bytes first: each reason id, how many kept worktrees carry it and their bytes.
    /// A worktree with several reasons counts toward each.
    package static func reasons(_ findings: [TidyFinding]) -> [(reason: String, count: Int, bytes: Int64)] {
        var totals = [String: (count: Int, bytes: Int64)]()
        for finding in findings where finding.rule == "worktree-report" {
            for reason in finding.action.arguments {
                totals[reason, default: (0, 0)].count += 1
                totals[reason, default: (0, 0)].bytes &+= finding.bytes
            }
        }
        return totals.map { (reason: $0.key, count: $0.value.count, bytes: $0.value.bytes) }
            .sorted { ($0.bytes, $1.reason) > ($1.bytes, $0.reason) }
    }
}
