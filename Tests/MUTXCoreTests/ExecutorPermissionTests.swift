import Foundation
import Testing

@testable import MUTXCore

@Suite(.attended) struct ExecutorPermissionTests {
    /// Change settings at a specific boundary without sleeping or racing a background task.
    private struct Rule: TidyRule {
        let id = "scratch"
        let title = "Scratch"
        let summary = "Temporary output."
        let group = TidyGroup.temporary
        let safety = TidySafety.regenerable
        let defaultHours = 1
        let items: [TidyFinding]
        var scanning: @Sendable () throws -> Void = {}
        var validating: @Sendable () throws -> Void = {}

        func territory(in context: TidyContext) -> [URL] { [context.home] }
        func findings(in context: TidyContext) async throws -> [TidyFinding] {
            try scanning()
            return items
        }
        func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
            try validating()
        }
    }

    private func automatic(_ files: TidyFixture) throws -> TidyPolicy {
        let file = files.support.appending(path: "policy.json")
        try TidyPolicy.update(at: file) {
            $0.automatic = true
            $0.consented = ["scratch"]
            $0.graceHours = 1
        }
        var policy = TidyPolicy.load(from: file)
        policy.home = files.home.path
        return policy
    }

    /// The fixture's clock runs two hours ahead, so this receipt is eligible for the next purge.
    private func expiredTrash(_ files: TidyFixture, policy: TidyPolicy) async throws -> String {
        let previous = try files.file("home/previous.tmp")
        let plan = TidyPlan(findings: [try files.finding(previous, rule: "scratch")], created: Date())
        let run = await files.executor([Rule(items: [])]).apply(
            plan, trigger: .scheduled, context: files.context(policy: policy))
        return try #require(run.entries.first?.trashed)
    }

    @Test func switchingOffDuringTheSurveyPreservesTrashAndNewFindings() async throws {
        let files = try TidyFixture()
        let policy = try automatic(files)
        let previous = try await expiredTrash(files, policy: policy)
        let target = try files.file("home/next.tmp")
        let file = files.support.appending(path: "policy.json")
        let rule = Rule(
            items: [try files.finding(target, rule: "scratch")],
            scanning: {
                try TidyPolicy.update(at: file) { $0.automatic = false }
            })
        let (survey, run) = await files.executor([rule]).tidy(
            trigger: .scheduled, context: files.context(policy: policy))
        #expect(survey.candidates.map(\.path) == [target.path])
        #expect(!TidyPolicy.load(from: file).automatic)
        #expect(run.purge == nil && run.entries.isEmpty)
        #expect(run.skipped.first?.reason.contains("settings") == true)
        #expect(FileManager.default.fileExists(atPath: previous))
        #expect(FileManager.default.fileExists(atPath: target.path))
    }

    @Test func aSettingsChangeAfterTheCensusStillPreventsPurge() async throws {
        let files = try TidyFixture()
        let policy = try automatic(files)
        let previous = try await expiredTrash(files, policy: policy)
        var executor = files.executor([])
        let file = executor.policyFile
        executor.space = { _ in
            do { try TidyPolicy.update(at: file) { $0.graceHours = 0 } } catch { Issue.record(error) }
            return nil
        }
        let (_, run) = await executor.tidy(trigger: .scheduled, context: files.context(policy: policy))
        #expect(TidyPolicy.load(from: file).graceHours == 0)
        #expect(run.skipped.first?.reason.contains("settings") == true)
        #expect(run.purge == nil && FileManager.default.fileExists(atPath: previous))
    }

    @Test(arguments: [TidyTrigger.manual, .scheduled, .hook])
    func aProtectionAddedDuringRevalidationStopsTheBatch(_ trigger: TidyTrigger) async throws {
        let files = try TidyFixture()
        let policy = try automatic(files)
        let items = try ["first", "second"].map { try files.file("home/" + $0 + ".tmp") }
        let plan = TidyPlan(findings: try items.map { try files.finding($0, rule: "scratch") }, created: Date())
        let file = files.support.appending(path: "policy.json")
        let rule = Rule(
            items: [],
            validating: {
                try TidyPolicy.update(at: file) { $0.protect(items[0]) }
            })
        let executor = files.executor([rule])
        let run = await executor.apply(plan, trigger: trigger, context: files.context(policy: policy))
        #expect(TidyPolicy.load(from: file).protects(items[0]))
        #expect(run.entries.isEmpty && run.skipped.count == 2)
        #expect(run.skipped.allSatisfy { $0.reason.contains("settings") })
        #expect(await executor.journal.failures(of: run.id).isEmpty)
        #expect(items.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test func aSwitchChangeBetweenMovesKeepsTheFirstReceiptAndStopsTheRest() async throws {
        let files = try TidyFixture()
        let policy = try automatic(files)
        let items = try ["first", "second"].map { try files.file("home/" + $0 + ".tmp") }
        let rule = Rule(items: try items.map { try files.finding($0, rule: "scratch") })
        var executor = files.executor([rule])
        let file = executor.policyFile
        let move = executor.trash
        executor.trash = { url in
            let result = try move(url)
            try TidyPolicy.update(at: file) { $0.automatic = false }
            return result
        }
        let (_, run) = await executor.tidy(trigger: .scheduled, context: files.context(policy: policy))
        #expect(run.entries.map(\.original) == [items[0].path])
        #expect(run.skipped.count == 1 && run.skipped.first?.reason.contains("settings") == true)
        #expect(await executor.journal.undoable(run.entries) == Set(run.entries.map(\.id)))
        #expect(FileManager.default.fileExists(atPath: items[1].path))
    }

    @Test func aRemovedOrMalformedPolicyCannotAuthorizeAnOldPlan() async throws {
        let files = try TidyFixture()
        let saved = try automatic(files)
        let target = try files.file("home/target.tmp")
        let plan = TidyPlan(findings: [try files.finding(target, rule: "scratch")], created: Date())
        let executor = files.executor([Rule(items: [])])
        try FileManager.default.removeItem(at: executor.policyFile)
        let removed = await executor.apply(plan, trigger: .cli, context: files.context(policy: saved))
        #expect(removed.entries.isEmpty && removed.skipped.first?.reason.contains("settings") == true)
        try Data("{".utf8).write(to: executor.policyFile)
        let unreadable = TidyPolicy.load(from: executor.policyFile)
        let manual = await executor.apply(plan, trigger: .manual, context: files.context(policy: unreadable))
        #expect(manual.entries.isEmpty && manual.skipped.first?.reason.contains("settings") == true)
        #expect(FileManager.default.fileExists(atPath: target.path))
    }

    @Test func manualReviewKeepsItsOwnOverridesWhenAutomaticIsOff() async throws {
        let files = try TidyFixture()
        let target = try files.file("home/target.tmp")
        let kept = try files.file("home/kept.tmp")
        let executor = files.executor([Rule(items: [])])
        try TidyPolicy.update(at: executor.policyFile) { $0.hours["scratch"] = 1 }
        let saved = TidyPolicy.load(from: executor.policyFile)
        let context = NukeLevel.moab.context(files.context(policy: saved), keeping: [kept])
        let plan = TidyPlan(
            findings: try [target, kept].map { try files.finding($0, rule: "scratch") }, created: Date())
        let run = await executor.apply(plan, trigger: .manual, context: context)
        #expect(!saved.automatic && run.entries.map(\.original) == [target.path])
        #expect(run.skipped.first?.reason.contains("protected") == true)
        #expect(FileManager.default.fileExists(atPath: kept.path))
    }

    @Test(arguments: [true, false])
    func missingActivityStopsPurgeAndOrdinaryManualAndAutomaticMoves(_ bollard: Bool) async throws {
        let files = try TidyFixture()
        let policy = try automatic(files)
        let previous = try await expiredTrash(files, policy: policy)
        let target = try files.file("home/next.tmp")
        let rule = Rule(items: [try files.finding(target, rule: "scratch")])
        let good = Liveness(holders: [], programs: [], complete: true, bollard: bollard)
        let unavailable = Liveness(
            holders: [], programs: [], complete: bollard,
            bollardProblem: bollard ? "Unavailable" : nil)
        let reason = bollard ? "Bollard" : "every process"
        for (initial, latest) in [(good, unavailable), (unavailable, good)] {
            let context = files.context(liveness: initial, policy: policy)
            var executor = files.executor([rule])
            executor.census = { requested in
                #expect(requested == bollard)
                return latest
            }
            let (survey, scheduled) = await executor.tidy(trigger: .scheduled, context: context)
            #expect(survey.candidates.map(\.path) == [target.path])
            #expect(scheduled.purge == nil && scheduled.entries.isEmpty)
            #expect(scheduled.skipped.first?.reason.contains(reason) == true)
            #expect(FileManager.default.fileExists(atPath: previous))
            for trigger in [TidyTrigger.manual, .mcp] {
                let run = await executor.apply(
                    TidyPlan(findings: rule.items, created: Date()), trigger: trigger, context: context)
                #expect(run.entries.isEmpty && run.skipped.first?.reason.contains(reason) == true)
            }
            #expect(FileManager.default.fileExists(atPath: target.path))
        }
    }

    @Test func redoRequiresBollardWhenItWasRequested() async throws {
        let files = try TidyFixture()
        let target = try files.file("home/target.tmp")
        let plan = TidyPlan(findings: [try files.finding(target, rule: "scratch")], created: Date())
        let executor = files.executor([Rule(items: [])])
        let run = await executor.apply(plan, trigger: .manual, context: files.context())
        let entry = try #require(run.entries.first)
        #expect(await executor.restore([entry]).isEmpty)
        let context = files.context(
            liveness: Liveness(holders: [], programs: [], complete: true, bollard: true),
            policy: TidyPolicy.load(from: executor.policyFile))
        let redo = await executor.redo([entry], context: context)
        #expect(redo.entries.isEmpty && redo.skipped.first?.reason.contains("Bollard") == true)
        #expect(FileManager.default.fileExists(atPath: target.path))
    }
}
