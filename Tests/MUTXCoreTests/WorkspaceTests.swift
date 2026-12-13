import Foundation
import Testing
@testable import MUTX
@testable import MUTXCore

@MainActor
struct WorkspaceTests {
    private func wait(for condition: () -> Bool) async throws {
        for _ in 0..<900 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure("Workspace did not update.")
    }

    @Test func localChangesAreNarrowedToTheAffectedRepository() {
        let root = "/Projects"
        let git = "/Projects/Music/.git"
        let ordinary = WorkspaceEvents(
            paths: [
                "\(git)/objects/01/x", "\(git)/index.lock", "\(git)/worktrees/vocals/index",
                "\(git)/refs/heads/main.lock", "\(root)/main.swift",
            ],
            moved: ["\(root)/node_modules/lib"], roots: [root])
        #expect(!ordinary.rescan && ordinary.gitDirectories.isEmpty)
        let branch = WorkspaceEvents(
            paths: ["\(git)/HEAD", "\(git)/refs/heads/gain", "\(git)/worktrees/vocals/HEAD"],
            moved: [], roots: [root])
        #expect(!branch.rescan && branch.gitDirectories == [git])
        #expect(WorkspaceEvents(paths: [], moved: [], roots: [root]).rescan)
        #expect(WorkspaceEvents(paths: ["/Projects/Audio"], moved: ["/Projects/Audio"], roots: [root]).rescan)
    }

    @Test func workspaceIsOptInAndTracksNewRepositoriesAndExternalWorktrees() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let name = "dev.mutx.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        defer { _ = catalog.stop() }
        catalog.start(live: true)
        #expect(!catalog.configured && !catalog.scanning && !catalog.fetching)
        let root = scratch.url.appendingPathComponent("Code", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        catalog.configure([root, root], github: false)
        try await wait { !catalog.scanning }
        #expect(catalog.roots.count == 1 && catalog.projects.isEmpty)
        try #require(catalog.watching)
        let project = root.appendingPathComponent("Sound")
        let linked = scratch.url.appendingPathComponent(".codex/worktrees/2efd/Sound")
        let git = Git(at: root)
        try await git.text("init", "--template=", "-q", "-b", "main", project.path)
        let source = Git(at: project)
        try await source.text("commit", "--allow-empty", "-qm", "Initial")
        try await wait { catalog.projects.count == 1 }
        let first = try #require(catalog.projects.first)
        catalog.togglePin(first)
        try await source.text("worktree", "add", "-q", "--detach", linked.path)
        try await wait { catalog.projects.first?.worktrees.count == 2 }
        let added = try #require(catalog.projects.first?.worktrees.last)
        #expect(added.branch == nil && catalog.newCheckouts.contains(added.id))
        catalog.markSeen([added])
        #expect(!catalog.newCheckouts.contains(added.id))
        try await source.text("worktree", "remove", linked.path)
        try await wait { catalog.projects.first?.worktrees.count == 1 }
        let restored = WorkspaceCatalog(defaults: defaults)
        #expect(restored.roots == catalog.roots && restored.pins == [first.id])
        #expect(restored.projects.isEmpty && !restored.connected)
        catalog.setLive(false)
        #expect(!catalog.watching)
        catalog.configure([], github: false)
        let forgotten = WorkspaceCatalog(defaults: defaults)
        #expect(!forgotten.configured && forgotten.pins.isEmpty)
        #expect(FileManager.default.fileExists(atPath: project.path))
        #expect(catalog.stop().isEmpty)
    }

    @Test func inTheBackgroundNothingIsReadUntilMUTXComesBack() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let name = "dev.mutx.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        defer { _ = catalog.stop() }
        let root = scratch.url.appendingPathComponent("Code", isDirectory: true)
        let project = root.appendingPathComponent("Sound")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try await Git(at: root).text("init", "--template=", "-q", "-b", "main", project.path)
        let source = Git(at: project)
        try await source.text("commit", "--allow-empty", "-qm", "Initial")
        catalog.start(live: true)
        catalog.configure([root], github: false)
        try await wait { !catalog.scanning && catalog.projects.first?.worktrees.first?.branch == "main" }

        catalog.setAwake(false)
        #expect(catalog.watching)
        try await source.text("switch", "-qc", "gain")
        try await Task.sleep(for: .seconds(2))
        #expect(!catalog.scanning && catalog.projects.first?.worktrees.first?.branch == "main")

        catalog.setAwake(true)
        try await wait { catalog.projects.first?.worktrees.first?.branch == "gain" }
    }

    @Test func selectionOrderSurvivesOpeningAndMovedSourcesAreRejected() async throws {
        let name = "dev.mutx.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(false, forKey: "studio.live")
        let catalog = WorkspaceCatalog(defaults: defaults)
        let studio = Studio(catalog: catalog)
        defer { _ = studio.prepareForExit() }
        let sample = try await Example()
        defer { withExtendedLifetime(sample) {} }
        catalog.configure([sample.folder], github: false)
        try await wait { !catalog.scanning }
        let project = try #require(catalog.projects.first)
        let selected = try ["mix/master", "mix/vocals"].map { branch in
            try #require(project.worktrees.first { $0.branch == branch })
        }
        studio.showWorkspace()
        studio.open(project.folder, selecting: selected)
        try await wait { !studio.opening && !studio.refreshing }
        #expect(studio.inputs.map(\.source.name) == ["mix/master", "mix/vocals"])
        #expect(studio.preview?.merge.isClean == true)
        #expect(!studio.showingWorkspace && studio.canCheck)
        studio.showWorkspace()
        #expect(!studio.canCheck && !studio.canShare)
        let advanced = Git(at: selected[0].folder)
        try await advanced.text("commit", "--allow-empty", "-qm", "Advance")
        let head = try await advanced.text("rev-parse", "HEAD")
        studio.open(project.folder, selecting: selected)
        try await wait { !studio.opening && !studio.refreshing }
        #expect(studio.showingWorkspace && studio.error?.contains("changed") == true)
        #expect(studio.inputs.map(\.source.name) == ["mix/master", "mix/vocals"])
        #expect(studio.preview?.snapshots.first?.source.head == head)
        studio.showingWorkspace = false
        #expect(studio.canCheck && studio.canShare)

        studio.showWorkspace()
        try await Git(at: project.folder).text("worktree", "remove", selected[1].id)
        studio.open(project.folder, selecting: [selected[1]])
        try await wait { !studio.opening }
        #expect(studio.showingWorkspace && studio.error?.contains("changed") == true)
        studio.showingWorkspace = false
        #expect(!studio.canCheck && !studio.canShare)
        try await wait { !studio.refreshing }
        #expect(studio.previewError?.contains("moved") == true)
        #expect(!studio.canCheck && !studio.canShare)
        #expect(studio.inputs.map(\.source.name) == ["mix/master", "mix/vocals"])
    }

    @Test func checkedRepositoriesSurviveATemporaryFailureButNotLossOfAccess() async throws {
        let suite = "dev.mutx.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "workspace.github")
        let catalog = WorkspaceCatalog(defaults: defaults)
        defer { _ = catalog.stop() }
        let first = GitHubRepo(fullName: "Orbit/Tape", isPrivate: false, archived: false)
        let second = GitHubRepo(fullName: "Orbit/Keys", isPrivate: true, archived: false)
        catalog.fetchGitHub { [first, second] }
        try await wait { !catalog.fetching }
        catalog.cloneChoices = [first.id, second.id]
        catalog.fetchGitHub { throw Failure("Offline") }
        try await wait { !catalog.fetching }
        #expect(catalog.githubError == "Offline")
        #expect(catalog.repositories.isEmpty)
        #expect(catalog.cloneChoices == [first.id, second.id])
        catalog.fetchGitHub { [second] }
        try await wait { !catalog.fetching }
        #expect(catalog.githubError == nil)
        #expect(catalog.repositories == [second])
        #expect(catalog.cloneChoices == [second.id])
        #expect(WorkspaceCatalog(defaults: defaults).cloneChoices.isEmpty)
        catalog.configure([], github: false)
        #expect(catalog.repositories.isEmpty && catalog.cloneChoices.isEmpty)
    }

    @Test func backgroundCloningPreservesLocalFocusAndFindsEmptyProjects() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let suite = "dev.mutx.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = scratch.url
        let existing = folder.appendingPathComponent("Mix")
        try await Git(at: folder).text("init", "--template=", "-q", "-b", "main", existing.path)
        try await Git(at: existing).text("commit", "--allow-empty", "-qm", "Start")
        defaults.set([folder.path], forKey: "workspace.roots")
        defaults.set(true, forKey: "workspace.github")
        let catalog = WorkspaceCatalog(defaults: defaults)
        defer { _ = catalog.stop() }
        let clone = GitHubRepo(fullName: "Orbit/Keys", isPrivate: true, archived: false)
        let other = GitHubRepo(fullName: "Orbit/Bass", isPrivate: false, archived: false)
        catalog.scan()
        catalog.fetchGitHub { [clone, other] }
        try await wait { !catalog.fetching && !catalog.scanning }
        let local = try #require(catalog.projects.first)
        catalog.onGitHub = true
        catalog.cloneChoices = [clone.id, other.id]
        catalog.clone([clone, other], into: folder) { repo, root in
            if repo == other { throw Failure("Interrupted") }
            let target = root.appendingPathComponent(repo.fullName, isDirectory: true)
            try await Git(at: root).text("init", "--template=", "-q", "-b", "main", target.path)
            try await Git(at: target).text(
                "config", "remote.origin.url", "https://github.com/\(repo.fullName).git")
            return target
        }
        try #require(catalog.cloning)
        catalog.selectedID = local.id
        catalog.onGitHub = false
        try await wait { !catalog.cloning && !catalog.scanning }
        #expect(catalog.selectedID == local.id)
        #expect(catalog.cloneReport?.contains("Cloned 1 of 2") == true)
        #expect(catalog.cloneChoices == [other.id])
        let empty = try #require(catalog.projects.first { $0.githubName == clone.fullName })
        #expect(empty.worktrees.isEmpty && catalog.skipped == 0)
        catalog.setLive(true)
        try await wait { !catalog.scanning }
        try #require(catalog.watching)
        try await Git(at: empty.folder).text("commit", "--allow-empty", "-qm", "First")
        try await wait { catalog.projects.first(where: { $0.id == empty.id })?.worktrees.count == 1 }
        #expect(catalog.newCheckouts.contains(empty.folder.path))
        #expect(catalog.selectedID == local.id)
    }

    @Test func refreshingAnIncompleteProjectKeepsOtherSkipCounts() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let suite = "dev.mutx.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = scratch.url.appendingPathComponent("Code")
        let linked = scratch.url.appendingPathComponent("DeletedCheckout")
        try await Git(at: scratch.url).text("init", "--template=", "-q", "-b", "main", root.path)
        let git = Git(at: root)
        try await git.text("commit", "--allow-empty", "-qm", "Start")
        try await git.text("worktree", "add", "-q", "--detach", linked.path)
        try FileManager.default.removeItem(at: linked)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("Broken/.git"), withIntermediateDirectories: true)
        let catalog = WorkspaceCatalog(defaults: defaults)
        defer { _ = catalog.stop() }
        catalog.start(live: true)
        catalog.configure([root], github: false)
        try await wait { !catalog.scanning }
        try #require(catalog.watching && catalog.projects.count == 1 && catalog.skipped == 2)
        try await git.text("worktree", "prune", "--expire=now")
        try await git.text("commit", "--allow-empty", "-qm", "Advance")
        let next = try await git.text("rev-parse", "HEAD")
        try await wait { catalog.projects.first?.worktrees.first?.head == next }
        #expect(catalog.skipped == 1)
        try await git.text("commit", "--allow-empty", "-qm", "Again")
        let last = try await git.text("rev-parse", "HEAD")
        try await wait { catalog.projects.first?.worktrees.first?.head == last }
        #expect(catalog.skipped == 1)
    }
}
