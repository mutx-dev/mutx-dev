import Foundation
import Testing
@testable import MUTX
@testable import MUTXCore

@MainActor
struct StudioTests {
    private func settle(_ studio: Studio) async throws {
        for _ in 0..<1200 {
            if !studio.opening && !studio.refreshing && !studio.running && !studio.requiresRefresh {
                if let error = studio.error { throw Failure(error) }
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure("Studio did not settle.")
    }

    @Test func priorCheckSurvivesAStoppedRerunAndChangedInputSelection() async throws {
        let studio = Studio()
        defer { studio.closeRepository() }
        studio.open()
        try await settle(studio)
        studio.command = "test -e Mix/levels.sh"
        studio.beginCheck()
        try await settle(studio)
        let first = try #require(studio.evidence?.combined)
        #expect(first.passed)
        #expect(studio.matches)

        studio.refresh()
        #expect(!studio.matches)
        try await settle(studio)
        #expect(studio.matches)
        studio.command = "sleep 30"
        studio.beginCheck()
        studio.stop()
        try await settle(studio)
        #expect(studio.evidence?.combined.id == first.id)
        #expect(studio.interruption != nil)

        let meters = try #require(studio.inputs.last)
        studio.setEdits(meters.id, include: true)
        #expect(!studio.refreshing)
        #expect(studio.tab == .checks)
        studio.setEdits(meters.id, include: true, files: ["Player/notes.md"])
        try await settle(studio)
        #expect(!studio.matches)
        let previous = try #require(studio.evidence)
        let comparison = try await SinceCheck(evidence: previous, current: #require(studio.preview))
        #expect(comparison.changes.map(\.path) == ["Player/notes.md"])
        studio.command = "test -e Player/notes.md"
        studio.beginCheck()
        try await settle(studio)
        #expect(studio.matches)
        #expect(studio.interruption == nil)
        #expect(studio.evidence?.combined.id != first.id)
    }

    @Test func alternativesTestTheRestAndKeepTheOriginalCheckDate() async throws {
        let studio = Studio()
        defer { studio.closeRepository() }
        studio.open()
        try await settle(studio)
        studio.beginCheck()
        try await settle(studio)
        let pair = try #require(studio.evidence)
        #expect(pair.diagnosis == .pair(0, 1))
        #expect(pair.options.map(\.indices) == [[1, 2], [0, 2]])
        #expect(pair.options.allSatisfy { $0.check == nil })
        studio.testAlternatives()
        try await settle(studio)
        let evidence = try #require(studio.evidence)
        #expect(evidence.diagnosis == pair.diagnosis)
        #expect(evidence.alternatives.count == 2)
        #expect(evidence.options.allSatisfy { $0.check?.passed == true })
        let candidate = try #require(evidence.options.last?.check)
        studio.chooseAlternative(candidate)
        #expect(!studio.matches)
        try await settle(studio)
        let adopted = try #require(studio.evidence)
        #expect(studio.matches)
        #expect(adopted.combined.tree == candidate.tree)
        #expect(adopted.combined.date == candidate.date)
        #expect(adopted.combined.indices == [0, 1])
        #expect(adopted.diagnosis == .passed)
        #expect(studio.inputs.map(\.source.name) == ["mix/vocals", "player/meters"])
        #expect(adopted.preview.report(evidence: adopted).contains("Combined · PASS"))
    }

    @Test func aPairReusesSoloRunsButNeverAdoptsAChangedTree() async throws {
        let studio = Studio()
        defer { studio.closeRepository() }
        studio.open()
        try await settle(studio)
        let meters = try #require(studio.inputs.last?.source)
        studio.toggle(meters)
        try await settle(studio)
        studio.beginCheck()
        try await settle(studio)
        let evidence = try #require(studio.evidence)
        #expect(evidence.diagnosis == .pair(0, 1))
        #expect(evidence.options.allSatisfy { $0.check?.passed == true })
        studio.testAlternatives()
        #expect(!studio.running)
        let candidate = try #require(evidence.options.last?.check)
        let voice = try #require(studio.inputs.first?.source.folder)
        try Data("changed\n".utf8).write(to: voice.appendingPathComponent("Mix/voice.conf"))
        studio.chooseAlternative(candidate)
        try await settle(studio)
        #expect(!studio.matches)
        #expect(studio.evidence?.combined.id == evidence.combined.id)
        #expect(studio.preview?.merge.tree != candidate.tree)
    }

    @Test func recoveringFromAMissingBranchPicksUpAnAdvancedBase() async throws {
        let studio = Studio()
        defer { studio.closeRepository() }
        studio.open()
        try await settle(studio)
        let original = try #require(studio.base)
        studio.toggle(original)
        try await settle(studio)
        studio.selectBase(original)
        #expect(studio.inputs.contains { $0.id == original.id })

        let git = Git(at: try #require(original.folder))
        try await git.text("branch", "transient")
        studio.refresh()
        try await settle(studio)
        let transient = try #require(studio.repository?.sources.first { $0.name == "transient" })
        studio.toggle(transient)
        try await settle(studio)
        try await git.text("branch", "-D", "transient")
        try await git.text("commit", "--allow-empty", "-qm", "Advance the base")
        let current = try await git.text("rev-parse", "HEAD")
        #expect(current != original.head)
        studio.refresh()
        try await settle(studio)
        #expect(studio.previewError != nil)
        #expect(!studio.canCheck)
        studio.toggle(transient)
        try await settle(studio)
        #expect(studio.canCheck)
        #expect(studio.preview?.base.head == current)
        #expect(studio.inputs.last?.source.head == current)
    }
}
