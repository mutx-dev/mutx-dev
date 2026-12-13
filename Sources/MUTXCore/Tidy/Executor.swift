import CryptoKit
import Darwin
import Foundation
import MUTXSystem

/// Declares which action kinds a rule's findings may carry. The executor refuses any other kind, so a plan can't pair
/// a rule with an action it never proposes. Rules that don't conform may only trash.
package protocol TidyActionKinds {
    var actions: Set<TidyAction.Kind> { get }
}

/// Acts on plans. Everything that touches the disk or the process table can be replaced in tests.
struct TidyExecutor: Sendable {
    var rules: [any TidyRule]
    /// Holds the journal, `tidy.lock`, `approvals.json`, `pending.json` and `status.json`.
    let directory: URL
    let journal: TidyJournal
    var census: @Sendable (_ bollard: Bool) async -> Liveness = { await Liveness.capture(bollard: $0) }
    var trash: @Sendable (URL) throws -> URL? = { url in
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        return result as URL?
    }
    /// The Trash folder an item from `folder` goes to. Used to find items moved just before a crash.
    var trashFolder: @Sendable (_ folder: URL) -> URL? = { folder in
        try? FileManager.default.url(
            for: .trashDirectory, in: .userDomainMask, appropriateFor: folder, create: false)
    }
    /// The time idle checks and plan age compare against.
    var clock: @Sendable () -> Date = { Date() }
    /// The root helper that acts on `.system` findings.
    let helper: any SystemHelping
    /// The data volume's free and purgeable space, recorded before and after acting and purging.
    var space: @Sendable (URL) -> VolumeSpace? = { VolumeSpace.current(at: $0) }

    /// A plan older than this is refused: what it describes may have changed in ways no fingerprint shows.
    static let planSeconds: TimeInterval = 4 * 3600
    /// A census older than this is taken again before the next item.
    static let censusSeconds: TimeInterval = 30
    /// Time allowed to re-walk one target before acting on it.
    static let walkSeconds: TimeInterval = 120
    /// A worktree folder younger than this may still be in the middle of being set up.
    static let youngSeconds: TimeInterval = 3600

    init(
        rules: [any TidyRule] = TidyEngine.rules, directory: URL = TidyJournal.directory,
        helper: any SystemHelping = SystemHelperClient.live
    ) {
        self.rules = rules
        self.directory = directory
        self.helper = helper
        journal =
            directory == TidyJournal.directory ? .shared : TidyJournal(directory: directory, helper: helper)
    }

    /// Survey, then act on every automatic finding without asking. Purges expired grace items first.
    func tidy(trigger: TidyTrigger, context: TidyContext) async -> (TidySurvey, TidyRun) {
        let survey = await TidyEngine.survey(context, rules: rules, seconds: TidyEngine.ruleSeconds)
        await publish(survey: survey, context: context)
        var run = TidyRun(id: Self.newID(), trigger: trigger, started: Date())
        do {
            guard let lock = try TidyLock(in: directory) else {
                run.skipped = [.busy]
                run.finished = Date()
                return (survey, run)
            }
            defer { withExtendedLifetime(lock) {} }
            _ = await journal.reconcile(trash: trashFolder)
            if context.policy.automatic {
                // Trash gives space back only when it is emptied, so a purge's effect is recorded with the run.
                let before = space(context.home)
                let shorter = Dictionary(
                    rules.compactMap { rule in rule.graceHours.map { (rule.id, $0) } }, uniquingKeysWith: min)
                let purged = await journal.purge(
                    graceHours: context.policy.graceHours, now: clock(), shorter: shorter)
                if purged.items > 0 {
                    let after = space(context.home)
                    let freed = before.flatMap { before in after.map { $0.free - before.free } } ?? 0
                    run.purge = .init(items: purged.items, promised: purged.promised, freed: freed)
                }
                let automatic = survey.findings.filter { finding in
                    rules.first { $0.id == finding.rule }.map {
                        context.policy.unattendedMode(for: $0) == .automatic
                    } == true && context.policy.held(finding) == nil
                }
                run = await act(
                    TidyPlan(findings: automatic, created: context.now), run, attended: false, context)
            } else {
                // The helper's holding folder has no Trash to empty by hand, so its grace runs out either way.
                _ = await journal.purge(graceHours: context.policy.graceHours, now: clock(), heldOnly: true)
                run.skipped = [.init(finding: "", reason: "Automatic tidying is off.")]
                run.finished = Date()
            }
        } catch {
            run.skipped = [
                .init(finding: "", reason: "MUTX couldn’t take the tidy lock. \(error.localizedDescription)")
            ]
            run.finished = Date()
        }
        await publish(run: run, context: context)
        return (survey, run)
    }

    /// Act on a plan. Only `.manual`, the app's own confirmation, means a person approved it. `.cli` and `.mcp` count
    /// as approved only for a plan the app recorded with `approve(_:until:)`; otherwise they run unattended.
    func apply(_ plan: TidyPlan, trigger: TidyTrigger, context: TidyContext) async -> TidyRun {
        var run = TidyRun(id: Self.newID(), trigger: trigger, started: Date())
        do {
            guard let lock = try TidyLock(in: directory) else {
                run.skipped = [.busy]
                run.finished = Date()
                return run
            }
            defer { withExtendedLifetime(lock) {} }
            _ = await journal.reconcile(trash: trashFolder)
            let attended =
                trigger == .manual || ([.cli, .mcp].contains(trigger) && consumeApproval(of: plan.id))
            run = await act(plan, run, attended: attended, context)
        } catch {
            run.skipped = [
                .init(finding: "", reason: "MUTX couldn’t take the tidy lock. \(error.localizedDescription)")
            ]
            run.finished = Date()
        }
        await publish(run: run, context: context)
        return run
    }

    /// Record that a person approved exactly `plan` in the app, so the CLI or MCP may apply it once before `until`.
    func approve(_ plan: TidyPlan, until: Date) throws {
        var approvals = readApprovals().filter { $0.value > Date() }
        approvals[plan.id] = until
        try writeApprovals(approvals)
    }

    private func consumeApproval(of id: String) -> Bool {
        var approvals = readApprovals()
        guard let until = approvals.removeValue(forKey: id) else { return false }
        // A plan that can't be marked used must not stay approvable.
        guard (try? writeApprovals(approvals.filter { $0.value > Date() })) != nil else { return false }
        return until > Date()
    }

    private var approvalsFile: URL { directory.appending(path: "approvals.json") }

    private func readApprovals() -> [String: Date] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([String: Date].self, from: Data(contentsOf: approvalsFile))) ?? [:]
    }

    private func writeApprovals(_ approvals: [String: Date]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try encoder.encode(approvals).write(to: approvalsFile, options: .atomic)
    }

    /// Must hold the lock. Re-checks every item immediately before acting, against a census at most
    /// `censusSeconds` old. Writes an intent line right before each action and stops if the journal can't be written.
    /// Never with a survey's cache or disk index: everything acting reads is measured now, whoever calls.
    private func act(_ plan: TidyPlan, _ started: TidyRun, attended: Bool, _ context: TidyContext) async
        -> TidyRun
    {
        await Self.unbound { await acting(plan, started, attended: attended, context) }
    }

    /// Runs `body` with no survey cache or disk index bound, so every check reads the disk itself.
    private static func unbound<T>(_ body: () async -> T) async -> T {
        await SurveyCache.$current.withValue(nil) { await DiskIndex.$current.withValue(nil) { await body() } }
    }

    private func acting(_ plan: TidyPlan, _ started: TidyRun, attended: Bool, _ context: TidyContext) async
        -> TidyRun
    {
        var run = started
        var findings = TidyEngine.distinct(plan.findings)
        func stop(_ remaining: ArraySlice<TidyFinding>, _ reason: String) -> TidyRun {
            run.skipped += remaining.map { .init(finding: $0.id, reason: reason) }
            run.finished = Date()
            return run
        }
        guard !findings.isEmpty else {
            // A run that only emptied Trash is still recorded, with what that freed.
            let empty = stop([], "")
            if empty.purge != nil { try? await journal.begin(empty) }
            return empty
        }
        guard clock().timeIntervalSince(plan.created) <= Self.planSeconds else {
            return stop(findings[...], "The plan is more than four hours old. Survey again before acting.")
        }
        // What each item frees, for items the plan didn't measure, so the run can say what it promised.
        findings = await TidyEngine.freeable(findings)
        let journalFailure = "MUTX couldn’t write its journal, so it stopped before this item."
        if let before = space(context.home) { run.space = .init(before: before) }
        do { try await journal.begin(run) } catch { return stop(findings[...], journalFailure) }
        let bollard = context.liveness.summary.bollard || context.liveness.summary.bollardProblem != nil
        var fresh = context
        var captured = Date.distantPast
        for (index, finding) in findings.enumerated() {
            if Date().timeIntervalSince(captured) > Self.censusSeconds {
                fresh = TidyContext(
                    home: context.home, temporary: context.temporary, now: clock(),
                    liveness: await census(bollard), policy: context.policy.fresh(),
                    projectFolders: context.projectFolders)
                captured = Date()
            }
            guard fresh.liveness.summary.complete else {
                run.skipped.append(
                    .init(
                        finding: finding.id, reason: "MUTX couldn’t check every process, so it changed nothing."
                    ))
                continue
            }
            if Task.isCancelled { return stop(findings[index...], "Stopped before this item.") }
            let id = Self.newID()
            do {
                let (entry, identity, admin) = try await act(
                    finding, id: id, run: run.id, attended: attended, planned: plan.created, fresh)
                run.entries.append(entry)
                do {
                    try await journal.record(entry, identity: identity, unattended: !attended, admin: admin)
                } catch {
                    return stop(findings[(index + 1)...], journalFailure)
                }
            } catch is JournalFailure {
                return stop(findings[index...], journalFailure)
            } catch let error as Attempted {
                let reason = error.underlying.localizedDescription
                run.skipped.append(.init(finding: finding.id, reason: reason))
                try? await journal.settle(id, reason: reason, failed: true)
            } catch {
                run.skipped.append(.init(finding: finding.id, reason: error.localizedDescription))
            }
        }
        run.finished = Date()
        run.space?.after = space(context.home)
        try? await journal.finish(run)
        return run
    }

    /// The journal couldn't record an intent, so nothing was done and the run must stop.
    private struct JournalFailure: Error {}
    /// The action was started after its intent was recorded, then failed. Anything else is a refusal.
    private struct Attempted: Error {
        let underlying: any Error
    }

    /// Checks everything, records the intent, then acts. Errors thrown after the intent are wrapped in `Attempted`.
    private func act(
        _ finding: TidyFinding, id: String, run: String, attended: Bool, planned: Date, _ context: TidyContext
    ) async throws -> (TidyEntry, TidyJournal.Identity?, TidyJournal.Admin?) {
        guard let rule = rules.first(where: { $0.id == finding.rule }) else {
            throw Failure("MUTX doesn’t know the rule \(finding.rule).")
        }
        let mode = context.policy.mode(for: rule)
        guard mode != .off else { throw Failure("The rule is off.") }
        if !attended {
            guard context.policy.automatic else { throw Failure("Automatic tidying is off.") }
            guard context.policy.unattendedMode(for: rule) == .automatic else {
                throw Failure("This rule needs a person to review it.")
            }
            if let reason = context.policy.held(finding) { throw Failure(reason) }
        }
        let kind = finding.action.kind
        guard kind != .report else { throw Failure("Shown for coverage only. Nothing to do.") }
        guard ((rule as? any TidyActionKinds)?.actions ?? [.trash]).contains(kind) else {
            throw Failure("The rule \(rule.id) doesn’t propose this kind of action.")
        }
        if let url = finding.url {
            if let reason = kind == .system ? context.systemBlocker(for: url) : context.blocker(for: url) {
                throw Failure(reason)
            }
            if kind == .trash || kind == .removeWorktree || kind == .system {
                guard Self.inside(url, rule.territory(in: context)) else {
                    throw Failure("It’s outside the folders the rule \(rule.id) looks after.")
                }
            }
            if kind == .removeWorktree || (kind == .trash && rule.group == .worktrees),
                Self.young(url, now: clock())
            {
                throw Failure("It was created less than an hour ago.")
            }
        } else if kind != .command && kind != .pruneWorktrees {
            throw Failure("The finding has no path.")
        }
        try await rule.revalidate(WorktreeState.stripped(finding), in: context)

        func entry(_ state: TidyEntry.State, original: String, trashed: String? = nil, restore: String? = nil)
            -> TidyEntry
        {
            TidyEntry(
                id: id, run: run, rule: finding.rule, original: original, trashed: trashed,
                bytes: finding.bytes, date: Date(), state: state, restore: restore, freeable: finding.promised)
        }
        func intend(
            target: TidyJournal.Spot? = nil, admin: TidyJournal.Spot? = nil, common: URL? = nil,
            restore: String? = nil
        ) async throws {
            let intent = TidyJournal.Intent(
                id: id, run: run, finding: finding.id, rule: finding.rule, bytes: finding.bytes,
                unattended: !attended, target: target, admin: admin, common: common?.path, restore: restore,
                freeable: finding.promised)
            do { try await journal.intend(intent) } catch { throw JournalFailure() }
        }
        let hours = context.hours(for: rule)
        switch kind {
        case .trash:
            guard let url = finding.url else { throw Failure("The finding has no path.") }
            try Fingerprint.verify(url, finding.fingerprint)
            try settled(url, hours: hours, planned: planned)
            guard let spot = TidyJournal.Spot(url) else { throw Failure("It changed after MUTX found it.") }
            try await intend(target: spot)
            do {
                let (target, identity) = try moveToTrash(url, spot)
                return (entry(.trashed, original: url.path, trashed: target?.path), identity, nil)
            } catch { throw Attempted(underlying: error) }
        case .removeWorktree:
            guard let url = finding.url, let common = Self.directory(finding.action.arguments.first) else {
                throw Failure("The worktree finding is incomplete.")
            }
            try Fingerprint.verify(url, finding.fingerprint)
            try settled(url, hours: hours, planned: planned)
            let checkout = Git(at: url)
            guard try await Self.commonDirectory(checkout) == StorageLocation.physical(common).path else {
                throw Failure("The worktree belongs to a different repository than the plan says.")
            }
            guard let state = WorktreeState.planned(finding) else {
                throw Failure(
                    "MUTX didn’t record this worktree’s Git state when it found it. Check again first.")
            }
            let lock = try RepositoryLock(common, in: directory)
            defer { withExtendedLifetime(lock) {} }
            guard let admin = Self.admin(of: url, common: common) else {
                throw Failure("Its Git link doesn’t point into the repository the plan names.")
            }
            var info = stat()
            if lstat(admin.appending(path: "index.lock").path, &info) == 0 {
                throw Failure("Git is working in it right now.")
            }
            guard try await WorktreeState.capture(url) == state else { throw Failure("Changed since review.") }
            try await Self.requireOnlyRegenerableIgnoredFiles(url)
            let head = Self.line(try await checkout.run(["rev-parse", "--verify", "HEAD"], timeout: 30).out)
            let branch = (try? await checkout.run(["symbolic-ref", "-q", "--short", "HEAD"], timeout: 30))
                .flatMap { Self.line($0.out) }
            guard let head, !head.isEmpty else { throw Failure("MUTX couldn’t record the worktree’s commit.") }
            guard let spot = TidyJournal.Spot(url), let adminSpot = TidyJournal.Spot(admin) else {
                throw Failure("It changed after MUTX found it.")
            }
            let start = branch.flatMap { $0.isEmpty ? nil : $0 } ?? head
            let restore = ["git", "-C", common.path, "worktree", "add", url.path, start].map(Self.quoted)
                .joined(separator: " ")
            try await intend(target: spot, admin: adminSpot, common: common, restore: restore)
            do {
                if start == head {
                    // A detached HEAD's commits live only in the worktree's Git folder, which Trash may later
                    // empty. Pin them so garbage collection keeps them and the restore line keeps working.
                    _ = try await Git(at: common).run(["update-ref", "refs/mutx/" + id, head], timeout: 30)
                }
                // Trash first, so a failed move leaves Git's records untouched. Git can't delete anything here.
                let (target, identity) = try moveToTrash(url, spot)
                let record = try await trashAdmin(admin, spot: adminSpot, common: common)
                return (
                    entry(.trashed, original: url.path, trashed: target?.path, restore: restore), identity,
                    record
                )
            } catch { throw Attempted(underlying: error) }
        case .pruneWorktrees:
            guard let common = Self.directory(finding.action.arguments.first),
                try await Self.commonDirectory(Git(at: common)) == StorageLocation.physical(common).path
            else { throw Failure("The prune finding doesn’t name a repository’s Git folder.") }
            try await intend(common: common)
            do {
                _ = try await Git(at: common).run(
                    ["worktree", "prune", "--expire", "\(hours).hours.ago"], timeout: 120)
            } catch { throw Attempted(underlying: error) }
            return (entry(.removed, original: Self.original(finding)), nil, nil)
        case .command:
            let arguments = finding.action.arguments
            guard Self.allowed(arguments, home: context.home.path) else {
                throw Failure("MUTX only runs commands on its own allowlist.")
            }
            if arguments.count == 4, arguments[1] == "simctl", UUID(uuidString: arguments[3]) != nil {
                try await Self.requireShutDown(arguments[3], home: context.home)
            }
            try await intend()
            do {
                let result = try await Command.run(
                    arguments[0], Array(arguments.dropFirst()), in: URL(filePath: "/"),
                    environment: Self.environment(context.home, for: arguments), timeout: 900,
                    limit: 1024 * 1024)
                guard result.status == 0 else {
                    throw Failure(
                        "\(URL(filePath: arguments[0]).lastPathComponent) exited with status \(result.status).")
                }
            } catch { throw Attempted(underlying: error) }
            return (entry(.removed, original: Self.original(finding)), nil, nil)
        case .system:
            let arguments = finding.action.arguments
            guard let url = finding.url, arguments.count == 1,
                let cleanup = SystemCleanup(rawValue: arguments[0])
            else { throw Failure("The system finding is incomplete.") }
            try Fingerprint.verify(url, finding.fingerprint)
            // No target: the item goes to the helper's holding folder, whose manifest records it, not to Trash.
            try await intend()
            let request = SystemHoldRequest(
                id: id, run: run, cleanup: cleanup, path: url.path, fingerprint: finding.fingerprint,
                hours: hours)
            do {
                let held = try await helper.hold(request)
                return (entry(.trashed, original: url.path, trashed: held.held), nil, nil)
            } catch let refusal as SystemRefusal {
                // The helper checked again and changed nothing.
                try? await journal.settle(id, reason: refusal.message, failed: false)
                throw Failure(refusal.message)
            } catch { throw Attempted(underlying: error) }
        case .report:
            throw Failure("Shown for coverage only. Nothing to do.")
        }
    }

    /// Moves `url` to Trash and returns where it went, with the identity Undo and purge check. If something else
    /// took its place between the checks and the move, it is put back and the move refused.
    private func moveToTrash(_ url: URL, _ spot: TidyJournal.Spot) throws -> (URL?, TidyJournal.Identity?) {
        let (fd, parent) = try openRoot(url.deletingLastPathComponent())
        defer { close(fd) }
        guard Int64(parent.device) == spot.parentDevice, UInt64(parent.inode) == spot.parentInode else {
            throw Failure("Its folder changed after MUTX checked it.")
        }
        guard let target = try trash(url) else { return (nil, nil) }
        let (folder, bin) = try openRoot(target.deletingLastPathComponent())
        defer { close(folder) }
        var info = stat()
        guard fstatat(folder, target.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return (nil, nil)
        }
        guard Int64(info.st_dev) == spot.device, UInt64(info.st_ino) == spot.inode else {
            guard
                renameatx_np(folder, target.lastPathComponent, fd, url.lastPathComponent, UInt32(RENAME_EXCL))
                    == 0
            else { throw Failure("It changed while MUTX moved it. It’s in Trash at \(target.path).") }
            throw Failure("It changed while MUTX moved it, so MUTX put it back.")
        }
        return (
            target,
            TidyJournal.Identity(
                device: spot.device, inode: spot.inode, parentDevice: spot.parentDevice,
                parentInode: spot.parentInode, trashDevice: Int64(bin.device), trashInode: UInt64(bin.inode))
        )
    }

    /// After its worktree went to Trash, moves the worktree's Git folder there too: exactly what
    /// `git worktree prune` would delete for it, but recoverable. Only when a dry-run prune confirms Git now sees
    /// this entry as stale; other stale entries are never touched. Leaves the folder alone when unsure, so the
    /// "Missing worktrees" rule can prune it later.
    private func trashAdmin(_ admin: URL, spot: TidyJournal.Spot, common: URL) async throws -> TidyJournal.Admin
    {
        var record = TidyJournal.Admin(common: common.path, original: admin.path, trashed: nil, identity: nil)
        let dryRun = try? await Git(at: common).run(
            ["worktree", "prune", "--dry-run", "--verbose", "--expire=now"], timeout: 60)
        guard let dryRun else { return record }
        let output = String(decoding: dryRun.out + dryRun.err, as: UTF8.self)
        let entry = "Removing worktrees/\(admin.lastPathComponent):"
        guard output.split(separator: "\n").contains(where: { $0.hasPrefix(entry) }),
            let (target, identity) = try? moveToTrash(admin, spot), let target, let identity
        else { return record }
        record = .init(common: common.path, original: admin.path, trashed: target.path, identity: identity)
        return record
    }

    /// `<common>/worktrees/<name>` for the linked worktree at `url`, when its `.git` file and the folder's
    /// `gitdir` file point at each other. Nil otherwise.
    static func admin(of url: URL, common: URL) -> URL? {
        guard let link = try? String(contentsOf: url.appending(path: ".git"), encoding: .utf8),
            link.hasPrefix("gitdir: ")
        else { return nil }
        let path = link.dropFirst("gitdir: ".count).trimmingCharacters(in: .whitespacesAndNewlines)
        let admin = StorageLocation.physical(URL(filePath: path, directoryHint: .isDirectory))
        let worktrees = StorageLocation.physical(common).appending(path: "worktrees").path
        guard admin.deletingLastPathComponent().path == worktrees,
            let back = try? String(contentsOf: admin.appending(path: "gitdir"), encoding: .utf8),
            StorageLocation.physical(
                URL(filePath: back.trimmingCharacters(in: .whitespacesAndNewlines)).deletingLastPathComponent()
            ).path == StorageLocation.physical(url).path
        else { return nil }
        return admin
    }

    /// True when `url` was created within `youngSeconds` of `now`.
    static func young(_ url: URL, now: Date) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        let born = Date(
            timeIntervalSince1970: TimeInterval(info.st_birthtimespec.tv_sec)
                + TimeInterval(info.st_birthtimespec.tv_nsec) / 1e9)
        return now.timeIntervalSince(born) < youngSeconds
    }

    /// Throws unless everything inside `url` is readable, unprotected and untouched for `hours` and since the plan.
    /// The fingerprint covers only the top entry; this covers the whole tree, by ctime, which copies can't backdate.
    private func settled(_ url: URL, hours: Int, planned: Date) throws {
        let stats = TreeStats.measure(url, deadline: Date().addingTimeInterval(Self.walkSeconds))
        guard stats.complete else { throw Failure("MUTX couldn’t check everything inside it.") }
        guard !stats.kept else { throw Failure("Something inside it is protected.") }
        let cutoff = min(planned, clock().addingTimeInterval(-Double(hours) * 3600))
        if let newest = stats.newest, newest > cutoff {
            throw Failure("Something inside it changed in the last \(hours == 1 ? "hour" : "\(hours) hours").")
        }
    }

    /// A worktree may go to Trash only if it is clean and its ignored files rebuild themselves: Trash is emptied after
    /// the grace period, and nothing else in it should be lost then. Uses the same status and table as the worktree
    /// rules, so what they offer is what this accepts.
    private static func requireOnlyRegenerableIgnoredFiles(_ url: URL) async throws {
        var checkout = Git(at: url)
        checkout.settings = ["--git-dir=.git"]
        let status = try await checkout.run(
            [
                "status", "--porcelain=v1", "-z", "--ignored=matching", "--untracked-files=normal",
                "--ignore-submodules=none",
            ], timeout: 120)
        guard !status.truncated else { throw Failure("MUTX couldn’t read the worktree’s status.") }
        let (changed, ignored) = try WorktreeCensus.changes(status.out)
        guard changed == 0 else { throw Failure("The worktree has changes or untracked files.") }
        let precious = IgnoredFiles.precious(
            ignored, in: url, deadline: Date().addingTimeInterval(Self.walkSeconds))
        guard precious.isEmpty else {
            throw Failure(
                "The worktree has ignored files that don’t rebuild themselves: \(WorktreeCensus.listed(precious))."
            )
        }
    }

    /// The physical common Git directory of the repository `git` runs in.
    private static func commonDirectory(_ git: Git) async throws -> String? {
        let result = try await git.run(
            ["rev-parse", "--path-format=absolute", "--git-common-dir"], timeout: 30)
        return line(result.out).map { StorageLocation.physical(URL(filePath: $0)).path }
    }

    private static func requireShutDown(_ udid: String, home: URL) async throws {
        struct List: Decodable {
            struct Device: Decodable {
                let udid: String
                let state: String
            }
            let devices: [String: [Device]]
        }
        let result = try await Command.run(
            "/usr/bin/xcrun", ["simctl", "list", "devices", "-j"], in: URL(filePath: "/"),
            environment: environment(home), timeout: 60)
        guard result.status == 0, let list = try? JSONDecoder().decode(List.self, from: result.out) else {
            throw Failure("MUTX couldn’t check whether the simulator is running.")
        }
        let device = list.devices.values.joined().first { $0.udid.caseInsensitiveCompare(udid) == .orderedSame }
        guard device?.state == "Shutdown" else { throw Failure("The simulator isn’t shut down.") }
    }

    /// A fixed environment, plus what a cache tool's command needs to address the folder MUTX checked.
    private static func environment(_ home: URL, for arguments: [String] = []) -> [String: String] {
        let extra = CacheTool.matching(arguments, home: home)?.environment ?? [:]
        return extra.mapValues { CacheTool.expand($0, home: home) }.merging([
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin", "HOME": home.path,
            "LC_ALL": "C",
        ]) { $1 }
    }

    /// True when `url` is one of `folders` or inside one, comparing physical paths by whole components.
    static func inside(_ url: URL, _ folders: [URL]) -> Bool {
        let path = StorageLocation.physical(url).path.lowercased()
        return folders.contains { folder in
            let root = StorageLocation.physical(folder).path.lowercased()
            return path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
        }
    }

    /// What a journal entry calls the target of `finding`.
    static func original(_ finding: TidyFinding) -> String {
        finding.path ?? finding.action.arguments.joined(separator: " ")
    }

    /// The only commands MUTX runs: vendor cleanups with fixed shapes. Anything else is refused.
    static func allowed(_ arguments: [String], home: String) -> Bool {
        guard let executable = arguments.first else { return false }
        let rest = Array(arguments.dropFirst())
        switch executable {
        case "/usr/bin/xcrun":
            if rest.count == 4, rest[0] == "simctl", rest[1] == "runtime", rest[2] == "delete" {
                return UUID(uuidString: rest[3]) != nil
            }
            return rest.count == 3 && rest[0] == "simctl" && rest[1] == "delete"
                && (UUID(uuidString: rest[2]) != nil || rest[2] == "unavailable")
        case "/usr/local/bin/docker", "/opt/homebrew/bin/docker":
            guard rest.count > 2, ["builder", "image", "container"].contains(rest[0]), rest[1] == "prune" else {
                return false
            }
            var options = rest.dropFirst(2)
            var until = false
            while let option = options.popFirst() {
                switch option {
                case "--force", "-f", "--all", "-a": continue
                case "--filter":
                    // Whole hours, at least a day, so a filter can't widen the prune to everything.
                    guard let filter = options.popFirst(), filter.hasPrefix("until="), filter.hasSuffix("h"),
                        let hours = Int(filter.dropFirst(6).dropLast()), hours >= 24
                    else { return false }
                    until = true
                default: return false
                }
            }
            return until
        default:
            return CacheTool.matching(arguments, home: URL(filePath: home, directoryHint: .isDirectory)) != nil
        }
    }

    private static func line(_ data: Data) -> String? {
        String(decoding: data, as: UTF8.self).split(separator: "\n").first.map {
            $0.trimmingCharacters(in: .whitespaces)
        }
    }

    private static func directory(_ path: String?) -> URL? {
        guard let path, path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        return URL(filePath: path, directoryHint: .isDirectory)
    }

    private static func quoted(_ word: String) -> String {
        word.allSatisfy { $0.isLetter || $0.isNumber || "/._-+@:".contains($0) }
            ? word : "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func newID() -> String { UUID().uuidString.lowercased() }

    /// Completes intents a crash left without an outcome, if no other tidy is running.
    func reconcile() async {
        guard let lock = try? TidyLock(in: directory) else { return }
        _ = await journal.reconcile(trash: trashFolder)
        withExtendedLifetime(lock) {}
    }

    /// Put trashed entries back, holding the tidy lock so no run acts meanwhile. Returns why each failure happened,
    /// by entry id.
    func restore(_ entries: [TidyEntry]) async -> [String: String] {
        let lock: TidyLock?
        do { lock = try TidyLock(in: directory) } catch {
            return Dictionary(uniqueKeysWithValues: entries.map { ($0.id, error.localizedDescription) })
        }
        guard let lock else {
            return Dictionary(uniqueKeysWithValues: entries.map { ($0.id, TidyRun.Skip.busy.reason) })
        }
        defer { withExtendedLifetime(lock) {} }
        var failures: [String: String] = [:]
        var corrected: [(entry: TidyEntry, scope: String)] = []
        for entry in entries {
            do {
                try await journal.restore(entry)
                let repository = await journal.repository(of: entry.id)
                if let scope = TidyPolicy.scope(of: entry.original, repository: repository) {
                    corrected.append((entry, scope))
                }
            } catch { failures[entry.id] = error.localizedDescription }
        }
        // Putting back what a rule removed corrects it: the rule never removes that item on its own again. A policy
        // that can't be saved costs only the lesson; the item is back either way.
        if !corrected.isEmpty {
            let date = Date()
            _ = try? TidyPolicy.update(at: policyFile) { policy in
                for (entry, scope) in corrected {
                    policy.correct(entry.rule, .restored, path: entry.original, scope: scope, date: date)
                }
            }
        }
        return failures
    }

    /// The policy beside the journal, where corrections are recorded.
    var policyFile: URL { directory.appending(path: "policy.json") }

    /// Move put-back entries to Trash again, as a new run a person started. Each must still be the exact item that
    /// was put back, in the same folder, unprotected and not in use; a worktree must still be clean. Never with a
    /// survey's cache or disk index.
    func redo(_ entries: [TidyEntry], context: TidyContext) async -> TidyRun {
        await Self.unbound { await redoing(entries, context: context) }
    }

    private func redoing(_ entries: [TidyEntry], context: TidyContext) async -> TidyRun {
        var run = TidyRun(id: Self.newID(), trigger: .manual, started: Date())
        do {
            guard let lock = try TidyLock(in: directory) else {
                run.skipped = [.busy]
                run.finished = Date()
                return run
            }
            defer { withExtendedLifetime(lock) {} }
            if let before = space(context.home) { run.space = .init(before: before) }
            try await journal.begin(run)
            let bollard = context.liveness.summary.bollard || context.liveness.summary.bollardProblem != nil
            let fresh = TidyContext(
                home: context.home, temporary: context.temporary, now: clock(), liveness: await census(bollard),
                policy: context.policy.fresh(), projectFolders: context.projectFolders)
            for entry in entries {
                let id = Self.newID()
                do {
                    let (moved, identity, admin) = try await redo(entry, id: id, run: run.id, fresh)
                    run.entries.append(moved)
                    try await journal.record(moved, identity: identity, unattended: false, admin: admin)
                } catch let error as Attempted {
                    let reason = error.underlying.localizedDescription
                    run.skipped.append(.init(finding: entry.original, reason: reason))
                    try? await journal.settle(id, reason: reason, failed: true)
                } catch {
                    run.skipped.append(.init(finding: entry.original, reason: error.localizedDescription))
                }
            }
        } catch {
            run.skipped.append(.init(finding: "", reason: error.localizedDescription))
        }
        // Moving an item back to Trash takes back the correction that putting it back recorded.
        if !run.entries.isEmpty {
            _ = try? TidyPolicy.update(at: policyFile) { policy in
                for entry in run.entries { policy.withdraw(restoring: entry.original, rule: entry.rule) }
            }
        }
        run.finished = Date()
        run.space?.after = space(context.home)
        try? await journal.finish(run)
        await publish(run: run, context: context)
        return run
    }

    private func redo(_ entry: TidyEntry, id: String, run: String, _ context: TidyContext) async throws
        -> (TidyEntry, TidyJournal.Identity?, TidyJournal.Admin?)
    {
        guard let (saved, identity, admin) = await journal.restored(entry.id) else {
            throw Failure("It isn’t back in its place any more.")
        }
        let url = URL(filePath: saved.original)
        guard let spot = TidyJournal.Spot(url), spot.device == identity.device, spot.inode == identity.inode,
            spot.parentDevice == identity.parentDevice, spot.parentInode == identity.parentInode
        else { throw Failure("It changed after it was put back.") }
        guard context.liveness.summary.complete else {
            throw Failure("MUTX couldn’t check every process, so it changed nothing.")
        }
        if let reason = context.blocker(for: url) { throw Failure(reason) }
        var common: URL?
        var adminSpot: TidyJournal.Spot?
        var adminURL: URL?
        if let admin {
            let repository = URL(filePath: admin.common, directoryHint: .isDirectory)
            try await Self.requireOnlyRegenerableIgnoredFiles(url)
            guard let folder = Self.admin(of: url, common: repository), let spot = TidyJournal.Spot(folder)
            else {
                throw Failure("Its Git link changed after it was put back.")
            }
            (common, adminURL, adminSpot) = (repository, folder, spot)
        }
        let intent = TidyJournal.Intent(
            id: id, run: run, finding: saved.original, rule: saved.rule, bytes: saved.bytes, unattended: false,
            target: spot, admin: adminSpot, common: common?.path, restore: saved.restore,
            freeable: saved.freeable)
        do { try await journal.intend(intent) } catch { throw JournalFailure() }
        do {
            let (target, moved) = try moveToTrash(url, spot)
            var record: TidyJournal.Admin?
            if let common, let adminURL, let adminSpot {
                record = try await trashAdmin(adminURL, spot: adminSpot, common: common)
            }
            return (
                TidyEntry(
                    id: id, run: run, rule: saved.rule, original: saved.original, trashed: target?.path,
                    bytes: saved.bytes, date: Date(), state: .trashed, restore: saved.restore,
                    freeable: saved.freeable),
                moved, record
            )
        } catch { throw Attempted(underlying: error) }
    }
}

/// A linked worktree's Git state: HEAD, its branch and a hash of `git status`. Captured when a removal is planned,
/// carried as the last argument of the finding's action, and compared again under the repository's lock right
/// before acting, so a commit, checkout, edit or new file in between refuses the removal.
package enum WorktreeState {
    static let prefix = "state:"

    /// Throws when Git can't describe the worktree completely.
    package static func capture(_ worktree: URL) async throws -> String {
        var git = Git(at: worktree)
        git.settings = ["--git-dir=.git"]
        let head = try await git.run(["rev-parse", "--verify", "HEAD"], timeout: 30)
        let branch = try await git.run(["symbolic-ref", "-q", "HEAD"], accepting: [0, 1], timeout: 30)
        let status = try await git.run(
            ["status", "--porcelain=v2", "-z", "--untracked-files=normal", "--ignore-submodules=none"],
            limit: 64 << 20, timeout: 120)
        guard !status.truncated else { throw Failure("MUTX couldn’t read the worktree’s status.") }
        var hasher = SHA256()
        for part in [head.out, branch.out, status.out] {
            hasher.update(data: part)
            hasher.update(data: Data([0]))
        }
        return prefix + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The state a removal was planned with, if the finding carries one.
    static func planned(_ finding: TidyFinding) -> String? {
        guard finding.action.kind == .removeWorktree, let last = finding.action.arguments.last,
            last.hasPrefix(prefix)
        else { return nil }
        return last
    }

    /// `finding` as its rule produced it, without the planned state.
    static func stripped(_ finding: TidyFinding) -> TidyFinding {
        guard planned(finding) != nil else { return finding }
        return finding.with(arguments: Array(finding.action.arguments.dropLast()))
    }

    /// `finding` with its worktree's current state attached. Unchanged when it already has one or Git fails, in
    /// which case acting refuses it.
    static func attached(_ finding: TidyFinding) async -> TidyFinding {
        guard finding.action.kind == .removeWorktree, planned(finding) == nil, let url = finding.url,
            let state = try? await capture(url)
        else { return finding }
        return finding.with(arguments: finding.action.arguments + [state])
    }
}

extension TidyFinding {
    fileprivate func with(arguments: [String]) -> TidyFinding {
        TidyFinding(
            rule: rule, path: path, title: title, detail: detail, bytes: bytes, lastActivity: lastActivity,
            owner: owner, action: TidyAction(action.kind, arguments), fingerprint: fingerprint,
            freeable: freeable)
    }
}

/// An exclusive lock per repository, held while its worktree's state is compared and the worktree moved.
final class RepositoryLock: Sendable {
    private let fd: Int32

    init(_ common: URL, in directory: URL) throws {
        let folder = directory.appending(path: "locks")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = SHA256.hash(data: Data(StorageLocation.physical(common).path.utf8)).prefix(8)
            .map { String(format: "%02x", $0) }.joined()
        let fd = open(
            folder.appending(path: name + ".lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else {
                close(fd)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        self.fd = fd
    }

    deinit {
        flock(fd, LOCK_UN)
        close(fd)
    }
}

/// An exclusive, cross-process lock on `tidy.lock`, so the LaunchAgent, CLI and app never act at the same time.
/// Released when the value is deallocated, or by the kernel if the process dies.
final class TidyLock: Sendable {
    private let fd: Int32

    /// Nil when another process or task holds the lock.
    init?(in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(
            directory.appending(path: "tidy.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(fd)
            if busy { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        self.fd = fd
    }

    deinit {
        flock(fd, LOCK_UN)
        close(fd)
    }
}

/// `status.json`, read by Bollard and the menu bar. Rewritten atomically after each survey the engine publishes and
/// after each run. Schema, version 1 (dates ISO 8601, sizes in allocated bytes):
///
/// ```
/// { "version": 1, "date": "…", "free": 0, "reclaimedToday": 0, "reclaimedTotal": 0,
///   "lastRun": { "id": "…", "trigger": "scheduled", "date": "…", "bytes": 0, "items": 0, "skipped": 0,
///                "promised": 0, "inTrash": 0, "freed": 0 | absent } | absent,
///   "pending": { "surveyed": "…" | absent, "automaticBytes": 0, "reviewBytes": 0, "reviewItems": 0, "items": 0,
///                "census": true | absent },
///   "projects": [ { "path": "/…", "reclaimableBytes": 0 } ], "demotedScopes": 0 }
/// ```
///
/// `reclaimed*` and `promised` count what acted-on items promised to free (`TidyFinding.promised`); `inTrash` is the
/// part that returns only when Trash is emptied, and `freed` the change in free space across the run, which other
/// programs' writes also move. `pending` describes the last published survey minus what later runs acted on (kept in
/// `pending.json`).
/// `projects` groups those findings by their enclosing Git checkout, or else by the top folder below home, `$TMPDIR`
/// or `/private/tmp`; largest first.
package struct TidyStatus: Codable, Sendable, Equatable {
    package struct Run: Codable, Sendable, Equatable {
        package let id: String
        package let trigger: TidyTrigger
        package let date: Date
        package let bytes: Int64
        package let items: Int
        package let skipped: Int
        package var promised: Int64?
        package var inTrash: Int64?
        package var freed: Int64?
    }
    package struct Pending: Codable, Sendable, Equatable {
        package var surveyed: Date?
        package var automaticBytes: Int64 = 0
        package var reviewBytes: Int64 = 0
        package var reviewItems = 0
        /// Every pending finding, automatic or not.
        package var items = 0
        /// False when the survey's process census was incomplete, so everything counted as in use.
        package var census: Bool?

        package init(surveyed: Date? = nil) { self.surveyed = surveyed }

        package init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            surveyed = try values.decodeIfPresent(Date.self, forKey: .surveyed)
            automaticBytes = try values.decodeIfPresent(Int64.self, forKey: .automaticBytes) ?? 0
            reviewBytes = try values.decodeIfPresent(Int64.self, forKey: .reviewBytes) ?? 0
            reviewItems = try values.decodeIfPresent(Int.self, forKey: .reviewItems) ?? 0
            items = try values.decodeIfPresent(Int.self, forKey: .items) ?? 0
            census = try values.decodeIfPresent(Bool.self, forKey: .census)
        }
    }
    package struct Project: Codable, Sendable, Equatable {
        package let path: String
        package let reclaimableBytes: Int64
    }

    package var version = 1
    package var date: Date
    package var free: Int64
    package var reclaimedToday: Int64
    package var reclaimedTotal: Int64
    package var lastRun: Run?
    package var pending = Pending()
    package var projects: [Project] = []
    /// Scopes where a rule asks first because the person corrected it there. Absent in files from older versions.
    package var demotedScopes: Int?

    package static func read(from directory: URL = TidyJournal.directory) -> TidyStatus? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Self.self, from: Data(contentsOf: directory.appending(path: "status.json")))
    }
}

extension TidyExecutor {
    /// Findings of the last published survey not yet acted on, kept beside `status.json` so later runs can subtract.
    private struct Pending: Codable {
        let surveyed: Date
        var findings: [TidyFinding]
    }

    /// Rewrite `status.json` with fresh totals. A survey replaces the pending findings; a run removes what it acted
    /// on from them. Failures only cost freshness.
    func publish(survey: TidySurvey? = nil, run: TidyRun? = nil, context: TidyContext) async {
        let now = Date()
        var status =
            TidyStatus.read(from: directory)
            ?? TidyStatus(date: now, free: 0, reclaimedToday: 0, reclaimedTotal: 0)
        status.date = now
        var volume = statfs()
        status.free =
            statfs(context.home.path, &volume) == 0 ? Int64(volume.f_bavail) * Int64(volume.f_bsize) : 0
        status.reclaimedToday = await journal.reclaimed(since: Calendar.current.startOfDay(for: now))
        status.reclaimedTotal = await journal.reclaimed(since: .distantPast)
        status.demotedScopes = context.policy.demotions.count
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let pendingFile = directory.appending(path: "pending.json")
        var pending =
            survey.map {
                Pending(surveyed: $0.date, findings: $0.findings.filter { $0.action.kind != .report })
            }
            ?? (try? decoder.decode(Pending.self, from: Data(contentsOf: pendingFile)))
        if let run {
            status.lastRun = .init(
                id: run.id, trigger: run.trigger, date: run.finished ?? run.started, bytes: run.bytes,
                items: run.entries.count, skipped: run.skipped.count, promised: run.promised,
                inTrash: run.inTrash,
                freed: run.space?.freed)
            let acted = Set(run.entries.map(\.original))
            pending?.findings.removeAll { acted.contains(Self.original($0)) }
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let pending {
            var totals = TidyStatus.Pending(surveyed: pending.surveyed)
            totals.census = survey.map(\.liveness.complete) ?? status.pending.census
            totals.items = pending.findings.count
            var projects: [String: Int64] = [:]
            for finding in pending.findings {
                let automatic =
                    context.policy.automatic
                    && rules.first { $0.id == finding.rule }.map {
                        context.policy.unattendedMode(for: $0) == .automatic
                    } == true && context.policy.held(finding) == nil
                if automatic {
                    totals.automaticBytes &+= finding.bytes
                } else {
                    totals.reviewBytes &+= finding.bytes
                    totals.reviewItems += 1
                }
                if let path = finding.path {
                    projects[Self.project(of: path, context), default: 0] &+= finding.bytes
                }
            }
            status.pending = totals
            status.projects = projects.map { TidyStatus.Project(path: $0.key, reclaimableBytes: $0.value) }
                .sorted { ($0.reclaimableBytes, $1.path) > ($1.reclaimableBytes, $0.path) }
            try? encoder.encode(pending).write(to: pendingFile, options: .atomic)
        }
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(status) else { return }
        try? data.write(to: directory.appending(path: "status.json"), options: .atomic)
    }

    /// The enclosing Git checkout of `path`, or the top folder below home, `$TMPDIR` or `/private/tmp`.
    static func project(of path: String, _ context: TidyContext) -> String {
        let roots = [context.temporary.path, "/private/tmp", context.home.path].filter {
            path.hasPrefix($0 + "/")
        }
        let root = roots.max { $0.count < $1.count } ?? "/"
        var folder = path
        while folder.count > root.count && folder != "/" {
            var info = stat()
            if lstat(folder + "/.git", &info) == 0 { return folder }
            folder = (folder as NSString).deletingLastPathComponent
        }
        guard let top = path.dropFirst(root.count).split(separator: "/").first else { return path }
        return (root == "/" ? "" : root) + "/" + top
    }
}
