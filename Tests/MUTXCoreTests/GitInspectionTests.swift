import Foundation
import Testing

@testable import MUTXCore

@Suite(.attended) struct GitInspectionTests {
    private func checkout(_ files: TidyFixture, at path: String) async throws -> Git {
        let git = Git(at: try files.folder(path))
        try await git.text("init", "-q", "--template=", "-b", "main")
        _ = try files.file(path + "/.gitattributes", "*.txt filter=custom\n")
        _ = try files.file(path + "/tracked.txt", "before\n")
        try await git.text("add", "--all")
        try await git.text("commit", "-qm", "Initial")
        return git
    }

    @Test(arguments: ["clean", "process", "include", "worktree", "promisor"])
    func checkoutInspectionsRefuseExternalHelpers(_ source: String) async throws {
        let files = try TidyFixture()
        let git = try await checkout(files, at: "repo")
        let marker = files.root.appending(path: "filter-ran")
        let command = "touch '\(marker.path)' && cat"
        let index = git.directory.appending(path: ".git/index")
        let original = try Data(contentsOf: index)
        let checkout = try await Checkout(containing: git.directory)
        _ = try await WorktreeState.capture(git.directory)
        #expect(try await checkout.lastEdit() == nil)
        switch source {
        case "worktree":
            try await git.text("config", "extensions.worktreeConfig", "true")
            try await git.text("config", "--worktree", "filter.custom.clean", command)
        case "include":
            let include = try files.file("included", "[filter \"custom\"]\n\tclean = \(command)\n")
            try await git.text("config", "include.path", include.path)
        case "promisor":
            try await git.text("config", "remote.origin.promisor", "true")
        default:
            try await git.text("config", "filter.custom." + source, command)
        }
        _ = try files.file("repo/tracked.txt", "edited\n")
        await #expect(throws: Failure.self) { try await WorktreeState.capture(git.directory) }
        await #expect(throws: Failure.self) { try await checkout.lastEdit() }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(try Data(contentsOf: index) == original)
    }

    @Test func checksEmbeddedGitlinksEvenWithoutGitmodules() async throws {
        let files = try TidyFixture()
        let git = try await checkout(files, at: "outer")
        let child = try await checkout(files, at: "outer/embedded repo")
        let head = try await child.text("rev-parse", "HEAD")
        try await git.text("update-index", "--add", "--cacheinfo", "160000", head, "embedded repo")
        try await git.text("commit", "-qm", "Gitlink")
        _ = try await WorktreeState.capture(git.directory)

        _ = try files.file("outer/embedded repo/tracked.txt", "edited\n")
        await #expect(throws: Failure.self) { try await WorktreeState.capture(git.directory) }
        let marker = files.root.appending(path: "child-filter-ran")
        try await child.text("config", "filter.custom.clean", "touch '\(marker.path)' && cat")
        await #expect(throws: Failure.self) { try await WorktreeState.capture(git.directory) }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test(arguments: ["../elsewhere", "/elsewhere", "hop/child", "linked-config"])
    func submoduleDiscoveryRejectsRedirectedPaths(_ path: String) async throws {
        let files = try TidyFixture()
        let root = try files.folder("outer")
        let elsewhere = try files.folder("elsewhere")
        _ = try files.folder("elsewhere/child")
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "hop"), withDestinationURL: elsewhere)
        let config = "[submodule \"lib\"]\n\tpath = \(path)\n"
        if path == "linked-config" {
            let other = try files.file("elsewhere/config", config)
            try FileManager.default.createSymbolicLink(
                at: root.appending(path: ".gitmodules"), withDestinationURL: other)
        } else {
            _ = try files.file("outer/.gitmodules", config)
        }
        let result = try await WorktreeCensus.submodules(in: root)
        #expect(result.paths.isEmpty)
        #expect(!result.problems.isEmpty)
    }
}
