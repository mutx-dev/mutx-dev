import Foundation
import Testing
@testable import MUTXCore

struct ProjectDiscoveryTests {
    private func checkout(_ folder: URL) async throws -> Git {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let git = Git(at: folder)
        try await git.text("init", "--template=", "-q", "-b", "main")
        try await git.text("commit", "--allow-empty", "-qm", "Start")
        return git
    }

    @Test func linkedCheckoutFindsTheWholeProjectAndRefreshesMissingWorktrees() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let root = scratch.url.appendingPathComponent("Agents")
        let main = scratch.url.appendingPathComponent("Sound: 東京")
        let linked = root.appendingPathComponent("session/agent one")
        let detached = scratch.url.appendingPathComponent("Other work")
        let git = try await checkout(main)
        try await git.text("worktree", "add", "-qb", "agent/one", linked.path)
        let first = try await ProjectDiscovery.scan(roots: [root, root, linked])
        let project = try #require(first.projects.first)
        #expect(first.skipped == 0)
        #expect(first.projects.count == 1)
        #expect(project.id == main.appendingPathComponent(".git").resolvingSymlinksInPath().path)
        #expect(project.name == main.lastPathComponent)
        #expect(project.folder.path == main.resolvingSymlinksInPath().path)
        #expect(project.worktrees.map(\.branch) == ["main", "agent/one"])
        #expect(project.githubName == nil)

        try await git.text("worktree", "add", "-q", "--detach", detached.path)
        let second = try await ProjectDiscovery.scan(roots: [scratch.url, main, linked])
        #expect(second.projects.count == 1)
        #expect(second.projects.first?.id == project.id)
        #expect(second.projects.first?.worktrees.count == 3)
        let other = try #require(second.projects.first?.worktrees.first { $0.branch == nil })
        #expect(other.id == detached.resolvingSymlinksInPath().path)
        let head = try await git.text("rev-parse", "HEAD")
        #expect(other.head == head)

        try FileManager.default.removeItem(at: detached)
        let third = try await ProjectDiscovery.scan(roots: [scratch.url, main, linked])
        #expect(third.projects == first.projects)
        #expect(third.skipped == 1)
        try await git.text("worktree", "prune", "--expire=now")
        let pruned = try await ProjectDiscovery.scan(roots: [root])
        #expect(pruned.projects == first.projects)
        #expect(pruned.skipped == 0)
    }

    @Test func skipsDependencyTreesHiddenFoldersSymlinksAndGitInternals() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let root = scratch.url.appendingPathComponent("Workspace")
        let parent = root.appendingPathComponent("group/project")
        let nested = parent.appendingPathComponent("tools/another")
        _ = try await checkout(parent)
        _ = try await checkout(nested)
        let outside = scratch.url.appendingPathComponent("outside")
        _ = try await checkout(outside)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("alias"), withDestinationURL: outside)
        for ignored in [".hidden", "node_modules", ".build", "Caches", "group/project/.git/private"] {
            _ = try await checkout(root.appendingPathComponent(ignored + "/ignored"))
        }
        let result = try await ProjectDiscovery.scan(roots: [root, parent, root])
        #expect(result.projects.map(\.name) == ["another", "project"])
        #expect(result.skipped == 0)
    }

    @Test func unavailableRootsAndInvalidRepositoriesDoNotDiscardUsableProjects() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let root = scratch.url
        _ = try await checkout(root.appendingPathComponent("valid"))
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("broken/.git"), withIntermediateDirectories: true)
        let missing = root.appendingPathComponent("gone")
        let result = try await ProjectDiscovery.scan(roots: [root, missing, missing])
        #expect(result.projects.map(\.name) == ["valid"])
        #expect(result.skipped == 2)
    }

    @Test func readsOnlyTheGitHubOwnerAndRepositoryFromOrigin() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let git = try await checkout(scratch.url)
        let cases: [(String, String?)] = [
            ("git@github.com:Owner/one.two.git", "Owner/one.two"),
            ("ssh://git@github.com:22/Owner/Project.git", "Owner/Project"),
            ("https://user:example@GitHub.com/Owner/Repo.git/?private=example", "Owner/Repo"),
            ("https://github.com.evil.example/Owner/Repo.git", nil),
            ("https://github.com/Owner/Repo/extra", nil),
            ("git@internal.example:Owner/Repo.git", nil),
        ]
        for (origin, expected) in cases {
            try await git.text("config", "remote.origin.url", origin)
            let result = try await ProjectDiscovery.scan(roots: [scratch.url])
            let project = try #require(result.projects.first)
            #expect(project.githubName == expected)
            #expect(!String(reflecting: project).contains("example"))
        }
    }
}
