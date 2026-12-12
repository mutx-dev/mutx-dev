import Darwin
import Foundation

/// Acts on plans. Everything that touches the disk or the process table can be replaced in tests.
struct TidyExecutor: Sendable {
    var rules: [any TidyRule]
    /// Holds the journal, `tidy.lock` and `status.json`.
    let directory: URL
    let journal: TidyJournal
    var census: @Sendable (_ bollard: Bool) async -> Liveness = { await Liveness.capture(bollard: $0) }
    var trash: @Sendable (URL) throws -> URL? = { url in
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        return result as URL?
    }

    init(rules: [any TidyRule] = TidyEngine.rules, directory: URL = TidyJournal.directory) {
        self.rules = rules
        self.directory = directory
        journal = directory == TidyJournal.directory ? .shared : TidyJournal(directory: directory)
    }

    /// Survey, then act on every automatic finding without asking. Purges expired grace items first.
    func tidy(trigger: TidyTrigger, context: TidyContext) async -> (TidySurvey, TidyRun) {
        let survey = await TidyEngine.survey(context, rules: rules)
        await publish(survey: survey, context: context)
        var run = TidyRun(id: Self.newID(), trigger: trigger, started: Date())
        do {
            guard let lock = try TidyLock(in: directory) else {
                run.skipped = [.init(finding: "", reason: "Another tidy is running.")]
                run.finished = Date()
                return (survey, run)
            }
            defer { withExtendedLifetime(lock) {} }
            _ = await journal.purge(graceHours: context.policy.graceHours, now: Date())
            if context.policy.automatic {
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
        let acted = Set(run.entries.map(\.original))
        await publish(
            survey: survey, remaining: survey.findings.filter { !acted.contains($0.path ?? "\u{0}") },
            run: run, context: context)
        return (survey, run)
    }

    /// Act on an approved plan. `attended` means a person approved these exact findings.
    func apply(_ plan: TidyPlan, trigger: TidyTrigger, attended: Bool, context: TidyContext) async -> TidyRun {
        var run = TidyRun(id: Self.newID(), trigger: trigger, started: Date())
        do {
            guard let lock = try TidyLock(in: directory) else {
                run.skipped = [.init(finding: "", reason: "Another tidy is running.")]
                run.finished = Date()
                return run
            }
            defer { withExtendedLifetime(lock) {} }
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

    /// Must hold the lock. Captures liveness once, fresh, then re-checks every item immediately before acting.
    private func act(_ plan: TidyPlan, _ started: TidyRun, attended: Bool, _ context: TidyContext) async
        -> TidyRun
    {
        var run = started
        let findings = TidyEngine.distinct(plan.findings)
        guard !findings.isEmpty else {
            run.finished = Date()
            return run
        }
        let summary = context.liveness.summary
        let fresh = TidyContext(
            home: context.home, temporary: context.temporary, now: Date(),
            liveness: await census(summary.bollard || summary.bollardProblem != nil),
            policy: context.policy.fresh(), projectFolders: context.projectFolders)
        do {
            try await journal.begin(run)
        } catch {
            run.skipped = findings.map {
                .init(finding: $0.id, reason: "MUTX couldn’t write its journal, so it changed nothing.")
            }
            run.finished = Date()
            return run
        }
        for finding in findings {
            do {
                try Task.checkCancellation()
                let entry = try await act(finding, run: run.id, attended: attended, fresh)
                run.entries.append(entry.0)
                try? await journal.record(entry.0, identity: entry.1, unattended: !attended)
            } catch is CancellationError {
                run.skipped.append(.init(finding: finding.id, reason: "Stopped before this item."))
            } catch {
                run.skipped.append(.init(finding: finding.id, reason: error.localizedDescription))
            }
        }
        run.finished = Date()
        try? await journal.finish(run)
        return run
    }

    private func act(
        _ finding: TidyFinding, run: String, attended: Bool, _ context: TidyContext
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
        guard finding.action.kind != .report else { throw Failure("Shown for coverage only. Nothing to do.") }
        if let url = finding.url {
            if let reason = context.blocker(for: url) { throw Failure(reason) }
        } else if finding.action.kind != .command {
            throw Failure("The finding has no path.")
        }
        try await rule.revalidate(finding, in: context)

        func entry(_ state: TidyEntry.State, original: String, trashed: String? = nil, restore: String? = nil)
            -> TidyEntry
        {
            TidyEntry(
                id: Self.newID(), run: run, rule: finding.rule, original: original, trashed: trashed,
                bytes: finding.bytes, date: Date(), state: state, restore: restore)
        }
        switch finding.action.kind {
        case .trash:
            guard let url = finding.url else { throw Failure("The finding has no path.") }
            try Fingerprint.verify(url, finding.fingerprint)
            let (fd, parent) = try openRoot(url.deletingLastPathComponent())
            defer { close(fd) }
            guard let target = try trash(url) else { return (entry(.trashed, original: url.path), nil) }
            var info = stat()
            guard lstat(target.path, &info) == 0 else { return (entry(.trashed, original: url.path), nil) }
            let identity = TidyJournal.Identity(
                device: Int64(info.st_dev), inode: UInt64(info.st_ino),
                changed: TidyJournal.nanoseconds(info.st_ctimespec), parentDevice: Int64(parent.device),
                parentInode: UInt64(parent.inode))
            return (entry(.trashed, original: url.path, trashed: target.path), identity)
        case .removeWorktree:
            guard let url = finding.url, let common = Self.directory(finding.action.arguments.first) else {
                throw Failure("The worktree finding is incomplete.")
            }
            try Fingerprint.verify(url, finding.fingerprint)
            let checkout = Git(at: url)
            let branch = try? await checkout.run(["symbolic-ref", "-q", "--short", "HEAD"], timeout: 30)
            let head = try await checkout.run(["rev-parse", "--verify", "HEAD"], timeout: 30)
            let start = [branch?.out, head.out].lazy.compactMap { $0 }
                .map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            guard let start else { throw Failure("MUTX couldn’t record the worktree’s branch or commit.") }
            // No --force: Git itself refuses worktrees with changes, untracked files or a lock.
            _ = try await Git(at: common).run(["worktree", "remove", url.path], timeout: 300)
            let restore = ["git", "-C", common.path, "worktree", "add", url.path, start].map(Self.quoted)
                .joined(separator: " ")
            return (entry(.removed, original: url.path, restore: restore), nil)
        case .pruneWorktrees:
            guard let common = Self.directory(finding.action.arguments.first) else {
                throw Failure("The prune finding has no repository.")
            }
            let hours = context.hours(for: rule)
            _ = try await Git(at: common).run(
                ["worktree", "prune", "--expire", "\(hours).hours.ago"], timeout: 120)
            return (entry(.removed, original: finding.path ?? common.path), nil)
        case .command:
            let arguments = finding.action.arguments
            guard Self.allowed(arguments, home: context.home.path) else {
                throw Failure("MUTX only runs commands on its own allowlist.")
            }
            let result = try await Command.run(
                arguments[0], Array(arguments.dropFirst()), in: URL(filePath: "/"),
                environment: [
                    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
                    "HOME": context.home.path, "LC_ALL": "C",
                ], timeout: 900, limit: 1024 * 1024)
            guard result.status == 0 else {
                throw Failure(
                    "\(URL(filePath: arguments[0]).lastPathComponent) exited with status \(result.status).")
            }
            return (entry(.removed, original: finding.path ?? arguments.joined(separator: " ")), nil)
        case .report:
            throw Failure("Shown for coverage only. Nothing to do.")
        }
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
                    guard let filter = options.popFirst(), filter.hasPrefix("until="), filter.count > 6,
                        !filter.contains(where: \.isWhitespace)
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
/// `pending` describes the last published survey minus what later runs acted on. `projects` groups those findings by
/// their enclosing Git checkout, or else by the top folder below home, `$TMPDIR` or `/private/tmp`; largest first.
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
    /// Rewrite `status.json` with fresh totals, plus the survey and run when given. Failures only cost freshness.
    func publish(
        survey: TidySurvey? = nil, remaining: [TidyFinding]? = nil, run: TidyRun? = nil, context: TidyContext
    ) async {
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
        if let run {
            status.lastRun = .init(
                id: run.id, trigger: run.trigger, date: run.finished ?? run.started, bytes: run.bytes,
                items: run.entries.count, skipped: run.skipped.count)
        }
        if let survey {
            let findings = (remaining ?? survey.findings).filter { $0.action.kind != .report }
            var pending = TidyStatus.Pending(surveyed: survey.date)
            for finding in findings {
                let automatic =
                    context.policy.automatic
                    && rules.first { $0.id == finding.rule }.map { context.policy.mode(for: $0) == .automatic }
                        == true
                if automatic {
                    pending.automaticBytes &+= finding.bytes
                } else {
                    pending.reviewBytes &+= finding.bytes
                    pending.reviewItems += 1
                }
            }
            status.pending = pending
            var projects: [String: Int64] = [:]
            for finding in findings {
                guard let path = finding.path else { continue }
                projects[Self.project(of: path, context), default: 0] &+= finding.bytes
            }
            status.projects = projects.map { TidyStatus.Project(path: $0.key, reclaimableBytes: $0.value) }
                .sorted { ($0.reclaimableBytes, $1.path) > ($1.reclaimableBytes, $0.path) }
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(status) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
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
