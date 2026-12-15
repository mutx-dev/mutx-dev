import Foundation

extension SpaceReview {
    /// This path is separate from the developer batch. The caller must pass the IDs it just confirmed.
    package func apply(
        _ selection: Set<String>, created: Date, in context: TidyContext, progress: MoveProgress? = nil
    ) async -> TidyRun {
        var executor = TidyExecutor(rules: [PersonalMediaRule(), MacAppRule(), CopyReviewRule()])
        executor.progress = progress
        return await apply(selection, created: created, in: context, executor: executor)
    }

    func apply(_ selection: Set<String>, created: Date, in context: TidyContext, executor: TidyExecutor) async
        -> TidyRun
    {
        let eligible = findings.filter { selection.contains($0.id) }
        guard !selection.isEmpty, eligible.count == selection.count, Set(eligible.map(\.id)) == selection,
            Set(eligible.map(\.rule)).count == 1,
            eligible.allSatisfy({ item in
                guard item.action.kind == .trash else { return false }
                switch item.rule {
                case "personal-media", MacAppRule.ruleID: return true
                case CopyReviewRule.ruleID: return verifiedCopies.contains(item)
                default: return false
                }
            })
        else {
            var run = TidyRun(id: UUID().uuidString, trigger: .manual, started: context.now)
            run.finished = context.now
            run.skipped = [
                .init(finding: "", reason: "Your selection changed. Review these personal files again.")
            ]
            return run
        }
        return await executor.apply(
            TidyPlan(findings: eligible, created: created), trigger: .manual, context: context)
    }
}
