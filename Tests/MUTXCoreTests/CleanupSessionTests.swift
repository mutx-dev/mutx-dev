import Foundation
import Testing

@testable import MUTX
@testable import MUTXCore

@MainActor
@Suite(.attended) struct CleanupSessionTests {
    @Test func cleanupIsTheOnlyLandingPageEvenWithOldProjectSettings() throws {
        let suite = "CleanupSessionTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "workspace.github")
        defaults.set(true, forKey: "studio.live")
        defaults.set(["/Users/example/Developer/Atlas"], forKey: "studio.recent")
        let session = CleanupSession(defaults: defaults)
        #expect(session.section == .tidy)
        #expect(session.roots.isEmpty)
        #expect(session.pinnedFolders.isEmpty)
        #expect(AppSection.allCases == [.tidy, .storage, .usage])
    }

    @Test func formerGitPinsKeepWholeProjectsEvenWhenTheFolderListIsCleared() throws {
        let suite = "CleanupSessionTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appending(
            path: UUID().uuidString, directoryHint: .isDirectory)
        let project = root.appending(path: "Atlas", directoryHint: .isDirectory)
        let another = root.appending(path: "Beacon", directoryHint: .isDirectory)
        defaults.set([root.path], forKey: "workspace.roots")
        defaults.set([project.path + "/.git", project.path, another.path], forKey: "workspace.pins")
        let session = CleanupSession(defaults: defaults)
        #expect(session.roots == [root])
        #expect(session.pinnedFolders.map(\.path) == [project.path, another.path])
        session.setRoots([])
        let restored = CleanupSession(defaults: defaults)
        #expect(restored.roots.isEmpty)
        #expect(restored.pinnedFolders.map(\.path) == [project.path, another.path])
        restored.unpin(another)
        #expect(CleanupSession(defaults: defaults).pinnedFolders.map(\.path) == [project.path])
    }

    @Test func sharedCleanupRootsArePhysicalAndUnique() throws {
        let suite = "CleanupSessionTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let project = home.appending(path: "Code", directoryHint: .isDirectory)
        let alias = home.appending(path: "Shortcut", directoryHint: .isDirectory)
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        try fm.createSymbolicLink(at: alias, withDestinationURL: project)
        let session = CleanupSession(defaults: defaults)
        session.setRoots([project, alias, project])
        #expect(session.roots.map(\.path) == [project.resolvingSymlinksInPath().path])
        #expect(defaults.stringArray(forKey: "workspace.roots") == session.roots.map(\.path))
        #expect(Discovery.canAdd(project))
        #expect(!Discovery.canAdd(fm.homeDirectoryForCurrentUser))
        #expect(!Discovery.canAdd(URL(filePath: "/")))
        #expect(!Discovery.canAdd(URL(filePath: "/Volumes/Backup")))
    }

    @Test func monitoringDoesNotBroadenCleanupScope() throws {
        let suite = "CleanupSessionTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let project = home.appending(path: "Developer", directoryHint: .isDirectory)
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        let alias = home.appending(path: "Home", directoryHint: .isDirectory)
        try fm.createSymbolicLink(at: alias, withDestinationURL: fm.homeDirectoryForCurrentUser)
        let monitor = MonitorOptions(folders: [home.appending(path: "Downloads")], bollard: true)
        defaults.set(try JSONEncoder().encode(monitor), forKey: "monitor.options")
        defaults.set(
            [
                project.path, "/", fm.homeDirectoryForCurrentUser.path, "/Volumes/Backup",
                "relative", alias.path, project.path,
            ], forKey: "workspace.roots")
        let session = CleanupSession(defaults: defaults)
        let scheduled = HeadlessEnvironment.settings(defaults: defaults)
        #expect(session.roots.map(\.path) == [project.resolvingSymlinksInPath().path])
        #expect(scheduled.folders == session.roots)
        #expect(scheduled.bollard)
        session.setRoots([alias, fm.homeDirectoryForCurrentUser, URL(filePath: "/")])
        #expect(session.roots.isEmpty)
        #expect(HeadlessEnvironment.settings(defaults: defaults).folders.isEmpty)
        #expect(defaults.data(forKey: "monitor.options") != nil)
    }

    @Test func reopeningForPermissionsKeepsChoicesAndExplicitlyEmptyScopes() throws {
        let home = FileManager.default.temporaryDirectory
        let chosen = home.appending(path: "Selected", directoryHint: .isDirectory)
        let found = Discovery(harnesses: [], projectFolders: [home.appending(path: "Suggested")], bollard: true)
        let draft = SetupSelection(folders: [chosen], bollard: false, login: true)
        let data = try JSONEncoder().encode(draft)
        let restored = SetupSelection.resume(saved: data, existing: nil, found: found)
        #expect(restored.folders.map(\.path) == [chosen.resolvingSymlinksInPath().path])
        #expect(restored.login && !restored.bollard)
        let empty = SetupSelection.resume(saved: nil, existing: [], found: found, previouslyPaired: false)
        #expect(empty.folders.isEmpty && !empty.bollard)
        let removed = try JSONEncoder().encode(SetupSelection())
        #expect(SetupSelection.resume(saved: removed, existing: [chosen], found: found).folders.isEmpty)
    }

    @Test func restartingSetupHonorsTurningWorktreesOff() {
        var policy = TidyPolicy()
        policy.modes = ["landed-agent-worktrees": .automatic, "abandoned-agent-worktrees": .off]
        SetupSelection.setWorktrees(false, in: &policy)
        #expect(policy.modes["landed-agent-worktrees"] == .review)
        #expect(policy.modes["abandoned-agent-worktrees"] == .off)
        SetupSelection.setWorktrees(true, in: &policy)
        #expect(policy.modes["landed-agent-worktrees"] == .automatic)
        #expect(policy.modes["abandoned-agent-worktrees"] == .automatic)
    }
}
