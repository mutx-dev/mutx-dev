import Foundation

/// Coalesced counts and sizes only. Findings stay private until overlap resolution and activity checks finish.
package struct SurveyProgress: Sendable {
    package typealias Observer = @Sendable (SurveyProgress) async -> Void
    package let completed: Int
    package let total: Int
    package let checking: String
    /// Bytes each finished rule found that can be removed.
    package var found = [String: Int64]()
}

/// Runs rules and applies plans. Surveys only read; acting goes through `TidyExecutor`.
package enum TidyEngine {
    /// Every rule MUTX ships, in display order.
    package static let rules: [any TidyRule] =
        agentRules + worktreeRules + toolchainRules + areaRules + systemRules
    private static let byID = Dictionary(uniqueKeysWithValues: rules.map { ($0.id, $0) })

    package static func rule(_ id: String) -> (any TidyRule)? { byID[id] }

    /// How long one rule may search before it is stopped and reported.
    static let ruleSeconds: Double = 120
    /// Rules searching at the same time. Worktree rules share one census and mostly wait on it, and with the survey
    /// cache most rules finish in milliseconds, so more slots than cores' worth of walks keep the census from queueing.
    static let concurrentRules = 8

    /// Run every rule whose mode is not `.off`, concurrently, each bounded and cancellable. A rule that throws
    /// contributes a problem and no findings; one that runs out of time, a problem and what it had found. Overlapping findings are kept once, outermost first.
    /// Changes nothing on disk except `status.json`, which a survey of every shipped rule updates.
    package static func survey(
        _ context: TidyContext, rules: [any TidyRule] = rules, progress: SurveyProgress.Observer? = nil
    ) async -> TidySurvey {
        let result = await survey(context, rules: rules, seconds: ruleSeconds, progress: progress)
        if !Task.isCancelled, rules.map(\.id) == Self.rules.map(\.id) {
            await TidyExecutor(rules: rules).publish(survey: result, context: context)
        }
        return result
    }

    /// With `context.caches`, what earlier surveys measured is reused where FSEvents shows nothing changed.
    static func survey(
        _ context: TidyContext, rules: [any TidyRule], seconds: Double, saveSnapshot: Bool = true,
        progress: SurveyProgress.Observer? = nil
    ) async -> TidySurvey {
        let stopped = TidySurvey(date: context.now, outcomes: [], liveness: context.liveness.summary)
        guard !Task.isCancelled else { return stopped }
        var cache: SurveyCache?
        defer { cache?.end() }
        var index: DiskIndex?
        var shared: SharedIndex?
        if let folder = context.caches {
            // Reading the FSEvents history blocks, so it stays off the cooperative pool.
            cache = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .caller).async {
                    continuation.resume(returning: SurveyCache.begin(in: folder, home: context.home))
                }
            }
            guard !Task.isCancelled else { return stopped }
            // Rules look only in home and the temporary folders, so the survey's index leaves out the rest of the
            // volume and replays none of its churn: system folders change all the time.
            let scope = DiskIndexScope(
                home: context.home, temporary: context.temporary, shared: URL(filePath: "/private/tmp"),
                fullDiskAccess: CoverageReport.hasFullDiskAccess(home: context.home), system: [])
            // A resident indexer's snapshot is already current, so nothing is loaded or replayed. It isn't used
            // while it is uncertain, after FSEvents lost events and before the resident walked the disk again.
            if let found = SharedIndex.open(in: DiskIndex.directory(default: folder)), found.covers(scope),
                !found.stats.uncertain
            {
                shared = found
            } else {
                // Only an index that is already there: a cold walk of home would cost more than it saves one survey.
                index = try? await DiskIndex.open(scope, in: folder, rebuild: false)?.0
            }
        }
        let result = await SurveyCache.$current.withValue(cache) {
            await SharedIndex.$current.withValue(shared) {
                await DiskIndex.$current.withValue(index) {
                    await search(context, rules: rules, seconds: seconds, progress: progress)
                }
            }
        }
        guard !Task.isCancelled else { return stopped }
        // The snapshot the app and `--plan --cached` show first: only a survey of every rule that's on.
        if saveSnapshot, let folder = context.caches,
            Set(rules.filter { context.policy.mode(for: $0) != .off }.map(\.id))
                == Set(Self.rules.filter { context.policy.mode(for: $0) != .off }.map(\.id))
        {
            result.save(in: folder)
        }
        return result
    }

    private static func search(
        _ context: TidyContext, rules: [any TidyRule], seconds: Double, progress: SurveyProgress.Observer?
    ) async
        -> TidySurvey
    {
        let active = rules.filter { context.policy.mode(for: $0) != .off }
        var outcomes = [TidySurvey.Outcome?](repeating: nil, count: active.count)
        let order = active.indices
        // Every one of these rules awaits the same process and Git census. Count the group as
        // one running walk or seven passive waiters can stall unrelated checks for two minutes.
        let censusIDs = Set(worktreeRules.map(\.id) + ["developer-worktrees"])
        let census = order.filter { censusIDs.contains(active[$0].id) }
        let shared = Set(census)
        let jobs = order.filter { !shared.contains($0) || $0 == census.first }
        await withTaskGroup(of: (Int, TidySurvey.Outcome).self) { group in
            var iterator = jobs.makeIterator()
            var remaining = shared
            func enqueue() {
                guard !Task.isCancelled, let index = iterator.next() else { return }
                for slot in shared.contains(index) ? census : [index] {
                    group.addTask { (slot, await outcome(active[slot], context, seconds: seconds)) }
                }
            }
            for _ in 0..<concurrentRules { enqueue() }
            var completed = 0
            var nextUpdate = ContinuousClock.now
            for await (index, value) in group {
                outcomes[index] = value
                completed += 1
                if remaining.remove(index) == nil || remaining.isEmpty { enqueue() }
                if let progress, !Task.isCancelled, completed == active.count || .now >= nextUpdate {
                    let checking =
                        order.first { outcomes[$0] == nil }.map { active[$0].title } ?? "Verifying results"
                    let found = distinct(outcomes.compactMap { $0 }).map { outcome in
                        (
                            outcome.rule,
                            outcome.findings.reduce(Int64(0)) { $1.actionable ? $0 &+ $1.bytes : $0 }
                        )
                    }
                    await progress(
                        .init(
                            completed: completed, total: active.count, checking: checking,
                            found: Dictionary(uniqueKeysWithValues: found)))
                    nextUpdate = .now.advanced(by: .milliseconds(250))
                }
            }
        }
        guard !Task.isCancelled else {
            return TidySurvey(date: context.now, outcomes: [], liveness: context.liveness.summary)
        }
        return TidySurvey(
            date: context.now,
            outcomes: await planned(distinct(outcomes.compactMap { $0 }), context, rules: active),
            liveness: context.liveness.summary)
    }

    /// Drops worktree folders created within the last hour, which may still be being set up, and attaches each
    /// worktree removal's Git state so acting can refuse anything that changed since.
    private static func planned(_ outcomes: [TidySurvey.Outcome], _ context: TidyContext, rules: [any TidyRule])
        async -> [TidySurvey.Outcome]
    {
        let worktreeRules = Set(rules.filter { $0.group == .worktrees }.map(\.id))
        var result = outcomes
        for (index, outcome) in outcomes.enumerated() {
            guard !Task.isCancelled else { return [] }
            let kept = outcome.findings.filter { finding in
                guard let url = finding.url,
                    finding.action.kind == .removeWorktree
                        || (finding.action.kind == .trash && worktreeRules.contains(finding.rule))
                else { return true }
                return !TidyExecutor.young(url, now: context.now)
            }
            guard
                kept.contains(where: { $0.action.kind == .removeWorktree })
                    || kept.count != outcome.findings.count
            else { continue }
            var findings = kept
            await withTaskGroup(of: (Int, TidyFinding).self) { group in
                var next = 0
                var running = 0
                func start() {
                    while next < findings.count && running < concurrentRules && !Task.isCancelled {
                        let position = next
                        let finding = findings[position]
                        next += 1
                        guard finding.action.kind == .removeWorktree else { continue }
                        running += 1
                        group.addTask { (position, await WorktreeState.attached(finding)) }
                    }
                }
                start()
                while let (position, finding) = await group.next() {
                    findings[position] = finding
                    running -= 1
                    start()
                }
            }
            result[index] = .init(
                rule: outcome.rule, findings: findings, problem: outcome.problem, seconds: outcome.seconds)
        }
        return result
    }

    /// Returns at the deadline even if the rule ignores cancellation; the abandoned rule is cancelled and never
    /// waited for, so it can hold a thread but never a survey slot. What its `search` had already found still counts.
    private static func outcome(_ rule: any TidyRule, _ context: TidyContext, seconds: Double) async
        -> TidySurvey.Outcome
    {
        guard !Task.isCancelled else {
            return .init(rule: rule.id, findings: [], problem: "Stopped.", seconds: 0)
        }
        let start = ContinuousClock.now
        let found = FoundSoFar()
        let work = Task {
            try Task.checkCancellation()
            return try await $found.withValue(found) { try await rule.findings(in: context) }
        }
        let race = Race<Result<[TidyFinding], any Error>>()
        let timer = Task {
            try? await Task.sleep(for: .seconds(seconds))
            race.finish(nil)
        }
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                race.start(continuation)
                Task { race.finish(await work.result) }
            }
        } onCancel: {
            race.finish(nil)
        }
        timer.cancel()
        work.cancel()
        let elapsed = start.duration(to: .now)
        let time = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        guard let result else {
            let problem = Task.isCancelled ? "Stopped." : "Stopped after \(Int(seconds)) seconds."
            return .init(
                rule: rule.id, findings: Task.isCancelled ? [] : found.all.filter { $0.rule == rule.id },
                problem: problem, seconds: time)
        }
        switch result {
        case .success(let findings):
            return .init(
                rule: rule.id, findings: findings.filter { $0.rule == rule.id }, problem: nil, seconds: time)
        case .failure(let error):
            return .init(rule: rule.id, findings: [], problem: error.localizedDescription, seconds: time)
        }
    }

    /// Keep each target once: a finding at or inside another finding's path is dropped, so nothing is acted on
    /// twice. The outer finding wins; at equal paths the earlier rule wins. Path-less findings are kept once by id.
    /// Reports never act, so they neither shadow nor get shadowed.
    static func distinct(_ outcomes: [TidySurvey.Outcome]) -> [TidySurvey.Outcome] {
        var kept = keep(outcomes.lazy.flatMap(\.findings))[...]
        return outcomes.map { outcome in
            defer { kept = kept.dropFirst(outcome.findings.count) }
            return .init(
                rule: outcome.rule, findings: zip(outcome.findings, kept).filter(\.1).map(\.0),
                problem: outcome.problem, seconds: outcome.seconds)
        }
    }

    static func distinct(_ findings: [TidyFinding]) -> [TidyFinding] {
        zip(findings, keep(findings)).filter(\.1).map(\.0)
    }

    /// Whether each finding stays. Sorted by path, everything inside a folder directly follows it, so one pass that
    /// remembers the last path kept finds every overlap.
    private static func keep(_ findings: some Sequence<TidyFinding>) -> [Bool] {
        var kept = [Bool]()
        var paths = [(key: [UInt8], position: Int)]()
        var ids = Set<String>()
        for (position, finding) in findings.enumerated() {
            if finding.action.kind == .report {
                kept.append(true)
            } else if let path = finding.path {
                kept.append(false)
                paths.append((key(path), position))
            } else {
                kept.append(ids.insert(finding.id).inserted)
            }
        }
        paths.sort { a, b in
            a.key == b.key ? a.position < b.position : a.key.lexicographicallyPrecedes(b.key)
        }
        var last: [UInt8]?
        for (key, position) in paths where last.map(key.starts(with:)) != true {
            last = key
            kept[position] = true
        }
        return kept
    }

    /// The path in APFS's comparison form with a zero byte after each component. Zero sorts first, so `a/b` comes
    /// before `a-b`, and `a` is never a prefix of `ab`.
    private static func key(_ path: String) -> [UInt8] {
        let folded = StorageLocation.physical(URL(filePath: path)).path.precomposedStringWithCanonicalMapping
            .lowercased()
        return folded.utf8.split(separator: UInt8(ascii: "/")).reduce(into: [0]) { key, part in
            key += part
            key.append(0)
        }
    }

    /// Build a context with a fresh liveness census and the saved policy.
    package static func context(bollard: Bool, projectFolders: [URL], now: Date = .now) async -> TidyContext {
        let home = URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory)
        var context = TidyContext(
            home: home, temporary: StorageLocation.physical(FileManager.default.temporaryDirectory), now: now,
            liveness: await Liveness.capture(bollard: bollard), policy: TidyPolicy.load(),
            projectFolders: projectFolders)
        context.caches = TidyJournal.directory
        return context
    }

    /// Re-check and act on each finding of a plan, recording every outcome in the journal.
    /// `.manual` means a person confirmed this exact plan in the app, so review findings may act. `.cli` and `.mcp`
    /// count as attended only for a plan the app recorded with `approve(_:for:)`, once and before it expires.
    /// Everything else is unattended: it acts only on findings whose rule mode is `.automatic`, and only when
    /// `policy.automatic` is on. Plans older than four hours are refused. Returns a run with a single skip when
    /// another tidy holds the lock.
    package static func apply(_ plan: TidyPlan, trigger: TidyTrigger, context: TidyContext) async -> TidyRun {
        await TidyExecutor().apply(plan, trigger: trigger, context: context)
    }

    /// `run` once what it deleted for good is gone, with each entry's state and the volume's space as the journal
    /// records them then. An item MUTX couldn't delete completely is `.retained`, so its space isn't counted as freed.
    package static func settled(_ run: TidyRun, journal: TidyJournal = .shared) async -> TidyRun {
        guard run.entries.contains(where: { $0.state == .deleted }) else { return run }
        await Purger.shared.drained()
        guard let recorded = await journal.runs(limit: .max).first(where: { $0.id == run.id }) else {
            return run
        }
        let states = Dictionary(recorded.entries.map { ($0.id, $0.state) }) { first, _ in first }
        var settled = run
        settled.space = recorded.space ?? run.space
        for index in settled.entries.indices {
            if let state = states[settled.entries[index].id] { settled.entries[index].state = state }
        }
        return settled
    }

    /// Time to measure what one finding frees, and for a whole plan. The cleanup panel allows more, since it shows its
    /// list first.
    static let freeableSeconds: Double = 3
    static let freeableBudget: Double = 30

    /// `findings` with what each frees attached, for those that act on a path and don't carry it yet. Each gets at
    /// most `seconds` and all of them together `budget`, a few at a time; one that runs out keeps its apparent size,
    /// marked unmeasured. Reads metadata only, from the disk itself.
    package static func freeable(
        _ findings: [TidyFinding], seconds: Double = freeableSeconds, budget: Double = freeableBudget
    ) async -> [TidyFinding] {
        let wanted = findings.indices.filter { index in
            let finding = findings[index]
            return finding.freeable == nil && finding.path != nil
                && [.trash, .removeWorktree].contains(finding.action.kind)
        }
        guard !wanted.isEmpty else { return findings }
        let end = Date().addingTimeInterval(budget)
        var result = findings
        await withTaskGroup(of: (Int, Freeable).self) { group in
            var next = 0
            func start() {
                guard next < wanted.count, !Task.isCancelled else { return }
                let index = wanted[next]
                let finding = findings[index]
                next += 1
                group.addTask {
                    let deadline = min(end, Date().addingTimeInterval(seconds))
                    let measured =
                        Date() < deadline
                        ? finding.url.flatMap { Freeable.measure($0, deadline: deadline) } : nil
                    return (index, measured ?? .unmeasured(finding.bytes))
                }
            }
            for _ in 0..<4 { start() }
            while let (index, freeable) = await group.next() {
                result[index].freeable = freeable
                start()
            }
        }
        return result
    }

    /// Record that a person reviewed and approved exactly `plan` in the app, so `mutx --apply` or MCP may apply it,
    /// review findings included, once within `seconds`. Only the app's confirmation UI may call this.
    package static func approve(_ plan: TidyPlan, for seconds: TimeInterval = 3600) throws {
        try TidyExecutor().approve(plan, until: Date().addingTimeInterval(seconds))
    }

    /// Put trashed entries back under the tidy lock. Returns why each failure happened, by entry id.
    package static func restore(_ entries: [TidyEntry]) async -> [String: String] {
        await TidyExecutor().restore(entries)
    }

    /// Move put-back entries to Trash again, for Redo. Each must still be the exact item that was put back.
    package static func redo(_ entries: [TidyEntry], context: TidyContext) async -> TidyRun {
        await TidyExecutor().redo(entries, context: context)
    }

    /// Resolve actions a crash interrupted between acting and recording. Skipped while another tidy runs.
    package static func reconcile() async {
        await TidyExecutor().reconcile()
    }

    /// Survey, purge expired grace items, then apply every automatic finding unattended.
    /// Used by the schedule, CLI `--tidy`, MCP `tidy` without a plan, and hooks.
    /// Rewrite `status.json` from a survey of every active rule, for Bollard and the menu bar. A filtered survey says
    /// nothing about the whole disk, so callers publish only unfiltered ones.
    package static func publish(_ survey: TidySurvey, context: TidyContext) async {
        await TidyExecutor().publish(survey: survey, context: context)
    }

    package static func tidy(trigger: TidyTrigger, context: TidyContext) async -> (TidySurvey, TidyRun) {
        await TidyExecutor().tidy(trigger: trigger, context: context)
    }

}

extension TidySurvey {
    /// The same survey with what each of `measured` frees.
    package func with(_ measured: [TidyFinding]) -> TidySurvey {
        let sizes = Dictionary(measured.map { ($0.id, $0.freeable) }) { first, _ in first }
        return TidySurvey(
            date: date,
            outcomes: outcomes.map { outcome in
                .init(
                    rule: outcome.rule,
                    findings: outcome.findings.map { finding in
                        var finding = finding
                        finding.freeable = sizes[finding.id] ?? finding.freeable
                        return finding
                    }, problem: outcome.problem, seconds: outcome.seconds)
            }, liveness: liveness)
    }
}

/// Resumes a continuation with whichever result arrives first.
private final class Race<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value?, Never>?
    private var done = false

    func start(_ continuation: CheckedContinuation<Value?, Never>) {
        let finished = lock.withLock {
            if !done { self.continuation = continuation }
            return done
        }
        if finished { continuation.resume(returning: nil) }
    }

    func finish(_ value: Value?) {
        let waiting = lock.withLock { () -> CheckedContinuation<Value?, Never>? in
            guard !done else { return nil }
            done = true
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: value)
    }
}
