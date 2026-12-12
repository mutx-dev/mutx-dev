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

    @Test func selectionOrderSurvivesOpeningAndMovedSourcesAreRejected() async throws {
        let name = "dev.mutx.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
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
        try await Git(at: selected[0].folder).text("commit", "--allow-empty", "-qm", "Advance")
        studio.open(project.folder, selecting: selected)
        try await wait { !studio.opening }
        #expect(studio.showingWorkspace && studio.error?.contains("changed") == true)
        #expect(studio.inputs.map(\.source.name) == ["mix/master", "mix/vocals"])
    }
}
