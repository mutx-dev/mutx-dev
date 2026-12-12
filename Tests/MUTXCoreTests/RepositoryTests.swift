import Foundation
import Testing
@testable import MUTXCore

struct RepositoryTests {
    private func checkout(in scratch: Scratch) async throws -> Git {
        let folder = scratch.url.appendingPathComponent("Session: 東京")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let git = Git(at: folder)
        try await git.text("init", "--quiet", "--template=", "-b", "main")
        try Data("*.cache\n".utf8).write(to: folder.appendingPathComponent(".gitignore"))
        for path in ["title", "credits", "old", "obsolete"] {
            try Data("\(path)\n".utf8).write(to: folder.appendingPathComponent(path))
        }
        try await git.text("add", "--", ".")
        try await git.text("commit", "-qm", "Initial session")
        return git
    }

    @Test func localEditsOnBaseExportTheDiskVersionToAFreshCopy() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let git = try await checkout(in: scratch)
        let folder = git.directory
        let copy = scratch.url.appendingPathComponent("clean")
        try FileManager.default.copyItem(at: folder, to: copy)
        func write(_ text: String, to path: String) throws {
            try Data(text.utf8).write(to: folder.appendingPathComponent(path))
        }
        try write("staged\n", to: "title")
        try write("added\n", to: "new")
        try write("changed\n", to: "credits")
        try write("temporary\n", to: "temporary")
        try await git.text("add", "--", "title", "new", "credits", "temporary")
        try await git.text("rm", "-q", "--", "obsolete")
        try await git.text("mv", "--", "old", "新: name")
        try write("staged\nextra line\n", to: "title")
        for path in ["credits", "temporary"] {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(path))
        }
        try write("ignored", to: "build.cache")
        try write("unselected", to: "notes")
        let path = ":(glob)波形.bin"
        let bytes = Data([0, 0xff, 5, 0, 7])
        try bytes.write(to: folder.appendingPathComponent(path))
        let staged = try await git.bytes(["diff", "--cached", "--binary"])
        let repo = try await Repository.open(folder)
        let base = repo.defaultBase
        let preview = try await Preview.make(
            repository: repo, base: base, inputs: [Input(base, newFiles: [path])])
        #expect(preview.merge.isClean)
        #expect(
            Set(preview.changes.map(\.path)) == ["title", "new", "old", "新: name", "credits", "obsolete", path])
        #expect(preview.snapshots.first?.localCount == 7)
        #expect(preview.omitted == 1)
        #expect(try await preview.patch(for: path).binary)
        #expect(try await git.bytes(["diff", "--cached", "--binary"]) == staged)

        let fresh = Git(at: copy)
        try await fresh.text("update-index", "--refresh")
        let patch = try await preview.exportPatch()
        _ = try await fresh.run(["apply", "--index", "-"], input: patch)
        #expect(try await fresh.text("write-tree") == preview.merge.tree)
        #expect(try await fresh.text("show", ":title") == "staged\nextra line")
        #expect(try Data(contentsOf: copy.appendingPathComponent(path)) == bytes)
        await #expect(throws: Failure.self) {
            try await Preview.make(
                repository: repo, base: base, inputs: [Input(base, newFiles: ["build.cache"])])
        }
    }

    @Test func committedMergeAndDiffAttributesApplyInAnEmptyWorkspace() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let git = try await checkout(in: scratch)
        let folder = git.directory
        try Data("title merge=union\ncredits -merge -diff\n".utf8).write(
            to: folder.appendingPathComponent(".gitattributes"))
        try Data("one\ntwo\nthree\n".utf8).write(to: folder.appendingPathComponent("credits"))
        try await git.text("add", ".")
        try await git.text("commit", "-qm", "Choose attributes")
        for (branch, credits) in [("A", "A\ntwo\nthree\n"), ("B", "one\ntwo\nB\n")] {
            try await git.text("switch", "-qc", branch, "main")
            try Data(credits.utf8).write(to: folder.appendingPathComponent("credits"))
            try Data("\(branch)\n".utf8).write(to: folder.appendingPathComponent("title"))
            try await git.text("commit", "-qam", "Edit \(branch)")
        }
        try await git.text("switch", "-q", "main")
        let repo = try await Repository.open(folder)
        let inputs = try ["A", "B"].map { branch in
            Input(try #require(repo.sources.first { $0.name == branch }))
        }
        let preview = try await Preview.make(repository: repo, base: repo.defaultBase, inputs: inputs)
        #expect(preview.merge.conflicts == ["credits"])
        #expect(preview.snapshots[0].changes.first { $0.path == "credits" }?.binary == true)
        let title = try await preview.patch(for: "title")
        #expect(title.text.contains("+A"))
        #expect(title.text.contains("+B"))
    }

    @Test func changedSubmoduleCommitCountsAsALocalChange() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let git = try await checkout(in: scratch)
        let root = git.directory
        let child = Git(at: root.appendingPathComponent("engine"))
        try await git.text("init", "--template=", "-q", "-b", "main", child.directory.path)
        try await child.text("commit", "--allow-empty", "-qm", "Start")
        try await git.text("add", "engine")
        try await git.text("commit", "-qm", "Pin engine")
        try await child.text("commit", "--allow-empty", "-qm", "Advance engine")
        let repo = try await Repository.open(root)
        let preview = try await Preview.make(
            repository: repo, base: repo.defaultBase, inputs: [Input(repo.defaultBase)])
        #expect(preview.snapshots.first?.localCount == 1)
        #expect(preview.changes.first?.submodule == true)
        #expect(try await preview.check(command: "test ! -e engine/.git").passed)
    }

    @Test func sha256ObjectIDsArePreservedInReportsAndPatches() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let git = Git(at: scratch.url)
        try await git.text("init", "--object-format=sha256", "--template=", "-q", "-b", "main")
        let file = git.directory.appendingPathComponent("session")
        try Data("first\n".utf8).write(to: file)
        try await git.text("add", ".")
        try await git.text("commit", "-qm", "Start session")
        try Data("later\n".utf8).write(to: file)
        let repo = try await Repository.open(git.directory)
        let preview = try await Preview.make(
            repository: repo, base: repo.defaultBase, inputs: [Input(repo.defaultBase)])
        #expect(preview.merge.tree.count == 64)
        #expect(preview.report().contains(preview.merge.tree))
        let patch = try await preview.exportPatch()
        _ = try await git.run(["apply", "--cached", "-"], input: patch)
        #expect(try await git.text("write-tree") == preview.merge.tree)
    }

    @Test func detachedCheckoutAlreadyContainsTheOtherInput() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let git = try await checkout(in: scratch)
        try await git.text("switch", "-qc", "feature")
        try Data("feature\n".utf8).write(to: git.directory.appendingPathComponent("title"))
        try await git.text("commit", "-qam", "Edit title")
        let folder = scratch.url.appendingPathComponent("detached take")
        try await git.text("worktree", "add", "-q", "--detach", folder.path, "feature")
        let linked = Git(at: folder)
        let title = folder.appendingPathComponent("title")
        try Data("second take\n".utf8).write(to: title)
        try await linked.text("commit", "-qam", "Refine title")
        try Data("final take\n".utf8).write(to: title)
        let repo = try await Repository.open(folder)
        let detached = try #require(repo.initialSource)
        #expect(detached.isDetached)
        #expect(repo.defaultBase.name == "main")
        let feature = try #require(repo.sources.first { $0.name == "feature" })
        let preview = try await Preview.make(
            repository: repo, base: repo.defaultBase, inputs: [Input(detached), Input(feature)])
        #expect(preview.merge.isClean)
        #expect(preview.merge.tree == preview.snapshots.first?.tree)
        #expect(preview.files.first?.contributors == [0, 1])
        #expect(try await preview.patch(for: "title").text.contains("+final take"))
        #expect(try await preview.patch(for: "title", contributor: 1).text.contains("+feature"))
        #expect(try await linked.text("rev-parse", "HEAD") == detached.head)
        #expect(try await linked.text("status", "--porcelain") == " M title")
    }
}
