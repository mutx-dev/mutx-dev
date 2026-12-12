import Foundation

/// Runs rules and applies plans. Surveys only read; acting goes through `TidyExecutor`.
package enum TidyEngine {
    /// Every rule MUTX ships, in display order.
    package static var rules: [any TidyRule] { agentRules + worktreeRules + toolchainRules }

    package static func rule(_ id: String) -> (any TidyRule)? { rules.first { $0.id == id } }

    /// How long one rule may search before it is stopped and reported.
    static let ruleSeconds: Double = 120
    /// Rules searching at the same time.
    static let concurrentRules = 4

    /// Run every rule whose mode is not `.off`, concurrently, each bounded and cancellable. A rule that throws or runs
    /// out of time contributes a problem and no findings. Overlapping findings are kept once, outermost first.
    /// Read-only: call `publish(_:context:)` to update `status.json`.
    package static func survey(_ context: TidyContext, rules: [any TidyRule] = rules) async -> TidySurvey {
        await survey(context, rules: rules, seconds: ruleSeconds)
    }

    static func survey(_ context: TidyContext, rules: [any TidyRule], seconds: Double) async -> TidySurvey {
        let active = rules.filter { context.policy.mode(for: $0) != .off }
        var outcomes = [TidySurvey.Outcome?](repeating: nil, count: active.count)
        await withTaskGroup(of: (Int, TidySurvey.Outcome).self) { group in
            var next = 0
            while next < active.count || !group.isEmpty {
                while next < active.count && next - outcomes.lazy.compactMap({ $0 }).count < concurrentRules {
                    let index = next
                    group.addTask { (index, await outcome(active[index], context, seconds: seconds)) }
                    next += 1
                }
                guard let (index, outcome) = await group.next() else { break }
                outcomes[index] = outcome
            }
        }
        return TidySurvey(
            date: context.now, outcomes: distinct(outcomes.compactMap { $0 }),
            liveness: context.liveness.summary)
    }

    private static func outcome(_ rule: any TidyRule, _ context: TidyContext, seconds: Double) async
        -> TidySurvey.Outcome
    {
        let start = ContinuousClock.now
        let work = Task { try await rule.findings(in: context) }
        let timer = Task {
            try await Task.sleep(for: .seconds(seconds))
            work.cancel()
        }
        let result = await withTaskCancellationHandler {
            await work.result
        } onCancel: {
            work.cancel()
        }
        timer.cancel()
        let elapsed = start.duration(to: .now)
        let time = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        if time >= seconds || Task.isCancelled {
            let problem = Task.isCancelled ? "Stopped." : "Stopped after \(Int(seconds)) seconds."
            return .init(rule: rule.id, findings: [], problem: problem, seconds: time)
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
        let kept = keep(outcomes.map(\.findings))
        return outcomes.enumerated().map { index, outcome in
            .init(
                rule: outcome.rule,
                findings: outcome.findings.indices.filter { kept.contains([index, $0]) }.map {
                    outcome.findings[$0]
                },
                problem: outcome.problem, seconds: outcome.seconds)
        }
    }

    static func distinct(_ findings: [TidyFinding]) -> [TidyFinding] {
        let kept = keep(findings.map { [$0] })
        return findings.indices.filter { kept.contains([$0, 0]) }.map { findings[$0] }
    }

    private static func keep(_ groups: [[TidyFinding]]) -> Set<[Int]> {
        let items = groups.enumerated().flatMap { group, findings in
            findings.enumerated().map { (position: [group, $0], finding: $1, key: $1.path.map(key)) }
        }
        let ordered = items.sorted {
            ($0.key?.count ?? 0, $0.position[0], $0.position[1]) < (
                $1.key?.count ?? 0, $1.position[0], $1.position[1]
            )
        }
        var paths = Set<[Substring]>()
        var ids = Set<String>()
        var kept = Set<[Int]>()
        for item in ordered {
            if item.finding.action.kind == .report {
                kept.insert(item.position)
            } else if let key = item.key {
                guard !(0...key.count).contains(where: { paths.contains(Array(key.prefix($0))) }) else {
                    continue
                }
                paths.insert(key)
            } else {
                guard ids.insert(item.finding.id).inserted else { continue }
            }
            kept.insert(item.position)
        }
        return kept
    }

    private static func key(_ path: String) -> [Substring] {
        StorageLocation.physical(URL(filePath: path)).path.precomposedStringWithCanonicalMapping.lowercased()
            .split(separator: "/")
    }

    /// Build a context with a fresh liveness census and the saved policy.
    package static func context(bollard: Bool, projectFolders: [URL], now: Date = .now) async -> TidyContext {
        let home = URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory)
        return TidyContext(
            home: home, temporary: StorageLocation.physical(FileManager.default.temporaryDirectory), now: now,
            liveness: await Liveness.capture(bollard: bollard), policy: TidyPolicy.load(),
            projectFolders: projectFolders)
    }

    /// Re-check and act on each finding of an approved plan, recording every outcome in the journal.
    /// `.manual`, `.cli` and `.mcp` mean a person approved this exact plan, so review findings may act.
    /// `.scheduled` and `.hook` are unattended: they act only on findings whose rule mode is `.automatic`, and only
    /// when `policy.automatic` is on. Returns a run with a single skip when another tidy holds the lock.
    package static func apply(_ plan: TidyPlan, trigger: TidyTrigger, context: TidyContext) async -> TidyRun {
        let attended = [.manual, .cli, .mcp].contains(trigger)
        return await TidyExecutor().apply(plan, trigger: trigger, attended: attended, context: context)
    }

    /// Survey, purge expired grace items, then apply every automatic finding unattended.
    /// Used by the schedule, CLI `--tidy`, MCP `tidy` without a plan, and hooks.
    package static func tidy(trigger: TidyTrigger, context: TidyContext) async -> (TidySurvey, TidyRun) {
        await TidyExecutor().tidy(trigger: trigger, context: context)
    }

    /// Update `status.json` with a survey's pending bytes and projects. See `TidyStatus` for the schema.
    package static func publish(_ survey: TidySurvey, context: TidyContext) async {
        await TidyExecutor().publish(survey: survey, context: context)
    }
}
