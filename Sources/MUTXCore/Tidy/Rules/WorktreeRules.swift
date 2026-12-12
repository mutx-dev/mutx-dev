import Foundation

extension TidyEngine {
    static var worktreeRules: [any TidyRule] {
        [
            PrunableWorktreesRule(), AgentWorktreeRule(.landed), AgentWorktreeRule(.abandoned),
            OrphanWorktreeFoldersRule(), WorktreeReportRule(),
        ]
    }
}

private func territory(_ context: TidyContext) -> [URL] {
    WorktreeCensus.harnessRoots(home: context.home).map(\.0)
}

private func idle(_ seconds: TimeInterval) -> String {
    let hours = max(0, Int(seconds / 3600))
    if hours < 48 { return hours == 1 ? "1 hour" : "\(hours) hours" }
    return "\(hours / 24) days"
}

private func listed(_ paths: [String]) -> String {
    paths.count <= 3 ? paths.joined(separator: ", ") : paths.prefix(3).joined(separator: ", ") + " and more"
}

private func title(_ record: WorktreeRecord) -> String {
    "\(record.name) in \(record.repository)"
}

/// Git still lists worktrees whose folders are gone, typically `/private/tmp` checkouts after a restart.
/// Entries on a volume that isn't mounted are never listed, and a finding names the exact admin entries
/// (`arguments[1...]`) so revalidation refuses if the set Git would prune changed.
struct PrunableWorktreesRule: TidyRule {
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
struct AgentWorktreeRule: TidyRule {
    enum Kind { case landed, abandoned }
    let kind: Kind
    var shared = WorktreeCensus.sharedTemporary

    init(_ kind: Kind) { self.kind = kind }

    var id: String { kind == .landed ? "landed-agent-worktrees" : "abandoned-agent-worktrees" }
    var title: String { kind == .landed ? "Landed agent worktrees" : "Abandoned agent worktrees" }
    var summary: String {
        kind == .landed
            ? "Clean agent worktrees whose changes are already in the default branch, including squash merges."
            : "Clean agent worktrees whose commits are all on a remote but never landed, idle for two weeks."
    }
    let group = TidyGroup.worktrees
    let safety = TidySafety.recoverable
    var defaultHours: Int { kind == .landed ? 72 : 336 }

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
        if record.locked { return "It’s locked." }
        if record.dirty { return "It has uncommitted or untracked files." }
        if !record.unrebuildable.isEmpty {
            return "Removing it would delete ignored files MUTX can’t rebuild: \(listed(record.unrebuildable))."
        }
        guard record.measured, let last = record.lastActivity else { return "MUTX couldn’t measure all of it." }
        if WorktreeCensus.synced(record.path, home: context.home)
            || WorktreeCensus.synced(record.commonDir, home: context.home)
        {
            return "It’s in an iCloud folder."
        }
        let quiet = context.now.timeIntervalSince(last)
        if quiet < TimeInterval(context.hours(for: self)) * 3600 { return "It was used \(idle(quiet)) ago." }
        switch kind {
        case .landed:
            guard record.landed else {
                return record.base.map { "Its changes aren’t in \($0)." }
                    ?? "It has no default branch to land in."
            }
        case .abandoned:
            if record.landed { return "It already landed." }
            if record.unpushed > 0 { return "It has \(record.unpushed) commits that aren’t on any remote." }
        }
        return context.blocker(for: record.path)
    }

    private func evidence(_ record: WorktreeRecord, _ context: TidyContext) -> String {
        let quiet = idle(context.now.timeIntervalSince(record.lastActivity ?? context.now))
        let state =
            kind == .landed
            ? "landed in \(record.base ?? "the default branch")"
            : "every commit is on a remote, not in \(record.base ?? "a default branch")"
        let gone = record.upstreamGone ? ", its upstream branch is gone" : ""
        return "Clean, \(state)\(gone), idle \(quiet), \(record.harness.origin)."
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
        let harness = WorktreeCensus.harness(of: url, home: context.home, temporaries: [])
        guard ![.human, .tmp].contains(harness) else { return "No agent harness owns this folder." }
        guard measured, let last else { return "MUTX couldn’t measure all of it." }
        if WorktreeCensus.synced(url, home: context.home) { return "It’s in an iCloud folder." }
        let quiet = context.now.timeIntervalSince(last)
        if quiet < TimeInterval(context.hours(for: self)) * 3600 { return "It was used \(idle(quiet)) ago." }
        return context.blocker(for: url)
    }
}

/// Agent worktrees MUTX keeps, with their size and the reason, so held space is never a mystery. Worktrees in use
/// or protected are listed too, with that as the reason.
struct WorktreeReportRule: TidyRule {
    var shared = WorktreeCensus.sharedTemporary
    let id = "worktree-report"
    let title = "Kept agent worktrees"
    let summary =
        "Agent worktrees with uncommitted files, unpushed commits, a lock or a process using them. Listed for their size only."
    let group = TidyGroup.worktrees
    let safety = TidySafety.irreplaceable
    let defaultHours = 0

    func territory(in context: TidyContext) -> [URL] { MUTXCore.territory(context) }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        try await WorktreeCensus.survey(context, shared: shared).records.compactMap { record in
            guard record.harness != .human, let fingerprint = record.fingerprint else { return nil }
            var reasons = [String]()
            if let blocker = context.blocker(for: record.path) {
                reasons.append(blocker.prefix(1).lowercased() + blocker.dropFirst().dropLast())
            }
            if record.locked {
                reasons.append(record.lockReason.map { "it’s locked (\($0))" } ?? "it’s locked")
            }
            if record.dirty { reasons.append("it has uncommitted or untracked files") }
            if !record.unrebuildable.isEmpty {
                reasons.append("it has ignored files MUTX can’t rebuild (\(listed(record.unrebuildable)))")
            }
            if record.unpushed > 0 && !record.landed {
                reasons.append(
                    record.unpushed == 1
                        ? "1 commit isn’t on any remote" : "\(record.unpushed) commits aren’t on any remote")
            }
            guard !reasons.isEmpty else { return nil }
            return TidyFinding(
                rule: id, path: record.path.path, title: MUTXCore.title(record),
                detail: "Kept because \(reasons.joined(separator: " and ")); \(record.harness.origin).",
                bytes: record.bytes, lastActivity: record.lastActivity, owner: record.harness.owner,
                action: .report,
                fingerprint: fingerprint)
        }
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        throw Failure("MUTX only reports kept worktrees; it never acts on them.")
    }
}
