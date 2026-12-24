import CryptoKit
import Darwin
import Foundation
import MUTXSystem

/// Declares which action kinds a rule's findings may carry. The executor refuses any other kind, so a plan can't pair
/// a rule with an action it never proposes. Rules that don't conform may only trash.
package protocol TidyActionKinds {
    var actions: Set<TidyAction.Kind> { get }
}

/// The number of targets considered so far, including skips. Contains no file names.
package typealias MoveProgress = @Sendable (_ completed: Int, _ total: Int) async -> Void

/// Acts on plans. Everything that touches the disk or the process table can be replaced in tests.
struct TidyExecutor: Sendable {
    var rules: [any TidyRule]
    var progress: MoveProgress?
    /// Holds the journal, `tidy.lock`, `approvals.json`, `pending.json` and `status.json`.
    let directory: URL
    let journal: TidyJournal
    var census: (@Sendable (_ bollard: Bool) async -> Liveness)?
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
    /// Linked worktrees removed at once.
    var workers = 8
    /// Where items that rebuild themselves go to be deleted for good. Nil moves them to Trash like everything else.
    var purge: PurgeFolder?
    /// `renameatx_np`, for moves into and out of the purge folder.
    var rename: @Sendable (_ from: Int32, _ name: String, _ to: Int32, _ newName: String) -> Int32 = {
        renameatx_np($0, $1, $2, $3, UInt32(RENAME_EXCL))
    }

    /// A plan older than this is refused: what it describes may have changed in ways no fingerprint shows.
    static let planSeconds: TimeInterval = 4 * 3600
    static let journalProblem = "MUTX couldn’t write its journal, so it stopped before this item."
    /// A census older than this is taken again before the next item. Bollard's workloads are read this often too.
    static let censusSeconds: TimeInterval = 30
    /// Developer outputs are proved a batch at a time, four at once, then share a census taken after the batch's
    /// last proof. The batch stops growing after `proofSeconds`. A census serves it for `recheckSeconds`, about as
    /// long as one census per output used to take on a busy Mac, and the next output then gets a new one. Proofs are
    /// used for `proofLife` from the batch's start, as long as one used to wait for the census and Bollard. An older
    /// one is proved again. Browser caches share a census for `recheckSeconds` too.
    static let proofBatch = 256
    static let proofSeconds: TimeInterval = 3
    static let proofLife: TimeInterval = 10
    static let recheckSeconds: TimeInterval = 2
    /// Time allowed to re-walk one target before acting on it.
    static let walkSeconds: TimeInterval = 120
    /// A worktree folder younger than this may still be in the middle of being set up.
    static let youngSeconds: TimeInterval = 3600
    /// These actions require a new, explicit MOAB selection each time. A saved approval is insufficient.
    static let manualActions: [String: TidyAction.Kind] = [
        "developer-outputs": .trash, "developer-caches": .trash, "developer-worktrees": .removeWorktree,
        VerifiedCheckout.ruleID: .trash, "personal-media": .trash, "browser-caches": .trash,
        MacAppRule.ruleID: .trash, CopyReviewRule.ruleID: .trash,
    ]

    static func planProblem(created: Date, at now: Date) -> String? {
        let age = now.timeIntervalSince(created)
        guard age >= -60 else { return "The plan’s date is in the future. Survey again before acting." }
        guard age <= planSeconds else {
            return "The plan is more than four hours old. Survey again before acting."
        }
        return nil
    }

    init(
        rules: [any TidyRule] = TidyEngine.rules, directory: URL = TidyJournal.directory,
        helper: any SystemHelping = SystemHelperClient.live
    ) {
        self.rules = rules
        self.directory = directory
        self.helper = helper
        journal =
            directory == TidyJournal.directory ? .shared : TidyJournal(directory: directory)
        purge = PurgeFolder(url: directory.appending(path: "Purge", directoryHint: .isDirectory))
    }

    /// True when acting deletes `finding` for good instead of moving it to Trash, unless the person keeps everything
    /// in Trash: what rebuilds itself, what a tool builds or downloads again, and a clean worktree Git can check out
    /// again. These hold most of the small files that make Trash slow, so scheduled runs delete them too. An item the
    /// purge folder can't take, such as one on another volume, goes to Trash.
    static func removesForGood(
        _ finding: TidyFinding, rule: any TidyRule, policy: TidyPolicy
    ) -> Bool {
        guard finding.rule == rule.id else { return false }
        // The system helper has no Trash to use.
        if finding.action.kind == .system { return true }
        guard !policy.keepInTrash else { return false }
        switch finding.action.kind {
        case .removeWorktree: return finding.rebuilds == true
        case .trash:
            guard rule.group != .worktrees else { return false }
            if rule.safety == .regenerable, manualActions[rule.id] == nil { return true }
            return rule.safety != .irreplaceable || rule is DeveloperOutputRule
        default: return false
        }
    }

    /// Reuse the requested activity sources and the policy that authorized the scan. One stat at
    /// the point of action catches both atomic saves and in-place edits without decoding JSON per item.
    private struct Permission: Sendable {
        let file: URL
        let revision: TidyPolicy.Revision
        let bollard: Bool

        init(_ context: TidyContext, file: URL) {
            self.file = file
            revision = context.policy.revision ?? TidyPolicy.Revision(file)
            let summary = context.liveness.summary
            bollard = summary.bollard || summary.bollardProblem != nil
        }

        var problem: String? {
            if Task.isCancelled { return "Stopped before this item." }
            guard revision != .unreadable, TidyPolicy.Revision(file) == revision else {
                return "Cleanup settings changed or couldn’t be read. Check again before cleaning up."
            }
            return nil
        }

        func activityProblem(_ context: TidyContext) -> String? {
            let summary = context.liveness.summary
            guard summary.complete else { return "MUTX couldn’t check every process, so it changed nothing." }
            guard !bollard || (summary.bollard && summary.bollardProblem == nil) else {
                return "MUTX couldn’t check Bollard workloads."
            }
            return nil
        }
    }

    /// Survey, then act on every automatic finding without asking. Purges expired grace items first.
    func tidy(trigger: TidyTrigger, context: TidyContext) async -> (TidySurvey, TidyRun) {
        let permission = Permission(context, file: policyFile)
        let scheduled = rules.filter { Self.manualActions[$0.id] == nil }
        let survey = await TidyEngine.survey(context, rules: scheduled, seconds: TidyEngine.ruleSeconds)
        await publish(survey: survey, context: context)
        var run = TidyRun(id: Self.newID(), trigger: trigger, started: Date())
        do {
            guard let lock = try TidyLock(in: directory) else {
                run.skipped = [.busy]
                run.finished = Date()
                return (survey, run)
            }
            defer { withExtendedLifetime(lock) {} }
            await reconcileLocked()
            let fresh = await refreshed(context, bollard: permission.bollard)
            let captured = Date()
            if let reason = permission.activityProblem(context) ?? permission.activityProblem(fresh)
                ?? permission.problem
            {
                run.skipped = [.init(finding: "", reason: reason)]
                run.finished = Date()
            } else if context.policy.automatic {
                // Trash gives space back only when it is emptied, so a purge's effect is recorded with the run.
                let before = space(context.home)
                let shorter = Dictionary(
                    scheduled.compactMap { rule in rule.graceHours.map { (rule.id, $0) } },
                    uniquingKeysWith: min)
                let purged = await journal.purge(
                    graceHours: context.policy.graceHours, now: clock(), shorter: shorter,
                    permitted: { permission.problem == nil })
                if purged.items > 0 {
                    let after = space(context.home)
                    let freed = before.flatMap { before in after.map { $0.free - before.free } } ?? 0
                    run.purge = .init(items: purged.items, promised: purged.promised, freed: freed)
                }
                let automatic = survey.candidates.filter { finding in
                    scheduled.first { $0.id == finding.rule }.map {
                        context.policy.unattendedMode(for: $0) == .automatic
                    } == true && context.policy.held(finding) == nil
                }
                run = await act(
                    TidyPlan(findings: automatic, created: context.now), run, attended: false, fresh,
                    permission: permission, captured: captured)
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
        let permission = Permission(context, file: policyFile)
        var run = TidyRun(id: Self.newID(), trigger: trigger, started: Date())
        do {
            guard let lock = try TidyLock(in: directory) else {
                run.skipped = [.busy]
                run.finished = Date()
                return run
            }
            defer { withExtendedLifetime(lock) {} }
            await reconcileLocked()
            let attended =
                trigger == .manual || ([.cli, .mcp].contains(trigger) && consumeApproval(of: plan.id))
            run = await act(plan, run, attended: attended, context, permission: permission)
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
    private func act(
        _ plan: TidyPlan, _ started: TidyRun, attended: Bool, _ context: TidyContext,
        permission: Permission, captured: Date = .distantPast
    ) async -> TidyRun {
        let activity = Activity(self, context, captured: captured, bollard: permission.bollard)
        return await Self.unbound {
            await acting(plan, started, attended: attended, context, permission: permission, activity)
        }
    }

    /// Runs `body` with no survey cache or disk index bound, so every check reads the disk itself.
    static func unbound<T>(_ body: () async throws -> T) async rethrows -> T {
        try await SurveyCache.$current.withValue(nil) {
            try await DiskIndex.$current.withValue(nil) {
                try await SharedIndex.$current.withValue(nil) { try await body() }
            }
        }
    }

    private func acting(
        _ plan: TidyPlan, _ started: TidyRun, attended: Bool, _ context: TidyContext,
        permission: Permission, _ activity: Activity
    ) async -> TidyRun {
        var run = started
        // Check before measuring the paths, including when a headless client presents an approved plan.
        let selected = plan.findings.filter { finding in
            guard let kind = Self.manualActions[finding.rule] else { return true }
            guard started.trigger == .manual, attended, finding.action.kind == kind,
                rules.contains(where: { $0.id == finding.rule })
            else {
                run.skipped.append(
                    .init(finding: finding.id, reason: "Review and select this item in the app first."))
                return false
            }
            return true
        }
        var findings = TidyEngine.distinct(selected)
        if findings.first?.rule == MacAppRule.ruleID {
            // Cache ownership is proved from the installed bundle. Check its cache before moving the app.
            findings.sort { $0.url?.pathExtension != "app" && $1.url?.pathExtension == "app" }
        }
        // Worktrees, and items whose checks need no census of their own, are removed several at once, so each of the
        // two goes together. Pruning checks that a repository's worktree records are as the plan found them, which
        // removing one changes, so it goes first.
        func batch(_ finding: TidyFinding) -> Int {
            switch finding.action.kind {
            case .pruneWorktrees: 0
            case .removeWorktree: 1
            case .trash where purge != nil && purgesAlone(finding, context.policy): 2
            default: 3
            }
        }
        let batches = Dictionary(grouping: findings, by: batch)
        findings = (0...3).flatMap { batches[$0] ?? [] }
        func stop(_ remaining: ArraySlice<TidyFinding>, _ reason: String) -> TidyRun {
            run.skipped += remaining.map { .init(finding: $0.id, reason: reason) }
            run.finished = Date()
            return run
        }
        let problem =
            Self.planProblem(created: plan.created, at: clock())
            ?? permission.activityProblem(context) ?? permission.problem
        if let problem, findings.isEmpty {
            run.skipped.append(.init(finding: "", reason: problem))
        }
        if problem == nil, !findings.isEmpty {
            // What each item frees, for items the plan didn't measure, so the run can say what it promised.
            await progress?(0, findings.count)
            if !Task.isCancelled { findings = await TidyEngine.freeable(findings) }
        }
        if findings.isEmpty || problem != nil || Task.isCancelled {
            // Keep the receipt even when settings changed or the run was cancelled during a purge.
            let stopped = stop(findings[...], problem ?? "Stopped before this item.")
            if stopped.purge != nil { try? await journal.begin(stopped) }
            return stopped
        }
        if let before = space(context.home) { run.space = .init(before: before) }
        do { try await journal.begin(run) } catch { return stop(findings[...], Self.journalProblem) }
        var nextProgress = ContinuousClock.now
        let bins = purge.map { PurgeBins($0, run: run.id) }
        defer { bins?.close() }
        let together = [1, 2].compactMap { kind -> Range<Int>? in
            guard let count = batches[kind]?.count else { return nil }
            let start = (0..<kind).reduce(0) { $0 + (batches[$1]?.count ?? 0) }
            return start..<start + count
        }
        for (index, finding) in findings.enumerated() {
            if let range = together.first(where: { $0.contains(index) }) {
                guard index == range.lowerBound else { continue }
                let end = range.upperBound
                if let reason = await removeTogether(
                    findings[range], of: findings.count, into: &run, attended: attended, plan: plan,
                    permission: permission, activity, bins: bins)
                {
                    run = stop(findings[end...], reason)
                    break
                }
                continue
            }
            if let progress, index > 0, .now >= nextProgress {
                await progress(index, findings.count)
                nextProgress = .now.advanced(by: .milliseconds(150))
            }
            if Task.isCancelled {
                run = stop(findings[index...], "Stopped before this item.")
                break
            }
            let fresh = await activity.context(within: Self.censusSeconds)
            if let reason = Self.planProblem(created: plan.created, at: clock()) {
                run = stop(findings[index...], reason)
                break
            }
            if let reason = permission.activityProblem(fresh) {
                run = stop(findings[index...], reason)
                break
            }
            if Task.isCancelled {
                run = stop(findings[index...], "Stopped before this item.")
                break
            }
            if let output = rules.first(where: { $0.id == finding.rule }) as? DeveloperOutputRule,
                await activity.proof(of: finding) == nil
            {
                await prove(findings[index...], with: output, in: fresh, activity)
            }
            let id = Self.newID()
            do {
                let (entry, identity, admin) = try await act(
                    finding, id: id, run: run.id, attended: attended, planned: plan.created,
                    permission: permission, fresh, activity, bins: bins)
                run.entries.append(entry)
                do {
                    try await journal.record(entry, identity: identity, unattended: !attended, admin: admin)
                } catch {
                    return stop(findings[(index + 1)...], Self.journalProblem)
                }
            } catch let refusal as Stopped {
                run = stop(findings[index...], refusal.reason)
                break
            } catch is JournalFailure {
                return stop(findings[index...], Self.journalProblem)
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
        if let purge, case let approved = await journal.purgeable(run: run.id), !approved.isEmpty {
            // The space comes back as the purge folder is emptied, after the run. Record what stayed and the volume
            // again then.
            let (finished, journal, space, home) = (run, journal, space, context.home)
            await Purger.shared.start(
                purge.url.appending(path: run.id, directoryHint: .isDirectory), in: purge.url,
                approved: approved,
                qos: attended ? .userInitiated : .utility
            ) { left in
                try? await journal.purged(run: finished.id, left: left)
                var emptied = finished
                guard emptied.space != nil, let after = space(home) else { return }
                emptied.space?.after = after
                try? await journal.finish(emptied)
            }
        }
        if !Task.isCancelled { await progress?(findings.count, findings.count) }
        return run
    }

    private enum Removal: Sendable {
        case removed, skipped(TidyRun.Skip), stopped(String)
    }

    /// Items `act` deletes for good after checks that need no process census of their own.
    private func purgesAlone(_ finding: TidyFinding, _ policy: TidyPolicy) -> Bool {
        guard let rule = rules.first(where: { $0.id == finding.rule }), rule.group != .worktrees,
            !(rule is DeveloperOutputRule), !(rule is MacAppRule), !(rule is BrowserCacheRule),
            !(rule is CopyReviewRule), rule.id != "personal-media", rule.id != VerifiedCheckout.ruleID
        else { return false }
        return Self.removesForGood(finding, rule: rule, policy: policy)
    }

    /// Removes items `workers` at once: each spends most of its time waiting for Git and the disk.
    /// Every one is checked and journaled exactly as if it were alone. Returns why the run must stop, if it must.
    /// What was already under way then still finishes and is recorded.
    private func removeTogether(
        _ findings: ArraySlice<TidyFinding>, of total: Int, into run: inout TidyRun, attended: Bool,
        plan: TidyPlan, permission: Permission, _ activity: Activity, bins: PurgeBins?
    ) async -> String? {
        let runID = run.id
        let locks = RepositoryLocks(directory)
        var reason: String?
        var done = findings.startIndex
        var rest = findings
        await withTaskGroup(of: (TidyFinding, TidyEntry?, Removal).self) { group in
            func start() async {
                guard reason == nil, let finding = rest.first else { return }
                let fresh = await activity.context(within: Self.censusSeconds)
                reason =
                    Task.isCancelled
                    ? "Stopped before this item."
                    : Self.planProblem(created: plan.created, at: clock()) ?? permission.activityProblem(fresh)
                guard reason == nil else { return }
                rest = rest.dropFirst()
                group.addTask {
                    let id = Self.newID()
                    do {
                        let (entry, identity, admin) = try await act(
                            finding, id: id, run: runID, attended: attended, planned: plan.created,
                            permission: permission, fresh, activity, bins: bins, locks: locks)
                        do {
                            try await journal.record(
                                entry, identity: identity, unattended: !attended, admin: admin)
                        } catch { return (finding, entry, .stopped(Self.journalProblem)) }
                        return (finding, entry, .removed)
                    } catch let refusal as Stopped {
                        return (finding, nil, .stopped(refusal.reason))
                    } catch is JournalFailure {
                        return (finding, nil, .stopped(Self.journalProblem))
                    } catch let error as Attempted {
                        let text = error.underlying.localizedDescription
                        try? await journal.settle(id, reason: text, failed: true)
                        return (finding, nil, .skipped(.init(finding: finding.id, reason: text)))
                    } catch {
                        return (
                            finding, nil,
                            .skipped(.init(finding: finding.id, reason: error.localizedDescription))
                        )
                    }
                }
            }
            for _ in 0..<workers { await start() }
            var nextProgress = ContinuousClock.now
            while let (finding, entry, result) = await group.next() {
                if let entry { run.entries.append(entry) }
                switch result {
                case .removed: break
                case .skipped(let skip): run.skipped.append(skip)
                case .stopped(let why):
                    reason = reason ?? why
                    if entry == nil { run.skipped.append(.init(finding: finding.id, reason: why)) }
                }
                done += 1
                if let progress, .now >= nextProgress {
                    await progress(done, total)
                    nextProgress = .now.advanced(by: .milliseconds(150))
                }
                await start()
            }
        }
        if let reason { run.skipped += rest.map { .init(finding: $0.id, reason: reason) } }
        return reason
    }

    private func refreshed(_ context: TidyContext, bollard: Bool) async -> TidyContext {
        await Activity(self, context, captured: .distantPast, bollard: bollard).context(within: 0)
    }

    /// Proves the next developer outputs together, then takes the one census their final liveness checks share.
    /// A proof runs Git and reads the project, so four run at once. The census comes after the last of them, as it
    /// did when each output had its own.
    private func prove(
        _ upcoming: ArraySlice<TidyFinding>, with rule: DeveloperOutputRule, in context: TidyContext,
        _ activity: Activity
    ) async {
        let batch = upcoming.prefix { $0.rule == rule.id }.prefix(Self.proofBatch).map(WorktreeState.stripped)
        let began = Date()
        let end = began.addingTimeInterval(Self.proofSeconds)
        var users = [String: Result<[URL], any Error>]()
        await withTaskGroup(of: (String, Result<[URL], any Error>).self) { group in
            var rest = batch[...]
            func start() {
                guard let finding = rest.first, users.isEmpty || Date() < end, !Task.isCancelled else { return }
                rest = rest.dropFirst()
                group.addTask {
                    do {
                        return (finding.id, .success(try await rule.validateForMove(finding, in: context)))
                    } catch {
                        return (finding.id, .failure(error))
                    }
                }
            }
            for _ in 0..<4 { start() }
            while let (id, result) = await group.next() {
                users[id] = result
                start()
            }
        }
        guard !Task.isCancelled else { return }
        await activity.share(users, since: began)
    }

    /// A developer output's proof with the census taken after it.
    private struct Proof: Sendable {
        let users: Result<[URL], any Error>
        let census: TidyContext
    }

    /// A run's census of every process. The loop takes a new one every `censusSeconds`. An item's final check reads
    /// everything again, except that developer outputs proved together share the census taken after their proofs.
    /// Bollard takes seconds to answer, so the loop's and the shared census reuse its workloads for `censusSeconds`.
    private actor Activity {
        private let executor: TidyExecutor
        private let bollard: Bool
        private var context: TidyContext
        private var captured: Date
        private var workloads: (result: Result<BollardActivity, any Error>, read: Date)?
        private var proofs = [String: Result<[URL], any Error>]()
        private var proved = Date.distantPast
        private var shared: (census: TidyContext, captured: Date)?
        private var current: Task<TidyContext, Never>?
        private var upcoming: Task<TidyContext, Never>?

        init(_ executor: TidyExecutor, _ context: TidyContext, captured: Date, bollard: Bool) {
            self.executor = executor
            self.context = context
            self.captured = captured
            self.bollard = bollard
        }

        /// The loop's context, at most `seconds` old. Zero always reads the processes and Bollard again.
        func context(within seconds: TimeInterval) async -> TidyContext {
            if seconds > 0, Date().timeIntervalSince(captured) <= seconds { return context }
            context = await capture(reusingWorkloads: seconds > 0)
            captured = Date()
            return context
        }

        /// A census started after this call. Callers waiting at the same time share one.
        func latest() async -> TidyContext {
            if let upcoming { return await upcoming.value }
            let running = current
            let task = Task {
                _ = await running?.value
                // From here on a caller needs a later census than this one.
                current = upcoming
                upcoming = nil
                return await capture(reusingWorkloads: true)
            }
            upcoming = task
            return await task.value
        }

        func share(_ users: [String: Result<[URL], any Error>], since began: Date) async {
            shared = nil
            proofs = users
            proved = began
            shared = (await capture(reusingWorkloads: true), Date())
        }

        /// Nil once the batch is older than `proofLife`. Takes a new census when the shared one is older than
        /// `recheckSeconds`, so every census still follows the proofs it serves.
        func proof(of finding: TidyFinding) async -> Proof? {
            guard let users = proofs[finding.id],
                Date().timeIntervalSince(proved) <= TidyExecutor.proofLife
            else { return nil }
            if let shared, Date().timeIntervalSince(shared.captured) <= TidyExecutor.recheckSeconds {
                return Proof(users: users, census: shared.census)
            }
            let census = await capture(reusingWorkloads: true)
            shared = (census, Date())
            return Proof(users: users, census: census)
        }

        private func capture(reusingWorkloads: Bool) async -> TidyContext {
            let liveness: Liveness
            if let census = executor.census {
                liveness = await census(bollard)
            } else if !bollard {
                liveness = await Liveness.capture(bollard: false)
            } else if reusingWorkloads, let workloads,
                Date().timeIntervalSince(workloads.read) <= TidyExecutor.censusSeconds
            {
                liveness = Liveness.combine(Liveness.census(), workloads.result)
            } else {
                let read = Date()
                async let result = BollardActivity.result()
                let census = Liveness.census()
                workloads = (await result, read)
                liveness = Liveness.combine(census, workloads?.result)
            }
            return TidyContext(
                home: context.home, temporary: context.temporary, now: executor.clock(), liveness: liveness,
                policy: context.policy.fresh(), projectFolders: context.projectFolders)
        }
    }

    /// Local Git checks and online verification can outlast the first census. Use the original Bollard
    /// preference even if a subsequent census failed to include it.
    @discardableResult
    private func recheckActivity(
        _ urls: [URL], permission: Permission, _ activity: Activity, shared: TidyContext? = nil
    ) async throws
        -> TidyContext
    {
        try Task.checkCancellation()
        let fresh: TidyContext
        if let shared { fresh = shared } else { fresh = await activity.context(within: 0) }
        try Task.checkCancellation()
        if let reason = permission.activityProblem(fresh) { throw Stopped(reason: reason) }
        for url in urls {
            if let reason = fresh.blocker(for: url) { throw Failure(reason) }
        }
        return fresh
    }

    /// The journal couldn't record an intent, so nothing was done and the run must stop.
    private struct JournalFailure: Error {}
    private struct Stopped: Error {
        let reason: String
    }
    /// The action was started after its intent was recorded, then failed. Anything else is a refusal.
    private struct Attempted: Error {
        let underlying: any Error
    }

    /// Checks everything, records the intent, then acts. Errors thrown after the intent are wrapped in `Attempted`.
    private func act(
        _ finding: TidyFinding, id: String, run: String, attended: Bool, planned: Date, permission: Permission,
        _ context: TidyContext, _ activity: Activity, bins: PurgeBins?, locks: RepositoryLocks? = nil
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
        // Keep the original parent as well as the item across Git, network and process checks.
        let reviewed: TidyJournal.Spot?
        if let url = finding.url, kind == .trash || kind == .removeWorktree {
            guard let spot = TidyJournal.Spot(url) else { throw Failure("It changed after MUTX found it.") }
            try Fingerprint.verify(url, finding.fingerprint)
            reviewed = spot
        } else {
            reviewed = nil
        }
        let stripped = WorktreeState.stripped(finding)
        let outputUsers: [URL]
        var outputCensus: TidyContext?
        if let output = rule as? DeveloperOutputRule {
            if let proof = await activity.proof(of: stripped) {
                outputUsers = try proof.users.get()
                outputCensus = proof.census
            } else {
                outputUsers = try await output.validateForMove(stripped, in: context)
            }
        } else {
            outputUsers = []
            try await rule.revalidate(stripped, in: context)
        }

        let repository: TidyEntry.Repository?
        if finding.rule == VerifiedCheckout.ruleID, kind == .trash {
            let args = finding.action.arguments
            guard args.count == 4, let repo = GitHubRepo.components(of: args[0] + "/" + args[1]),
                !args[2].isEmpty, !args[2].contains(":"), args[3].isObjectID
            else { throw Failure("MUTX couldn’t record a verified repository and commit.") }
            repository = .init(owner: repo.owner, name: repo.name, branch: args[2], head: args[3])
        } else {
            repository = nil
        }
        func entry(
            _ state: TidyEntry.State, original: String, trashed: String? = nil, restore: String? = nil,
            worktree: TidyEntry.Worktree? = nil
        )
            -> TidyEntry
        {
            TidyEntry(
                id: id, run: run, rule: finding.rule, original: original, trashed: trashed,
                bytes: finding.bytes, date: Date(), state: state, restore: restore, freeable: finding.promised,
                worktree: worktree, repository: repository)
        }
        func intend(
            target: TidyJournal.Spot? = nil, admin: TidyJournal.Spot? = nil, common: URL? = nil,
            restore: String? = nil, worktree: TidyEntry.Worktree? = nil, purge: URL? = nil
        ) async throws {
            try Task.checkCancellation()
            if let reason = Self.planProblem(created: planned, at: clock()) { throw Failure(reason) }
            let intent = TidyJournal.Intent(
                id: id, run: run, finding: finding.id, rule: finding.rule, bytes: finding.bytes,
                unattended: !attended, target: target, admin: admin, common: common?.path, restore: restore,
                freeable: finding.promised, worktree: worktree, repository: repository, purge: purge?.path)
            try await recordIntent(intent, permission: permission)
        }
        let hours = context.hours(for: rule)
        switch kind {
        case .trash:
            guard let url = finding.url, let spot = reviewed else { throw Failure("The finding has no path.") }
            try Fingerprint.verify(url, finding.fingerprint)
            let cutoff = repository == nil ? planned : min(planned, finding.lastActivity ?? planned)
            if repository != nil {
                try await recheckActivity([url], permission: permission, activity)
            } else if rule.id == "personal-media" {
                let media = rule as? PersonalMediaRule
                let urls = media?.activityTargets(for: url, in: context) ?? [url]
                let fresh = try await recheckActivity(urls, permission: permission, activity)
                // Project markers beside a selected track don't affect its fingerprint or contents.
                try await media?.revalidate(finding, in: fresh)
            } else if let copies = rule as? CopyReviewRule {
                let urls = copies.activityTargets(for: finding, in: context)
                guard !urls.isEmpty else { throw Failure("Review these files again.") }
                let fresh = try await recheckActivity(urls, permission: permission, activity)
                try await copies.revalidate(finding, in: fresh)
            } else if rule is MacAppRule || rule is BrowserCacheRule {
                // App ownership checks need process names too, including apps with no open cache handles.
                // A browser cache rebuilds itself, so caches checked within `recheckSeconds` share a census.
                let recent =
                    rule is BrowserCacheRule ? await activity.context(within: Self.recheckSeconds) : nil
                let fresh = try await recheckActivity([url], permission: permission, activity, shared: recent)
                try await rule.revalidate(finding, in: fresh)
            }
            try settled(url, hours: hours, planned: cutoff)
            if !outputUsers.isEmpty {
                try await recheckActivity(outputUsers, permission: permission, activity, shared: outputCensus)
            }
            guard spot.present else { throw Failure("It changed after MUTX found it.") }
            try Fingerprint.verify(url, finding.fingerprint)
            // Items that rebuild themselves are deleted for good when the purge folder on their volume opens.
            let bin =
                Self.removesForGood(finding, rule: rule, policy: context.policy)
                ? bins?.folder(on: spot.device) : nil
            let destination = bin?.url.appending(path: id)
            try await intend(target: spot, purge: destination)
            do {
                if let bin {
                    try moveToPurge(
                        url, spot, fingerprint: finding.fingerprint, rule: finding.rule, into: bin, as: id)
                    return (entry(.deleted, original: url.path), nil, nil)
                }
                let stripped =
                    rule.group == .worktrees
                    ? try await strip(url, spot, finding, policy: context.policy) : false
                let (target, identity) = try moveToTrash(
                    url, spot, fingerprint: stripped ? nil : finding.fingerprint, rule: finding.rule)
                return (entry(.trashed, original: url.path, trashed: target?.path), identity, nil)
            } catch { throw Attempted(underlying: error) }
        case .removeWorktree:
            guard let url = finding.url, let spot = reviewed,
                let common = Self.directory(finding.action.arguments.first)
            else {
                throw Failure("The worktree finding is incomplete.")
            }
            try Fingerprint.verify(url, finding.fingerprint)
            try settled(url, hours: hours, planned: planned, worktree: true)
            let checkout = Git(at: url)
            guard try await Self.commonDirectory(checkout) == StorageLocation.physical(common).path else {
                throw Failure("The worktree belongs to a different repository than the plan says.")
            }
            guard let state = WorktreeState.planned(finding) else {
                throw Failure(
                    "MUTX didn’t record this worktree’s Git state when it found it. Check again first.")
            }
            let lock = try await (locks ?? RepositoryLocks(directory)).lock(common)
            defer { withExtendedLifetime(lock) {} }
            guard let admin = Self.admin(of: url, common: common), let adminSpot = TidyJournal.Spot(admin)
            else {
                throw Failure("Its Git link doesn’t point into the repository the plan names.")
            }
            try Self.requireUnlocked(admin)
            guard try await WorktreeState.capture(url) == state else { throw Failure("Changed since review.") }
            let rebuilds = try await Self.requireOnlyRegenerableIgnoredFiles(url)
            let worktree = try await Self.revision(checkout, common: common)
            let before = try TreeStats.forRemoval(admin, seconds: Self.walkSeconds)
            try await recheckActivity(
                [url, admin], permission: permission, activity, shared: await activity.latest())
            try settled(url, hours: hours, planned: planned, worktree: true)
            guard try TreeStats.forRemoval(admin, seconds: Self.walkSeconds) == before else {
                throw Failure("Its Git folder changed during the activity check.")
            }
            try Self.requireUnlocked(admin)
            try Fingerprint.verify(url, finding.fingerprint)
            guard spot.present, adminSpot.present else {
                throw Failure("It changed after MUTX found it.")
            }
            let start = worktree.branch ?? worktree.head
            let restore = ["git", "-C", common.path, "worktree", "add", url.path, start].map(Self.quoted)
                .joined(separator: " ")
            let bin =
                rebuilds
                    && Self.removesForGood(finding, rule: rule, policy: context.policy)
                ? bins?.folder(on: spot.device) : nil
            try await intend(
                target: spot, admin: adminSpot, common: common, restore: restore, worktree: worktree,
                purge: bin?.url.appending(path: id))
            do {
                if worktree.branch == nil {
                    // A detached HEAD's commits live only in the worktree's Git folder, which Trash may later
                    // empty. Pin them so garbage collection keeps them and the restore line keeps working.
                    _ = try await Git(at: common).run(
                        ["update-ref", "refs/mutx/" + id, worktree.head], timeout: 30)
                    try settled(url, hours: hours, planned: planned, worktree: true)
                    if let reason = permission.problem { throw Stopped(reason: reason) }
                }
                // The folder first, so a failed move leaves Git's records untouched. Git can't delete anything here.
                if let bin {
                    try moveToPurge(
                        url, spot, fingerprint: finding.fingerprint, rule: finding.rule, into: bin, as: id)
                    await purgeAdmin(
                        admin, spot: adminSpot, common: common, policy: context.policy,
                        permission: permission, into: bin, as: id)
                    return (
                        entry(.deleted, original: url.path, restore: restore, worktree: worktree), nil, nil
                    )
                }
                let stripped = try await strip(url, spot, finding, policy: context.policy)
                let (target, identity) = try moveToTrash(
                    url, spot, fingerprint: stripped ? nil : finding.fingerprint, rule: finding.rule)
                let record = try await trashAdmin(
                    admin, spot: adminSpot, common: common, policy: context.policy, permission: permission)
                return (
                    entry(
                        .trashed, original: url.path, trashed: target?.path, restore: restore,
                        worktree: worktree), identity,
                    record
                )
            } catch let refusal as Stopped {
                try? await journal.settle(id, reason: refusal.reason, failed: false)
                throw refusal
            } catch { throw Attempted(underlying: error) }
        case .pruneWorktrees:
            guard let common = Self.directory(finding.action.arguments.first),
                try await Self.commonDirectory(Git(at: common)) == StorageLocation.physical(common).path
            else { throw Failure("The prune finding doesn’t name a repository’s Git folder.") }
            let admin = common.appending(path: "worktrees", directoryHint: .isDirectory)
            try Fingerprint.verify(admin, finding.fingerprint)
            let before = try TreeStats.forRemoval(admin, seconds: Self.walkSeconds)
            try await recheckActivity([common, admin], permission: permission, activity)
            guard try TreeStats.forRemoval(admin, seconds: Self.walkSeconds) == before else {
                throw Failure("Its Git folder changed during the activity check.")
            }
            try Fingerprint.verify(admin, finding.fingerprint)
            try await WorktreeCensus.verifyPrune(
                common, expected: Array(finding.action.arguments.dropFirst()), hours: hours)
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
            try await intend()
            let request = SystemRemovalRequest(
                cleanup: cleanup, path: url.path, fingerprint: finding.fingerprint, hours: hours)
            do {
                let removal = try await helper.remove(request)
                if let problem = removal.problem { throw Failure(problem) }
                return (entry(.deleted, original: url.path), nil, nil)
            } catch let refusal as SystemRefusal {
                // The helper checked again and changed nothing.
                try? await journal.settle(id, reason: refusal.message, failed: false)
                throw Failure(refusal.message)
            } catch { throw Attempted(underlying: error) }
        case .report:
            throw Failure("Shown for coverage only. Nothing to do.")
        }
    }

    /// The journal write can suspend while settings change. Settle a refusal without reporting a failed move.
    private func recordIntent(_ intent: TidyJournal.Intent, permission: Permission) async throws {
        do { try await journal.intend(intent) } catch { throw JournalFailure() }
        if let reason = permission.problem {
            try? await journal.settle(intent.id, reason: reason, failed: false)
            throw Stopped(reason: reason)
        }
    }

    /// Opens the item's folder and checks that it and the item are still the ones MUTX checked. The caller closes it.
    private func verifiedParent(
        _ url: URL, _ spot: TidyJournal.Spot, fingerprint: String?, rule: String?
    ) throws -> Int32 {
        let (fd, parent) = try TidyJournal.originalParent(of: url, rule: rule)
        guard Int64(parent.device) == spot.parentDevice, UInt64(parent.inode) == spot.parentInode else {
            close(fd)
            throw Failure("Its folder changed after MUTX checked it.")
        }
        // The journal write can suspend. Compare the item relative to the verified folder before moving.
        var source = stat()
        guard fstatat(fd, url.lastPathComponent, &source, AT_SYMLINK_NOFOLLOW) == 0,
            source.st_mode & S_IFMT != S_IFLNK, rule != MacAppRule.ruleID || source.st_uid == geteuid(),
            Int64(source.st_dev) == spot.device,
            UInt64(source.st_ino) == spot.inode,
            fingerprint == nil || fingerprint == SystemFingerprint.of(source)
        else {
            close(fd)
            throw Failure("It changed while MUTX was checking it.")
        }
        return fd
    }

    /// Renames `url` into its run's purge folder as `name`, in one step relative to the verified parent, never
    /// replacing anything. `Purger` deletes it afterwards. If something else took its place between the checks and
    /// the rename, it is put back, or else moved to Trash, and the move refused. Either way it never gets a journal
    /// entry, so the purge never deletes it.
    private func moveToPurge(
        _ url: URL, _ spot: TidyJournal.Spot, fingerprint: String?, rule: String?,
        into bin: (fd: Int32, url: URL), as name: String
    ) throws {
        let fd = try verifiedParent(url, spot, fingerprint: fingerprint, rule: rule)
        defer { close(fd) }
        guard rename(fd, url.lastPathComponent, bin.fd, name) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var info = stat()
        guard fstatat(bin.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, Int64(info.st_dev) == spot.device,
            UInt64(info.st_ino) == spot.inode
        else {
            guard rename(bin.fd, name, fd, url.lastPathComponent) == 0 else {
                // The journal never records this name as deleted, so the purge leaves it wherever it stays.
                let staged = bin.url.appending(path: name)
                throw Failure(
                    "It changed while MUTX moved it. "
                        + ((try? trash(staged)).map { "It’s in Trash at \($0.path)." }
                            ?? "It’s at \(staged.path), which MUTX won’t delete."))
            }
            throw Failure("It changed while MUTX moved it, so MUTX put it back.")
        }
    }

    /// Moves `url` to Trash and returns where it went, with the identity Undo and purge check. If something else
    /// took its place between the checks and the move, it is put back and the move refused.
    private func moveToTrash(
        _ url: URL, _ spot: TidyJournal.Spot, fingerprint: String? = nil, rule: String? = nil
    ) throws -> (
        URL?, TidyJournal.Identity?
    ) {
        let fd = try verifiedParent(url, spot, fingerprint: fingerprint, rule: rule)
        defer { close(fd) }
        guard let target = try trash(url) else { return (nil, nil) }
        let (folder, bin) = try openTrash(target.deletingLastPathComponent())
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

    /// Deletes installed dependencies and build output inside a checkout on its way to Trash, so Trash never fills
    /// with their thousands of small files. True when it deleted any, which changes the checkout's fingerprint.
    private func strip(_ url: URL, _ spot: TidyJournal.Spot, _ finding: TidyFinding, policy: TidyPolicy)
        async throws -> Bool
    {
        guard !policy.keepInTrash else { return false }
        let parent = try verifiedParent(
            url, spot, fingerprint: finding.fingerprint, rule: finding.rule)
        defer { close(parent) }
        return await WorktreeCensus.offload {
            PurgeTree.strip(url.lastPathComponent, in: parent, device: dev_t(spot.device))
        }
    }

    /// After its worktree went to Trash, moves the worktree's Git folder there too: exactly what
    /// `git worktree prune` would delete for it, but recoverable. Only when a dry-run prune confirms Git now sees
    /// this entry as stale; other stale entries are never touched. Leaves the folder alone when unsure, so the
    /// "Missing worktrees" rule can prune it later.
    private func trashAdmin(
        _ admin: URL, spot: TidyJournal.Spot, common: URL, policy: TidyPolicy, permission: Permission
    ) async throws
        -> TidyJournal.Admin
    {
        var record = TidyJournal.Admin(common: common.path, original: admin.path, trashed: nil, identity: nil)
        guard await stale(admin, spot: spot, common: common, policy: policy, permission: permission),
            let (target, identity) = try? moveToTrash(admin, spot), let target, let identity
        else { return record }
        record = .init(common: common.path, original: admin.path, trashed: target.path, identity: identity)
        return record
    }

    /// Moves a worktree's Git folder into the worktree's own folder in the purge folder, so both are deleted
    /// together. Under the same checks as `trashAdmin`, and left alone when unsure.
    private func purgeAdmin(
        _ admin: URL, spot: TidyJournal.Spot, common: URL, policy: TidyPolicy, permission: Permission,
        into bin: (fd: Int32, url: URL), as name: String
    ) async {
        guard await stale(admin, spot: spot, common: common, policy: policy, permission: permission) else {
            return
        }
        let fd = openat(bin.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        try? moveToPurge(
            admin, spot, fingerprint: nil, rule: nil, into: (fd, bin.url.appending(path: name)),
            as: ".mutx-" + name)
    }

    /// True when Git would prune exactly this record now that its worktree is gone, and nothing protects it.
    private func stale(
        _ admin: URL, spot: TidyJournal.Spot, common: URL, policy: TidyPolicy, permission: Permission
    ) async -> Bool {
        let dryRun = try? await Git(at: common).run(
            ["worktree", "prune", "--dry-run", "--verbose", "--expire=now"], timeout: 60)
        guard let dryRun else { return false }
        let output = String(decoding: dryRun.out + dryRun.err, as: UTF8.self)
        let entry = "Removing worktrees/\(admin.lastPathComponent):"
        return output.split(separator: "\n").contains { $0.hasPrefix(entry) }
            && spot.present && !policy.fresh().protects(admin)
            && (try? TreeStats.forRemoval(admin, seconds: Self.walkSeconds)) != nil
            && permission.problem == nil
    }

    /// `<common>/worktrees/<name>` for the linked worktree at `url`, when its `.git` file and the folder's
    /// `gitdir` file point at each other. Nil otherwise.
    static func admin(of url: URL, common: URL) -> URL? {
        func pointer(_ url: URL) -> String? {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size < 4096,
                let text = try? String(contentsOf: url, encoding: .utf8)
            else { return nil }
            return text.trimmingCharacters(in: .newlines)
        }
        let marker = url.appending(path: ".git")
        guard let link = pointer(marker),
            link.hasPrefix("gitdir: ")
        else { return nil }
        let path = String(link.dropFirst("gitdir: ".count))
        let checkout = URL(filePath: url.path, directoryHint: .isDirectory)
        let admin = StorageLocation.physical(
            URL(filePath: path, directoryHint: .isDirectory, relativeTo: checkout).standardizedFileURL)
        let worktrees = StorageLocation.physical(common).appending(path: "worktrees").path
        guard admin.deletingLastPathComponent().path == worktrees,
            let back = pointer(admin.appending(path: "gitdir")),
            StorageLocation.physical(URL(filePath: back, relativeTo: admin).standardizedFileURL).path
                == StorageLocation.physical(marker).path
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

    /// The fingerprint covers only the top entry; this covers the whole tree, by ctime, which copies can't backdate.
    private func settled(_ url: URL, hours: Int, planned: Date, worktree: Bool = false) throws {
        let stats = try TreeStats.forRemoval(url, seconds: Self.walkSeconds, protecting: !worktree)
        let cutoff = min(planned, clock().addingTimeInterval(-Double(hours) * 3600))
        if let newest = stats.newest, newest > cutoff {
            throw Failure("Something inside it changed in the last \(hours == 1 ? "hour" : "\(hours) hours").")
        }
    }

    private static func requireUnlocked(_ admin: URL) throws {
        var info = stat()
        for marker in ["locked", "index.lock", "HEAD.lock"] {
            guard lstat(admin.appending(path: marker).path, &info) != 0, errno == ENOENT else {
                throw Failure("The worktree is locked or Git is working in it right now.")
            }
        }
    }

    private static func revision(_ checkout: Git, common: URL) async throws -> TidyEntry.Worktree {
        let head = line(try await checkout.run(["rev-parse", "--verify", "HEAD"], timeout: 30).out)
        let ref = try await checkout.run(
            ["symbolic-ref", "-q", "--short", "HEAD"], accepting: [0, 1], timeout: 30)
        let branch = line(ref.out)
        guard let head, head.isObjectID, (ref.status == 1) == (branch == nil) else {
            throw Failure("MUTX couldn’t record the worktree’s revision.")
        }
        return TidyEntry.Worktree(common: common.path, head: head, branch: branch)
    }

    /// A worktree may go to Trash only if it is clean and its ignored files rebuild themselves: Trash is emptied after
    /// the grace period, and nothing else in it should be lost then. Uses the same status and table as the worktree
    /// rules, so what they offer is what this accepts.
    /// Returns whether all of them are build output or installed dependencies.
    private static func requireOnlyRegenerableIgnoredFiles(_ url: URL) async throws -> Bool {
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
        let precious = IgnoredFiles.precious(ignored)
        guard precious.isEmpty else {
            throw Failure(
                "The worktree has ignored files that don’t rebuild themselves: \(WorktreeCensus.listed(precious))."
            )
        }
        return IgnoredFiles.onlyOutputs(ignored, in: url)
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
        await reconcileLocked()
        withExtendedLifetime(lock) {}
    }

    /// Must hold the lock. Records what a crash interrupted, then starts deleting what earlier runs left in the purge
    /// folder. The journal comes first: an interrupted item is recognised there, and the purge deletes only what the
    /// journal records as deleted for good.
    private func reconcileLocked() async {
        _ = await journal.reconcile(trash: trashFolder)
        guard let purge else { return }
        for folder in purge.leftovers() {
            let (journal, run) = (journal, folder.lastPathComponent)
            await Purger.shared.start(folder, in: purge.url, approved: await journal.purgeable(run: run)) {
                left in
                try? await journal.purged(run: run, left: left)
            }
        }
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
        let permission = Permission(context, file: policyFile)
        do {
            guard let lock = try TidyLock(in: directory) else {
                run.skipped = [.busy]
                run.finished = Date()
                return run
            }
            defer { withExtendedLifetime(lock) {} }
            if let before = space(context.home) { run.space = .init(before: before) }
            try await journal.begin(run)
            let activity = Activity(self, context, captured: .distantPast, bollard: permission.bollard)
            for (index, entry) in entries.enumerated() {
                let fresh = await activity.context(within: Self.censusSeconds)
                let id = Self.newID()
                do {
                    if let reason = permission.activityProblem(context) ?? permission.activityProblem(fresh) {
                        throw Stopped(reason: reason)
                    }
                    let (moved, identity, admin) = try await redo(
                        entry, id: id, run: run.id, permission: permission, fresh, activity)
                    run.entries.append(moved)
                    try await journal.record(moved, identity: identity, unattended: false, admin: admin)
                } catch let refusal as Stopped {
                    run.skipped += entries[index...].map { .init(finding: $0.original, reason: refusal.reason) }
                    break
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

    private func redo(
        _ entry: TidyEntry, id: String, run: String, permission: Permission, _ context: TidyContext,
        _ activity: Activity
    )
        async throws
        -> (TidyEntry, TidyJournal.Identity?, TidyJournal.Admin?)
    {
        guard let (saved, identity, admin) = await journal.restored(entry.id) else {
            throw Failure("It isn’t back in its place any more.")
        }
        guard saved.repository == nil, saved.rule != VerifiedCheckout.ruleID else {
            throw Failure("Verify this checkout on GitHub again before removing it.")
        }
        guard Self.manualActions[saved.rule] == nil else {
            throw Failure("Review this item in MOAB again before removing it.")
        }
        let url = URL(filePath: saved.original)
        guard let spot = TidyJournal.Spot(url), spot.device == identity.device, spot.inode == identity.inode,
            spot.parentDevice == identity.parentDevice, spot.parentInode == identity.parentInode
        else { throw Failure("It changed after it was put back.") }
        if let reason = context.blocker(for: url) { throw Failure(reason) }
        let original = try TreeStats.forRemoval(url, seconds: Self.walkSeconds)
        var common: URL?
        var adminSpot: TidyJournal.Spot?
        var adminURL: URL?
        if let admin {
            let repository = URL(filePath: admin.common, directoryHint: .isDirectory)
            guard let folder = Self.admin(of: url, common: repository), let spot = TidyJournal.Spot(folder)
            else {
                throw Failure("Its Git link changed after it was put back.")
            }
            try Self.requireUnlocked(folder)
            _ = try await Self.requireOnlyRegenerableIgnoredFiles(url)
            let git = Git(at: url)
            if let operation = try await WorktreeCensus.pausedOperation(git) { throw Failure(operation) }
            guard try await WorktreeCensus.hiddenChanges(git, in: url) == 0 else {
                throw Failure("MUTX couldn’t rule out hidden worktree edits.")
            }
            if let saved = saved.worktree, try await Self.revision(git, common: repository) != saved {
                throw Failure("The worktree’s branch or commit changed after it was put back.")
            }
            let before = try TreeStats.forRemoval(folder, seconds: Self.walkSeconds)
            try await recheckActivity([url, folder], permission: permission, activity)
            try Self.requireUnlocked(folder)
            guard try TreeStats.forRemoval(url, seconds: Self.walkSeconds) == original,
                try TreeStats.forRemoval(folder, seconds: Self.walkSeconds) == before
            else { throw Failure("The worktree changed during the activity check.") }
            guard spot.present else { throw Failure("Its Git folder changed after it was put back.") }
            (common, adminURL, adminSpot) = (repository, folder, spot)
        } else if saved.worktree != nil {
            throw Failure("MUTX couldn’t verify the restored worktree’s Git folder.")
        }
        guard spot.present else { throw Failure("It changed after it was put back.") }
        let intent = TidyJournal.Intent(
            id: id, run: run, finding: saved.original, rule: saved.rule, bytes: saved.bytes, unattended: false,
            target: spot, admin: adminSpot, common: common?.path, restore: saved.restore,
            freeable: saved.freeable, worktree: saved.worktree)
        try await recordIntent(intent, permission: permission)
        do {
            let (target, moved) = try moveToTrash(url, spot)
            var record: TidyJournal.Admin?
            if let common, let adminURL, let adminSpot {
                record = try await trashAdmin(
                    adminURL, spot: adminSpot, common: common, policy: context.policy, permission: permission)
            }
            return (
                TidyEntry(
                    id: id, run: run, rule: saved.rule, original: saved.original, trashed: target?.path,
                    bytes: saved.bytes, date: Date(), state: .trashed, restore: saved.restore,
                    freeable: saved.freeable, worktree: saved.worktree),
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
        var copy = TidyFinding(
            rule: rule, path: path, title: title, detail: detail, bytes: bytes, lastActivity: lastActivity,
            owner: owner, action: TidyAction(action.kind, arguments), fingerprint: fingerprint,
            freeable: freeable)
        copy.rebuilds = rebuilds
        return copy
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

/// The repository locks of one batch of removals. Worktrees of one repository removed at once share its lock.
actor RepositoryLocks {
    private let directory: URL
    private var held = [String: RepositoryLock]()

    init(_ directory: URL) { self.directory = directory }

    func lock(_ common: URL) throws -> RepositoryLock {
        let key = StorageLocation.physical(common).path
        if let lock = held[key] { return lock }
        let lock = try RepositoryLock(common, in: directory)
        held[key] = lock
        return lock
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
        // A superseded survey must not replace the last complete one. Runs still account for actions already taken.
        guard survey == nil || !Task.isCancelled else { return }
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
        guard survey == nil || !Task.isCancelled else { return }
        status.demotedScopes = context.policy.demotions.count
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let pendingFile = directory.appending(path: "pending.json")
        var pending =
            survey.map {
                Pending(surveyed: $0.date, findings: $0.candidates)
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
        var pendingData: Data?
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
            pendingData = try? encoder.encode(pending)
        }
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(status), survey == nil || !Task.isCancelled else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? pendingData?.write(to: pendingFile, options: .atomic)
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
