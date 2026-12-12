import Foundation
import Testing
@testable import MUTXCore

struct WatchTests {
    @Test func ignoresOnlyIrrelevantMetadataAndUntrackedBuildOutputs() async throws {
        let example = try await Example()
        defer { withExtendedLifetime(example) {} }
        let repo = try await Repository.open(example.folder)
        let source = try #require(repo.sources.first { $0.name == "player/meters" })
        let folder = try #require(source.folder)
        let events = WatchedFiles(repository: repo, inputs: [Input(source)])
        let common = repo.commonDirectory.path
        try Data(".build/\nPlayer/*\n".utf8).write(to: folder.appendingPathComponent(".gitignore"))
        #expect(await !events.affectsPreview([common + "/index.lock", common + "/objects/01/new"]))
        #expect(await events.affectsPreview([common + "/refs/heads/main"]))
        #expect(await events.affectsPreview([common + "/worktrees/track-2/index"]))
        #expect(await !events.affectsPreview([folder.path + "/.build/a.o", folder.path + "/Player/notes.md"]))
        #expect(await events.affectsPreview([folder.path + "/.build/a.o", folder.path + "/Player/meter.conf"]))
        #expect(await events.affectsPreview([folder.path + "/.gitignore"]))
        #expect(await events.affectsPreview([]))
    }
}
