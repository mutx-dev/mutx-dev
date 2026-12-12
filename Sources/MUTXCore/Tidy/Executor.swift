import Darwin
import Foundation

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
    /// The time idle checks and plan age compare against.
    var clock: @Sendable () -> Date = { Date() }

    /// A plan older than this is refused: what it describes may have changed in ways no fingerprint shows.
    static let planSeconds: TimeInterval = 4 * 3600
    /// A census older than this is taken again before the next item.
    static let censusSeconds: TimeInterval = 30
    /// Time allowed to re-walk one target before acting on it.
    static let walkSeconds: TimeInterval = 120

    init(rules: [any TidyRule] = TidyEngine.rules, directory: URL = TidyJournal.directory) {
        self.rules = rules
        self.directory = directory
        journal = directory == TidyJournal.directory ? .shared : TidyJournal(directory: directory)
    }

    /// Survey, then act on every automatic finding without asking. Purges expired grace items first.
    func tidy(trigger: TidyTrigger, context: TidyContext) async -> (TidySurvey, TidyRun) {
        let survey = await TidyEngine.survey(context, rules: rules, seconds: TidyEngine.ruleSeconds)
        await publish(survey: survey, context: context)
        var run = TidyRun(id: Self.newID(), trigger: trigger, started: Date())
        do {
            guard let lock = try TidyLock(in: directory) else {
                run.skipped = [.init(finding: "", reason: "Another tidy is running.")]
                run.finished = Date()
                return (survey, run)
            }
            defer { withExtendedLifetime(lock) {} }
            if context.policy.automatic {
                _ = await journal.purge(graceHours: context.policy.graceHours, now: clock())
                let automatic = survey.findings.filter { finding in
                    rules.first { $0.id == finding.rule }.map { context.policy.mode(for: $0) == .automatic }
                        == true
                }
                run = await act(
                    TidyPlan(findings: automatic, created: context.now), run, attended: false, context)
            } else {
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
                run.skipped = [.init(finding: "", reason: "Another tidy is running.")]
                run.finished = Date()
                return run
            }
            defer { withExtendedLifetime(lock) {} }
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
    /// `censusSeconds` old. Writes an intent line before each action and stops if the journal can't be written.
    private func act(_ plan: TidyPlan, _ started: TidyRun, attended: Bool, _ context: TidyContext) async
        -> TidyRun
    {
        var run = started
        let findings = TidyEngine.distinct(plan.findings)
        func stop(_ remaining: ArraySlice<TidyFinding>, _ reason: String) -> TidyRun {
            run.skipped += remaining.map { .init(finding: $0.id, reason: reason) }
            run.finished = Date()
            return run
        }
        guard !findings.isEmpty else { return stop([], "") }
        guard clock().timeIntervalSince(plan.created) <= Self.planSeconds else {
            return stop(findings[...], "The plan is more than four hours old. Survey again before acting.")
        }
        let journalFailure = "MUTX couldn’t write its journal, so it stopped before this item."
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
            let id = Self.newID()
            do {
                try Task.checkCancellation()
                try await journal.intend(id, run: run.id, finding: finding.id)
            } catch is CancellationError {
                return stop(findings[index...], "Stopped before this item.")
            } catch {
                return stop(findings[index...], journalFailure)
            }
            do {
                let (entry, identity) = try await act(
                    finding, id: id, run: run.id, attended: attended, planned: plan.created, fresh)
                run.entries.append(entry)
                do {
                    try await journal.record(entry, identity: identity, unattended: !attended)
                } catch {
                    return stop(findings[(index + 1)...], journalFailure)
                }
            } catch {
                run.skipped.append(.init(finding: finding.id, reason: error.localizedDescription))
            }
        }
        run.finished = Date()
        try? await journal.finish(run)
        return run
    }

    private func act(
        _ finding: TidyFinding, id: String, run: String, attended: Bool, planned: Date, _ context: TidyContext
    ) async throws -> (TidyEntry, TidyJournal.Identity?) {
        guard let rule = rules.first(where: { $0.id == finding.rule }) else {
            throw Failure("MUTX doesn’t know the rule \(finding.rule).")
        }
        let mode = context.policy.mode(for: rule)
        guard mode != .off else { throw Failure("The rule is off.") }
        if !attended {
            guard context.policy.automatic else { throw Failure("Automatic tidying is off.") }
            guard mode == .automatic else { throw Failure("This rule needs a person to review it.") }
        }
        let kind = finding.action.kind
        guard kind != .report else { throw Failure("Shown for coverage only. Nothing to do.") }
        guard ((rule as? any TidyActionKinds)?.actions ?? [.trash]).contains(kind) else {
            throw Failure("The rule \(rule.id) doesn’t propose this kind of action.")
        }
        if let url = finding.url {
            if let reason = context.blocker(for: url) { throw Failure(reason) }
            if kind == .trash || kind == .removeWorktree {
                guard Self.inside(url, rule.territory(in: context)) else {
                    throw Failure("It’s outside the folders the rule \(rule.id) looks after.")
                }
            }
        } else if kind != .command && kind != .pruneWorktrees {
            throw Failure("The finding has no path.")
        }
        try await rule.revalidate(finding, in: context)

        func entry(_ state: TidyEntry.State, original: String, trashed: String? = nil, restore: String? = nil)
            -> TidyEntry
        {
            TidyEntry(
                id: id, run: run, rule: finding.rule, original: original, trashed: trashed,
                bytes: finding.bytes, date: Date(), state: state, restore: restore)
        }
        let hours = context.hours(for: rule)
        switch kind {
        case .trash:
            guard let url = finding.url else { throw Failure("The finding has no path.") }
            try Fingerprint.verify(url, finding.fingerprint)
            try settled(url, hours: hours, planned: planned)
            let (fd, parent) = try openRoot(url.deletingLastPathComponent())
            defer { close(fd) }
            guard let target = try trash(url) else { return (entry(.trashed, original: url.path), nil) }
            let (folder, bin) = try openRoot(target.deletingLastPathComponent())
            defer { close(folder) }
            var info = stat()
            guard fstatat(folder, target.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                return (entry(.trashed, original: url.path), nil)
            }
            // Something may have replaced the item between the checks and the move.
            guard finding.fingerprint.hasPrefix("\(info.st_dev):\(info.st_ino):") else {
                guard
                    renameatx_np(
                        folder, target.lastPathComponent, fd, url.lastPathComponent, UInt32(RENAME_EXCL)) == 0
                else { throw Failure("It changed while MUTX moved it. It’s in Trash at \(target.path).") }
                throw Failure("It changed while MUTX moved it, so MUTX put it back.")
            }
            let identity = TidyJournal.Identity(
                device: Int64(info.st_dev), inode: UInt64(info.st_ino), parentDevice: Int64(parent.device),
                parentInode: UInt64(parent.inode), trashDevice: Int64(bin.device), trashInode: UInt64(bin.inode)
            )
            return (entry(.trashed, original: url.path, trashed: target.path), identity)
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
            try await Self.requireOnlyRegenerableIgnoredFiles(checkout)
            let head = Self.line(try await checkout.run(["rev-parse", "--verify", "HEAD"], timeout: 30).out)
            let branch = (try? await checkout.run(["symbolic-ref", "-q", "--short", "HEAD"], timeout: 30))
                .flatMap { Self.line($0.out) }
            guard let head, !head.isEmpty else { throw Failure("MUTX couldn’t record the worktree’s commit.") }
            let repository = Git(at: common)
            var start = head
            if let branch, !branch.isEmpty {
                start = branch
            } else {
                // A detached HEAD's commits live only in the worktree's reflog, which removal deletes. Pin them so
                // garbage collection keeps them and the restore line keeps working.
                _ = try await repository.run(["update-ref", "refs/mutx/" + id, head], timeout: 30)
            }
            // No --force: Git refuses worktrees with changes, untracked files or a lock. Not cancellable and no
            // time limit, because stopping Git halfway leaves a partly deleted worktree.
            _ = try await Task.detached {
                try await repository.run(["worktree", "remove", url.path], timeout: .infinity)
            }.value
            let restore = ["git", "-C", common.path, "worktree", "add", url.path, start].map(Self.quoted)
                .joined(separator: " ")
            return (entry(.removed, original: url.path, restore: restore), nil)
        case .pruneWorktrees:
            guard let common = Self.directory(finding.action.arguments.first),
                try await Self.commonDirectory(Git(at: common)) == StorageLocation.physical(common).path
            else { throw Failure("The prune finding doesn’t name a repository’s Git folder.") }
            _ = try await Git(at: common).run(
                ["worktree", "prune", "--expire", "\(hours).hours.ago"], timeout: 120)
            return (entry(.removed, original: Self.original(finding)), nil)
        case .command:
            let arguments = finding.action.arguments
            guard Self.allowed(arguments, home: context.home.path) else {
                throw Failure("MUTX only runs commands on its own allowlist.")
            }
            if arguments.count == 4, arguments[1] == "simctl", UUID(uuidString: arguments[3]) != nil {
                try await Self.requireShutDown(arguments[3], home: context.home)
            }
            let result = try await Command.run(
                arguments[0], Array(arguments.dropFirst()), in: URL(filePath: "/"),
                environment: Self.environment(context.home), timeout: 900, limit: 1024 * 1024)
            guard result.status == 0 else {
                throw Failure(
                    "\(URL(filePath: arguments[0]).lastPathComponent) exited with status \(result.status).")
            }
            return (entry(.removed, original: Self.original(finding)), nil)
        case .report:
            throw Failure("Shown for coverage only. Nothing to do.")
        }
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

    /// Ignored files are deleted by `git worktree remove` with no way back. Only regenerable ones may be.
    private static func requireOnlyRegenerableIgnoredFiles(_ checkout: Git) async throws {
        let status = try await checkout.run(
            ["status", "--porcelain=v1", "-z", "--ignored=matching", "--untracked-files=all"], timeout: 120)
        guard !status.truncated else { throw Failure("MUTX couldn’t read the worktree’s status.") }
        for record in status.out.split(separator: 0) {
            let line = String(decoding: record, as: UTF8.self)
            guard line.hasPrefix("!! ") else { throw Failure("The worktree has changes or untracked files.") }
            let parts = line.dropFirst(3).split(separator: "/")
            guard parts.contains(where: { regenerable.contains($0.lowercased()) }) || parts.last == ".DS_Store"
            else {
                throw Failure("The worktree has ignored files Git would delete for good: \(line.dropFirst(3)).")
            }
        }
    }

    private static let regenerable: Set<String> = [
        "node_modules", ".build", "target", ".venv", "venv", "dist", "build", ".next", ".nuxt", ".turbo",
        "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache", ".gradle", "deriveddata", ".cache",
        "coverage",
    ]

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

    private static func environment(_ home: URL) -> [String: String] {
        [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin", "HOME": home.path,
            "LC_ALL": "C",
        ]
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
        case "/opt/homebrew/bin/uv", home + "/.local/bin/uv":
            return rest == ["cache", "prune"]
        case "/opt/homebrew/bin/npm", "/usr/local/bin/npm":
            return rest == ["cache", "verify"]
        default:
            return false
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
///   "lastRun": { "id": "…", "trigger": "scheduled", "date": "…", "bytes": 0, "items": 0, "skipped": 0 } | absent,
///   "pending": { "surveyed": "…" | absent, "automaticBytes": 0, "reviewBytes": 0, "reviewItems": 0 },
///   "projects": [ { "path": "/…", "reclaimableBytes": 0 } ] }
/// ```
///
/// `pending` describes the last published survey minus what later runs acted on (kept in `pending.json`).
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
    }
    package struct Pending: Codable, Sendable, Equatable {
        package var surveyed: Date?
        package var automaticBytes: Int64 = 0
        package var reviewBytes: Int64 = 0
        package var reviewItems = 0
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
                items: run.entries.count, skipped: run.skipped.count)
            let acted = Set(run.entries.map(\.original))
            pending?.findings.removeAll { acted.contains(Self.original($0)) }
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let pending {
            var totals = TidyStatus.Pending(surveyed: pending.surveyed)
            var projects: [String: Int64] = [:]
            for finding in pending.findings {
                let automatic =
                    context.policy.automatic
                    && rules.first { $0.id == finding.rule }.map { context.policy.mode(for: $0) == .automatic }
                        == true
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
