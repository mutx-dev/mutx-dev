import Foundation
import Testing
@testable import MUTXCore

struct CheckTests {
    @Test func isolatesTheTwoPassingBranchesThatFailTogether() async throws {
        let example = try await Example()
        defer { withExtendedLifetime(example) {} }
        let repository = try await Repository.open(example.folder)
        let inputs = try Example.selection.map { name in
            Input(try #require(repository.sources.first { $0.name == name }))
        }
        let preview = try await Preview.make(
            repository: repository, base: repository.defaultBase, inputs: inputs)
        let command = Example.command
        let full = try await preview.check(command: command)
        #expect(full.status == 1)
        #expect(full.log.contains("clips by 2 dB"))
        #expect(full.tree == preview.merge.tree)
        var evidence = Evidence(preview: preview, command: command, combined: full)
        #expect(preview.comparisonPlan == [[], [0], [1], [2], [0, 1], [0, 2], [1, 2]])
        for item in preview.comparisonPlan {
            let check = try await preview.check(command: command, indices: item)
            evidence.comparisons.append(check)
            if !check.passed { break }
        }
        #expect(evidence.comparisons.count == 5)
        #expect(evidence.comparisons.first?.tree == preview.baseTree)
        #expect(evidence.comparisons.dropLast().allSatisfy { $0.passed })
        #expect(evidence.diagnosis == .pair(0, 1))
        let report = preview.report(evidence: evidence)
        #expect(report.contains("exit 1"))
        #expect(report.contains("PASS"))
        #expect(!report.contains(command))
        #expect(!report.contains("clips by 2 dB"))
        #expect(preview.report(evidence: evidence, includeCommand: true).contains(command))
        let different = try await Preview.make(
            repository: repository, base: repository.defaultBase, inputs: Array(inputs.reversed()))
        #expect(different.report(evidence: evidence).contains("No check recorded"))
    }

    @Test func diskChangesInChecksDoNotReachWorktreesOrLaterRuns() async throws {
        let example = try await Example()
        defer { withExtendedLifetime(example) {} }
        let repository = try await Repository.open(example.folder)
        let source = try #require(repository.sources.first { $0.name == "mix/master" })
        let preview = try await Preview.make(
            repository: repository, base: repository.defaultBase, inputs: [Input(source)])
        let check = try await preview.check(
            command: "test ! -e .git && echo edited > Mix/levels.sh && touch scratch")
        #expect(check.passed)
        let clean = try await preview.check(command: "test ! -e scratch && " + Example.command)
        #expect(clean.passed)
        #expect(try await Git(at: #require(source.folder)).text("status", "--porcelain").isEmpty)
        let failed = try await preview.check(command: "exit 19")
        var evidence = Evidence(preview: preview, command: "exit 19", combined: failed)
        evidence.comparisons.append(try await preview.check(command: "exit 19", indices: []))
        #expect(evidence.diagnosis == .base)
    }

    @Test func aSuccessfulFormatterCannotHideAFailedBuild() async throws {
        let example = try await Example()
        defer { withExtendedLifetime(example) {} }
        let repo = try await Repository.open(example.folder)
        let input = Input(try #require(repo.sources.first { $0.name == "mix/master" }))
        let preview = try await Preview.make(repository: repo, base: repo.defaultBase, inputs: [input])
        let failed = try await preview.check(command: "false | cat")
        #expect(!failed.passed)
        let success = try await preview.check(command: "echo ready | cat")
        #expect(success.passed)
        #expect(success.log == "ready\n")
    }

    @Test func conflictingCombinationsNeverRun() async throws {
        let example = try await Example()
        defer { withExtendedLifetime(example) {} }
        let repo = try await Repository.open(example.folder)
        let inputs = try ["mix/vocals", "mix/soft-voice"].map { name in
            Input(try #require(repo.sources.first { $0.name == name }))
        }
        let preview = try await Preview.make(repository: repo, base: repo.defaultBase, inputs: inputs)
        await #expect(throws: Failure.self) { try await preview.check(command: "exit 0") }
    }
}
