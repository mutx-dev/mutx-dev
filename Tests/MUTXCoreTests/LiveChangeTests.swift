import Foundation
import Testing
@testable import MUTXCore

struct LiveChangeTests {
    private func checkout(in scratch: Scratch) async throws -> Git {
        let git = Git(at: scratch.url.appendingPathComponent("source"))
        try await Git(at: scratch.url).text("init", "-q", "--template=", "-b", "main", git.directory.path)
        for name in ["left", "right"] {
            try Data("\(name)\n".utf8).write(to: git.directory.appendingPathComponent(name))
        }
        try await git.text("add", "--", ".")
        try await git.text("commit", "-qm", "Start")
        return git
    }

    @Test func selectedFilesCanBecomeTrackedButCannotDisappearSilently() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let git = try await checkout(in: scratch)
        let repo = try await Repository.open(git.directory)
        for name in ["stage", "intent", "selected", "omitted"] {
            try Data("draft\n".utf8).write(to: git.directory.appendingPathComponent(name))
        }
        let input = Input(repo.defaultBase, newFiles: ["stage", "intent", "selected"])
        try await git.text("add", "--", "stage")
        try await git.text("add", "-N", "--", "intent")
        try Data("revised\n".utf8).write(to: git.directory.appendingPathComponent("stage"))
        let index = repo.commonDirectory.appendingPathComponent("index")
        let before = try Data(contentsOf: index)
        let preview = try await Preview.make(repository: repo, base: repo.defaultBase, inputs: [input])
        let snapshot = try #require(preview.snapshots.first)
        #expect(snapshot.input.newFiles == ["selected"])
        #expect(Set(preview.changes.map(\.path)) == input.newFiles)
        #expect(preview.omitted == 1)
        #expect(try await preview.patch(for: "stage").text.contains("+revised"))
        #expect(try Data(contentsOf: index) == before)

        try FileManager.default.removeItem(at: git.directory.appendingPathComponent("selected"))
        await #expect(throws: Failure.self) {
            try await Preview.make(repository: repo, base: repo.defaultBase, inputs: [input])
        }
    }

    @Test func sameNamedDetachedCheckoutsAtOneCommitKeepSeparateEdits() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let git = try await checkout(in: scratch)
        for name in ["left", "right"] {
            let folder = scratch.url.appendingPathComponent("\(name)/checkouts/app")
            try await git.text("worktree", "add", "-q", "--detach", folder.path, "HEAD")
            try Data("edited\n".utf8).write(to: folder.appendingPathComponent(name))
        }
        let repo = try await Repository.open(git.directory)
        let sources = repo.sources.filter(\.isDetached).sorted { $0.name < $1.name }
        #expect(Set(sources.map(\.head)) == [repo.defaultBase.head])
        #expect(Set(sources.map(\.label)).count == 2)
        let preview = try await Preview.make(
            repository: repo, base: repo.defaultBase, inputs: sources.map { Input($0) })
        #expect(preview.merge.isClean)
        #expect(preview.files.first { $0.path == "left" }?.contributors == [0])
        #expect(preview.files.first { $0.path == "right" }?.contributors == [1])
    }

    @Test func simultaneousCheckoutsOfOneBranchKeepTheirOwnFiles() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let git = try await checkout(in: scratch)
        let other = scratch.url.appendingPathComponent("also-main")
        try await git.text("worktree", "add", "-q", "--force", other.path, "main")
        try Data("primary\n".utf8).write(to: git.directory.appendingPathComponent("left"))
        try Data("linked\n".utf8).write(to: other.appendingPathComponent("right"))
        let repo = try await Repository.open(git.directory)
        let first = try #require(repo.initialSource)
        let second = try #require(repo.sources.first { $0.folder?.lastPathComponent == "also-main" })
        #expect(first.id != second.id)
        #expect(!first.isDetached && !second.isDetached)
        #expect(first.head == second.head)
        let preview = try await Preview.make(
            repository: repo, base: repo.defaultBase, inputs: [Input(first), Input(second)])
        #expect(preview.snapshots[0].changes.map(\.path) == ["left"])
        #expect(preview.snapshots[1].changes.map(\.path) == ["right"])
    }

    @Test func snapshotRespectsLocalLineEndingsAndFileMode() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let git = try await checkout(in: scratch)
        try await git.text("config", "core.filemode", "false")
        try await git.text("config", "core.autocrlf", "true")
        let left = git.directory.appendingPathComponent("left")
        try Data("one\r\ntwo\r\n".utf8).write(to: left)
        let right = git.directory.appendingPathComponent("right")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: right.path)
        let repo = try await Repository.open(git.directory)
        let preview = try await Preview.make(
            repository: repo, base: repo.defaultBase, inputs: [Input(repo.defaultBase)])
        #expect(preview.changes.map(\.path) == ["left"])
        try await git.text("add", "-u")
        #expect(try await git.text("write-tree") == preview.merge.tree)
    }

    @Test func reloadingAfterPackingReadsTheNewCommitWithoutLaterEdits() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let git = try await checkout(in: scratch)
        let repo = try await Repository.open(git.directory)
        let original = try await Preview.make(repository: repo, base: repo.defaultBase, inputs: [])
        try await git.text("switch", "-qc", "feature")
        let file = git.directory.appendingPathComponent("left")
        try Data("committed\n".utf8).write(to: file)
        try await git.text("commit", "-qam", "Edit left")
        try await git.text("gc", "-q")
        let packs = repo.commonDirectory.appendingPathComponent("objects/pack")
        let entries = try FileManager.default.contentsOfDirectory(atPath: packs.path)
        #expect(entries.contains { $0.hasSuffix(".pack") })
        try Data("staged\n".utf8).write(to: file)
        try await git.text("add", "--", "left")
        try Data("working\n".utf8).write(to: file)
        let refreshed = try await repo.reloaded()
        let feature = try #require(refreshed.initialSource)
        let preview = try await Preview.make(
            repository: refreshed, base: refreshed.defaultBase, inputs: [Input(feature, edits: false)])
        #expect(preview.baseTree == original.baseTree)
        #expect(try await git.text("rev-parse", "HEAD^{tree}") == preview.merge.tree)
        #expect(try await preview.patch(for: "left").text.contains("+committed"))
    }
}
