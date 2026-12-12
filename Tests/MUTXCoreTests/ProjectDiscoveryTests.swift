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

    @Test func emptyRepositoryKeepsItsIdentityAndOriginThroughTheFirstCommit() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let git = Git(at: scratch.url)
        try await git.text("init", "--template=", "-q", "-b", "main")
        try await git.text("config", "remote.origin.url", "https://github.com/Studio/New.git")
        try Data("Start".utf8).write(to: scratch.url.appendingPathComponent("README"))
        try await git.text("add", "README")
        let empty = try await ProjectDiscovery.scan(roots: [scratch.url, scratch.url])
        let project = try #require(empty.projects.first)
        #expect(empty.projects.count == 1)
        #expect(empty.skipped == 0)
        #expect(empty.missingByProject.isEmpty)
        #expect(project.worktrees.isEmpty)
        #expect(project.id == scratch.url.appendingPathComponent(".git").resolvingSymlinksInPath().path)
        #expect(project.name == scratch.url.lastPathComponent)
        #expect(project.folder.path == scratch.url.resolvingSymlinksInPath().path)
        #expect(project.githubName == "Studio/New")

        try await git.text("commit", "-qm", "Start")
        let head = try await git.text("rev-parse", "HEAD")
        let refreshed = try await ProjectDiscovery.resolve([project.folder])
        let committed = try #require(refreshed.projects.first)
        #expect(refreshed.skipped == 0)
        #expect(refreshed.missingByProject.isEmpty)
        #expect(committed.id == project.id)
        #expect(committed.githubName == project.githubName)
        #expect(committed.worktrees.map(\.branch) == ["main"])
        #expect(committed.worktrees.map(\.head) == [head])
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
        #expect(third.missingByProject == [project.id: 1])
        try await git.text("worktree", "prune", "--expire=now")
        let pruned = try await ProjectDiscovery.scan(roots: [root])
        #expect(pruned.projects == first.projects)
        #expect(pruned.skipped == 0)
        #expect(pruned.missingByProject.isEmpty)
    }

    @Test func countsUnavailableCheckoutsOncePerProjectAndKeepsBrokenRepositoriesSeparate() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let root = scratch.url
        let first = try await checkout(root.appendingPathComponent("first"))
        let second = try await checkout(root.appendingPathComponent("second"))
        for (index, git) in [first, second, first].enumerated() {
            let missing = root.appendingPathComponent("missing-\(index)")
            try await git.text("worktree", "add", "-q", "--detach", missing.path)
            try FileManager.default.removeItem(at: missing)
        }
        let broken = root.appendingPathComponent("broken")
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: false)
        try Data("broken".utf8).write(to: broken.appendingPathComponent(".git"))
        let scanned = try await ProjectDiscovery.scan(roots: [root, root, first.directory, broken])
        let firstID = first.directory.appendingPathComponent(".git").resolvingSymlinksInPath().path
        let secondID = second.directory.appendingPathComponent(".git").resolvingSymlinksInPath().path
        #expect(scanned.projects.map(\.id) == [firstID, secondID])
        #expect(scanned.skipped == 4)
        #expect(scanned.missingByProject == [firstID: 2, secondID: 1])

        let partial = try await ProjectDiscovery.resolve([second.directory, broken, second.directory, broken])
        #expect(partial.projects.map(\.id) == [secondID])
        #expect(partial.skipped == 2)
        #expect(partial.missingByProject == [secondID: 1])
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
        #expect(result.missingByProject.isEmpty)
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
