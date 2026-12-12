import Foundation
import Testing
@testable import MUTXCore

struct PreviewTests {
    @Test func rehearsalUsesRealDirtyTreesAndLeavesThemAlone() async throws {
        let example = try await Example()
        defer { withExtendedLifetime(example) {} }
        let repo = try await Repository.open(example.folder)
        #expect(repo.defaultBase.name == "main")
        #expect(repo.sources.count == 5)
        let inputs = try Example.selection.map { name in
            Input(try #require(repo.sources.first { $0.name == name }))
        }
        let meter = try #require(inputs.last?.source.folder)
        let checkout = Git(at: meter)
        let index = try await checkout.text("rev-parse", "--path-format=absolute", "--git-path", "index")
        let bytes = try Data(contentsOf: URL(fileURLWithPath: index))
        let before = try await checkout.text("status", "--porcelain")
        let original = try await checkout.text("show-ref")
        let count = try await checkout.text("count-objects")
        func objectDates() throws -> [URL: Date] {
            var result = [URL: Date]()
            let objects = repo.commonDirectory.appendingPathComponent("objects")
            let files = try #require(
                FileManager.default.enumerator(
                    at: objects, includingPropertiesForKeys: [.contentModificationDateKey]))
            for case let file as URL in files {
                result[file] = try file.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate
            }
            return result
        }
        let dates = try objectDates()
        #expect(!dates.isEmpty)
        let preview = try await Preview.make(repository: repo, base: repo.defaultBase, inputs: inputs)
        #expect(preview.merge.isClean)
        #expect(preview.files.first?.path == "Mix/levels.sh")
        #expect(preview.shared == 1)
        #expect(preview.files.count == 4)
        #expect(preview.omitted == 1)
        #expect(preview.snapshots.last?.localCount == 1)
        let patch = try await preview.patch(for: "Mix/levels.sh")
        #expect(patch.text.contains("+vocal_gain=6"))
        #expect(patch.text.contains("+master_gain=4"))
        let voice = try await preview.patch(for: "Mix/levels.sh", contributor: 0)
        #expect(voice.text.contains("+vocal_gain=6"))
        #expect(!voice.text.contains("+master_gain=4"))
        let exported = try await preview.exportPatch()
        _ = try await Git(at: example.folder).run(["apply", "--check", "-"], input: exported)
        #expect(try await checkout.text("show-ref") == original)
        #expect(try await checkout.text("count-objects") == count)
        #expect(try objectDates() == dates)
        #expect(try await checkout.text("status", "--porcelain") == before)
        #expect(try Data(contentsOf: URL(fileURLWithPath: index)) == bytes)
    }

    @Test func conflictStopsBeforeLaterBranchesAndCannotBeExported() async throws {
        let example = try await Example()
        defer { withExtendedLifetime(example) {} }
        let repo = try await Repository.open(example.folder)
        let inputs = try ["mix/vocals", "mix/soft-voice", "player/meters"].map { name in
            Input(try #require(repo.sources.first { $0.name == name }))
        }
        let preview = try await Preview.make(repository: repo, base: repo.defaultBase, inputs: inputs)
        #expect(!preview.merge.isClean)
        #expect(preview.merge.stoppedAt == 1)
        #expect(preview.merge.conflicts == ["Mix/levels.sh"])
        #expect(preview.files.first?.conflict == true)
        #expect(preview.files.first { $0.path == "Player/meter.conf" }?.change == nil)
        let conflict = try await preview.patch(for: "Mix/levels.sh")
        #expect(conflict.text.contains("<<<<<<<"))
        #expect(conflict.lines.contains { $0.style == .conflict && $0.text.contains("mix/soft-voice") })
        #expect(!conflict.text.contains("mix/soft-voice"))
        await #expect(throws: Failure.self) { try await preview.exportPatch() }
    }

    @Test func newFilesRequireAnExactSelection() async throws {
        let example = try await Example()
        defer { withExtendedLifetime(example) {} }
        let repo = try await Repository.open(example.folder)
        let source = try #require(repo.sources.first { $0.name == "player/meters" })
        let folder = try #require(source.folder)
        let weird = "Player/-weird\tfile\n☕️.txt"
        try Data("safe".utf8).write(to: folder.appendingPathComponent(weird))
        try Data("example".utf8).write(to: folder.appendingPathComponent(".env"))
        let preview = try await Preview.make(
            repository: repo, base: repo.defaultBase, inputs: [Input(source, newFiles: [weird])])
        #expect(preview.files.contains { $0.path == weird })
        #expect(preview.omitted == 2)
        #expect(!preview.files.contains { $0.path == ".env" })
        let committed = try await Preview.make(
            repository: repo, base: repo.defaultBase, inputs: [Input(source, edits: false)])
        #expect(committed.files.isEmpty)
        await #expect(throws: Failure.self) {
            try await Preview.make(
                repository: repo, base: repo.defaultBase, inputs: [Input(source, newFiles: ["../other"])])
        }
    }
}
