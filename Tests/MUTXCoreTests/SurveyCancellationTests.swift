import Foundation
import Testing

@testable import MUTXCore

@Suite(.attended) struct SurveyCancellationTests {
    @Test func cancellingOneMemoCallerKeepsTheSharedWalkAlive() async throws {
        let memo = SurveyMemo<Int>()
        let (events, started) = AsyncStream<Void>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { started.finish(); release.finish() }
        let first = Task {
            try await memo.value("projects") {
                started.yield(())
                for await _ in gate {}
                return 42
            }
        }
        var iterator = events.makeAsyncIterator()
        _ = await iterator.next()
        let second = Task {
            try await memo.value("projects") { throw Failure("Expected a single walk.") }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while memo.waitingCount < 2, ContinuousClock.now < deadline { await Task.yield() }
        try #require(memo.waitingCount == 2)

        first.cancel()
        release.finish()
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(try await second.value == 42)
        #expect(memo.finished("projects") == 42)
        #expect(memo.waitingCount == 0)
    }

    @Test(arguments: [false, true])
    func cancellingTheLastCallerStopsEvenASupersededWalk(replaced: Bool) async throws {
        let memo = SurveyMemo<Int>()
        let (events, signal) = AsyncStream<Bool>.makeStream()
        defer { signal.finish() }
        let caller = Task {
            try await memo.value("old") {
                signal.yield(false)
                try? await Task.sleep(for: .seconds(5))
                signal.yield(Task.isCancelled)
                return 1
            }
        }
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == false)
        if replaced { #expect(try await memo.value("new") { 2 } == 2) }
        caller.cancel()
        await #expect(throws: CancellationError.self) { try await caller.value }
        #expect(await iterator.next() == true)
        #expect(memo.finished("old") == nil)
        if replaced { #expect(memo.finished("new") == 2) }
        #expect(try await memo.value("old") { 3 } == 3)
        #expect(memo.waitingCount == 0)
    }

    @Test func cancelledDiscoveryDiscardsPartialResultsAndStopsListing() async throws {
        let fixture = try TidyFixture()
        let root = try fixture.folder("projects")
        for project in ["a", "b", "c"] { _ = try fixture.folder("projects/\(project)/node_modules") }
        let context = fixture.context()
        await Task {
            var read = 0
            let entries = Toolchain.list(root, untilCancelled: true) { _, _ in
                read += 1
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }
            #expect(read == 1 && entries.isEmpty)
            let walk = DependencyScan.walk([root])
            #expect(walk.stopped == root && walk.folders.isEmpty && walk.links.isEmpty)
            await #expect(throws: CancellationError.self) {
                try await DependencyScan.discover([root], context: context)
            }
        }.value
        let retry = try await DependencyScan.discover([root], context: context)
        #expect(retry.stopped == nil && retry.folders.count == 3)
    }

    private struct WaitingRule: TidyRule {
        let id: String
        let started: AsyncStream<String>.Continuation
        let census: Task<Bool, Never>
        var title: String { id }
        var summary: String { "Waits for the shared census." }
        var group: TidyGroup { .worktrees }
        var safety: TidySafety { .recoverable }
        var defaultHours: Int { 1 }
        func territory(in context: TidyContext) -> [URL] { [] }
        func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {}

        func findings(in context: TidyContext) async throws -> [TidyFinding] {
            started.yield(id)
            guard await census.value else { throw CancellationError() }
            return []
        }
    }

    @Test func cancellingOneSurveyStopsSchedulingAndLeavesOtherCallersRunning() async throws {
        let fixture = try TidyFixture()
        let context = fixture.context()
        let (events, started) = AsyncStream<String>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let census = Task {
            for await _ in gate {}
            return !Task.isCancelled
        }
        defer {
            release.finish()
            started.finish()
        }
        let count = TidyEngine.concurrentRules
        let rules = (0..<(count * 2)).map { WaitingRule(id: "rule-\($0)", started: started, census: census) }
        let other = WaitingRule(id: "other", started: started, census: census)
        let first = Task { await TidyEngine.survey(context, rules: rules, seconds: 10) }
        let second = Task { await TidyEngine.survey(context, rules: [other], seconds: 10) }
        var iterator = events.makeAsyncIterator()
        var running = Set<String>()
        for _ in 0...count {
            let rule = try #require(await iterator.next())
            running.insert(rule)
        }
        #expect(running == Set(rules.prefix(count).map(\.id) + [other.id]))

        first.cancel()
        let stopped = await first.value
        release.finish()
        let result = await second.value
        started.finish()
        #expect(stopped.outcomes.isEmpty)
        #expect(await iterator.next() == nil)
        #expect(result.outcomes.map(\.rule) == [other.id])
        #expect(result.outcomes.first?.problem == nil)
        #expect(await census.value)
    }

    @Test func cancelledSurveyPreservesTheLastPublishedFindings() async throws {
        let fixture = try TidyFixture()
        let context = fixture.context()
        let rule = StubRule(id: "scratch")
        let executor = fixture.executor([rule])
        let item = try fixture.file("home/scratch/output")
        let finding = try fixture.finding(item, rule: rule.id)
        let complete = TidySurvey(
            date: context.now,
            outcomes: [.init(rule: rule.id, findings: [finding], problem: nil, seconds: 0)],
            liveness: context.liveness.summary)
        await executor.publish(survey: complete, context: context)
        let pending = fixture.support.appending(path: "pending.json")
        let status = fixture.support.appending(path: "status.json")
        let prior = try Data(contentsOf: pending)
        let totals = try Data(contentsOf: status)
        #expect(TidyStatus.read(from: fixture.support)?.pending.items == 1)

        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let stopped = await TidyEngine.survey(context, rules: [rule], seconds: 10)
            #expect(stopped.outcomes.isEmpty)
            await executor.publish(survey: stopped, context: context)
        }.value
        #expect(try Data(contentsOf: pending) == prior)
        #expect(try Data(contentsOf: status) == totals)
    }
}
