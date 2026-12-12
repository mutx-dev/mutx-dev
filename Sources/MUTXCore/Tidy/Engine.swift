import Foundation

/// Runs rules and applies plans. Owner: engine. Skeleton until the executor lands.
package enum TidyEngine {
    /// Every rule MUTX ships, in display order.
    package static var rules: [any TidyRule] { agentRules + worktreeRules + toolchainRules }

    package static func rule(_ id: String) -> (any TidyRule)? { rules.first { $0.id == id } }

    /// Run every rule whose mode is not `.off`, concurrently, each bounded and cancellable.
    package static func survey(_ context: TidyContext, rules: [any TidyRule] = rules) async -> TidySurvey {
        TidySurvey(date: context.now, outcomes: [], liveness: context.liveness.summary)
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
    /// Unattended triggers act only on findings whose rule mode is `.automatic` and only when `policy.automatic` is on.
    package static func apply(_ plan: TidyPlan, trigger: TidyTrigger, context: TidyContext) async -> TidyRun {
        TidyRun(id: plan.id, trigger: trigger, started: context.now)
    }

    /// Survey, then apply every automatic finding. Used by the schedule, CLI `--tidy` and hooks.
    package static func tidy(trigger: TidyTrigger, context: TidyContext) async -> (TidySurvey, TidyRun) {
        let survey = await survey(context)
        return (survey, await apply(TidyPlan(findings: [], created: context.now), trigger: trigger, context: context))
    }
}

/// Persistent record of every run and every item acted on. Owner: engine.
package actor TidyJournal {
    package static let shared = TidyJournal()
    package static var directory: URL { URL.applicationSupportDirectory.appending(path: "MUTX") }

    package func runs(limit: Int = 200) -> [TidyRun] { [] }
    /// Put a trashed entry back where it was. Never overwrites.
    package func restore(_ entry: TidyEntry) async throws {}
    /// Permanently remove MUTX's own trashed items older than the grace period. Only items MUTX moved, verified by identity.
    package func purge(graceHours: Int, now: Date) async -> Int64 { 0 }
    /// Bytes reclaimed by completed runs, for the overview.
    package func reclaimed(since: Date) -> Int64 { 0 }
}
