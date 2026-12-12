import Foundation
import Testing
@testable import MUTXCore

struct SinceCheckTests {
    @Test func showsEditsEvenWhenAFileReturnsToBase() async throws {
        let example = try await Example()
        defer { withExtendedLifetime(example) {} }
        let repo = try await Repository.open(example.folder)
        let meter = try #require(repo.sources.first { $0.name == "player/meters" })
        let folder = try #require(meter.folder)
        let path = "Player/meter.conf"
        let inputs = [Input(meter)]
        let original = try await Preview.make(repository: repo, base: repo.defaultBase, inputs: inputs)
        let check = try await original.check(command: Example.command)
        #expect(check.passed)
        let evidence = Evidence(preview: original, command: Example.command, combined: check)

        try Data("meter=stereo\nhold_ms=650\n".utf8).write(to: folder.appendingPathComponent(path))
        let current = try await Preview.make(
            repository: repo.reloaded(), base: repo.defaultBase, inputs: inputs)
        #expect(current.signature != evidence.signature)
        #expect(current.report(evidence: evidence).contains("No check recorded"))
        let review = try await SinceCheck(evidence: evidence, current: current)
        #expect(review.changes.map(\.path) == [path])
        let patch = try await review.patch(for: #require(review.changes.first))
        #expect(patch.text.contains("-hold_ms=850"))
        #expect(patch.text.contains("+hold_ms=650"))

        try await Git(at: folder).text("restore", "--", path)
        let reverted = try await Preview.make(
            repository: repo.reloaded(), base: repo.defaultBase, inputs: inputs)
        #expect(reverted.files.isEmpty)
        let removal = try await SinceCheck(evidence: evidence, current: reverted)
        #expect(removal.changes.map(\.path) == [path])
        let restored = try await removal.patch(for: #require(removal.changes.first))
        #expect(restored.text.contains("+meter=mono"))
        #expect(restored.text.contains("-hold_ms=850"))

        try Data("meter=stereo\nhold_ms=850\n".utf8).write(to: folder.appendingPathComponent(path))
        let same = try await Preview.make(repository: repo.reloaded(), base: repo.defaultBase, inputs: inputs)
        #expect(same.signature == evidence.signature)
        #expect(try await SinceCheck(evidence: evidence, current: same).changes.isEmpty)
    }

    @Test func largeDiffHasBoundedLayoutAndDoesNotInventContent() {
        let text = "@@ -1 +1,50000 @@\n" + String(repeating: "+a\n", count: 50_000)
        let patch = Patch(text: text, truncated: false, binary: false)
        #expect(patch.truncated)
        #expect(patch.lines.count == 2_500)
        #expect(patch.lines.last?.after == 2_499)
        #expect(patch.text == text)
    }
}
