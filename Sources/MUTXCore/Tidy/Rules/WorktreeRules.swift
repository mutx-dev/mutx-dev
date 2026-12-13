import Darwin
import Foundation

extension TidyEngine {
    static var worktreeRules: [any TidyRule] {
        [
            PrunableWorktreesRule(), AgentWorktreeRule(.landed), AgentWorktreeRule(.abandoned),
            OrphanWorktreeFoldersRule(), GitTempObjectsRule(), WorktreeReportRule(),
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
func worktreeHolds(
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
    holds += record.holds.filter { $0.kind != .unpushed && $0.kind != .detached }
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
    if !record.measured || record.lastActivity == nil {
        holds.append(.init(.unmeasured, "Couldn’t measure all of it"))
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

/// Clean linked worktrees an agent harness made and nobody has touched since.
struct AgentWorktreeRule: TidyRule, TidyActionKinds {
    let actions: Set<TidyAction.Kind> = [.removeWorktree]
    enum Kind { case landed, abandoned }
    let kind: Kind
    var shared = WorktreeCensus.sharedTemporary

    init(_ kind: Kind) { self.kind = kind }

    var id: String { kind == .landed ? "landed-agent-worktrees" : "abandoned-agent-worktrees" }
    var title: String { kind == .landed ? "Landed agent worktrees" : "Abandoned agent worktrees" }
    var summary: String {
        kind == .landed
            ? "Clean agent worktrees whose changes are already in the default branch, including squash merges."
            : "Clean agent worktrees that never landed, idle for a week. Their commits stay on their branch in the repository."
    }
    let group = TidyGroup.worktrees
    let safety = TidySafety.recoverable
    var defaultHours: Int { kind == .landed ? 24 : 168 }

    func territory(in context: TidyContext) -> [URL] { MUTXCore.territory(context) }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        try await WorktreeCensus.survey(context, shared: shared).records.compactMap { record in
            guard refusal(record, context) == nil, let fingerprint = record.fingerprint else { return nil }
            return TidyFinding(
                rule: id, path: record.path.path, title: MUTXCore.title(record),
                detail: evidence(record, context),
                bytes: record.bytes, lastActivity: record.lastActivity, owner: record.harness.owner,
                action: TidyAction(.removeWorktree, [record.commonDir.path, record.head, record.stamp]),
                fingerprint: fingerprint)
        }
    }

    /// `arguments` are the common Git directory, then HEAD and the HEAD and index identities seen at discovery.
    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard let url = finding.url else { throw Failure("The finding has no path.") }
        try Fingerprint.verify(url, finding.fingerprint)
        let record = try await WorktreeCensus.record(at: url, context, shared: shared)
        guard finding.action.arguments.first == record.commonDir.path else {
            throw Failure("It belongs to a different repository now.")
        }
        guard finding.action.arguments.dropFirst() == [record.head, record.stamp] else {
            throw Failure("Its commit or index changed after MUTX found it.")
        }
        if let refusal = refusal(record, context) { throw Failure(refusal) }
        guard let then = finding.lastActivity, let now = record.lastActivity, now <= then else {
            throw Failure("It was used after MUTX found it.")
        }
    }

    /// Why `record` doesn't qualify, or nil when it does.
    func refusal(_ record: WorktreeRecord, _ context: TidyContext) -> String? {
        if record.harness == .human { return "A person made this worktree." }
        if let hold = worktreeHolds(record, context, shared: shared).first { return hold.text + "." }
        let quiet = context.now.timeIntervalSince(record.lastActivity ?? context.now)
        if quiet < TimeInterval(hours(record, context)) * 3600 { return "Used \(idle(quiet)) ago." }
        switch kind {
        case .landed:
            guard record.landed else {
                return record.base.map { "Its changes aren’t in \($0)." }
                    ?? "It has no default branch to land in."
            }
        case .abandoned:
            if record.landed { return "It already landed." }
        }
        return nil
    }

    /// Idle hours before `record` qualifies. In a temporary folder at most 48: macOS deletes files there that nobody
    /// touched for three days, so waiting longer leaves only a broken checkout. Its commits are in the repository.
    func hours(_ record: WorktreeRecord, _ context: TidyContext) -> Int {
        let hours = context.hours(for: self)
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
            kind == .landed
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
            guard refusal(orphan.path, orphan.measured, orphan.lastActivity, context) == nil,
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

/// Agent worktrees MUTX keeps, with their size and every reason, so held space is never a mystery. Each finding's
/// `action.arguments` are its reasons' stable ids (`WorktreeRecord.Hold.Kind`), strongest first, so a view can group
/// by them; `reasons(_:)` totals them.
struct WorktreeReportRule: TidyRule {
    var shared = WorktreeCensus.sharedTemporary
    let id = "worktree-report"
    let title = "Kept agent worktrees"
    let summary =
        "Agent worktrees with uncommitted or precious files, unpushed commits in a temporary repository, a paused Git operation, an active T3 thread, a lock or a process using them. Listed for their size only."
    let group = TidyGroup.worktrees
    let safety = TidySafety.irreplaceable
    let defaultHours = 0

    func territory(in context: TidyContext) -> [URL] { MUTXCore.territory(context) }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        try await WorktreeCensus.survey(context, shared: shared).records.compactMap { record in
            guard record.harness != .human, let fingerprint = record.fingerprint else { return nil }
            let holds = worktreeHolds(record, context, shared: shared)
            guard !holds.isEmpty else { return nil }
            var kinds = [String]()
            for hold in holds where !kinds.contains(hold.kind.rawValue) { kinds.append(hold.kind.rawValue) }
            let origin = record.harness.origin
            return TidyFinding(
                rule: id, path: record.path.path, title: MUTXCore.title(record),
                detail:
                    "Kept: \(holds.map(\.text).joined(separator: "; ")). \(origin.prefix(1).uppercased() + origin.dropFirst()).",
                bytes: record.bytes, lastActivity: record.lastActivity, owner: record.harness.owner,
                action: TidyAction(.report, kinds),
                fingerprint: fingerprint)
        }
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
