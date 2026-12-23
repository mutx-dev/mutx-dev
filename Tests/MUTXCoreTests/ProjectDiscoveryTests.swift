import Foundation
import Testing
@testable import MUTXCore

@Suite(.attended) struct ProjectDiscoveryTests {
    @Test func skipsDependencyTreesHiddenFoldersSymlinksAndGitInternals() async throws {
        let files = try TidyFixture()
        let root = try files.folder("projects")
        let project = try files.folder("projects/group/project")
        let git = Git(at: project)
        try await git.text("init", "--template=", "-q", "-b", "main")
        _ = try files.folder("projects/group/project/tools/nested/.git")
        _ = try files.folder("projects/group/project/.git/private/.git")
        let outside = try files.folder("outside")
        _ = try files.folder("outside/.git")
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "alias"), withDestinationURL: outside)
        for ignored in [
            ".hidden", ".build", "node_modules", "bower_components", "vendor", "Pods", "Carthage",
            "DerivedData", "Caches", "__pycache__", "venv", "build", "dist", "target", "coverage",
        ] {
            _ = try files.folder("projects/\(ignored)/ignored/.git")
        }
        #expect(WorktreeCensus.checkouts(under: root, depth: 1).isEmpty)
        #expect(WorktreeCensus.checkouts(under: root, depth: 5) == [project])

        try await git.text("commit", "--allow-empty", "-qm", "Start")
        let linked = root.appending(path: "linked", directoryHint: .isDirectory)
        try await git.text("worktree", "add", "-q", "--detach", linked.path)
        #expect(Set(WorktreeCensus.checkouts(under: root, depth: 5)) == [project, linked])
    }
}
