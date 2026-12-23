import CoreServices
import Darwin
import Foundation
import Testing

@testable import MUTXCore

/// Sizes a folder, so tests can see whether a survey measured again or reused what it kept.
private struct SizeRule: TidyRule {
    let id = "size"
    let title = "Size"
    let summary = "Measures one folder."
    let group = TidyGroup.temporary
    let safety = TidySafety.regenerable
    let defaultHours = 0
    let folder: URL

    func territory(in context: TidyContext) -> [URL] { [folder] }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        let stats = TreeStats.measure(folder)
        return [
            TidyFinding(
                rule: id, path: folder.path, title: "size", detail: "\(stats.files) files", bytes: stats.bytes,
                lastActivity: stats.newest, owner: nil, action: .trash, fingerprint: try Fingerprint.of(folder))
        ]
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        let stats = TreeStats.measure(folder)
        // Acting must see the disk as it is now, never a survey's cache.
        guard SurveyCache.current == nil, stats.bytes == finding.bytes, stats.newest == finding.lastActivity
        else {
            throw Failure("It changed after MUTX found it.")
        }
    }
}

/// Only one survey per process may hold the cache, so these run one at a time.
@Suite(.serialized, .attended)
struct SurveyCacheTests {
    private func write(_ url: URL, bytes: Int) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: url)
    }

    private func context(_ root: URL, support: URL) -> TidyContext {
        var context = TidyContext(
            home: root, temporary: root, now: Date(),
            liveness: Liveness(holders: [], programs: [], complete: true),
            policy: TidyPolicy(), projectFolders: [])
        context.caches = support
        return context
    }

    /// Waits until FSEvents has every change made so far, so a cache opened next starts after them. Otherwise their
    /// events may still arrive with later ids and, correctly, make the next survey measure again.
    private func settle(_ support: URL) {
        let now = FSEventsGetCurrentEventId()
        _ = DiskChanges.since(now, after: now, marker: support.appending(path: "settle"), timeout: 10)
    }

    /// Runs `body` with a cache opened in `support`, then saves it.
    private func session<T>(_ support: URL, home: URL, _ body: (SurveyCache) throws -> T) throws -> T {
        let cache = try #require(SurveyCache.begin(in: support, home: home))
        defer { cache.end() }
        return try SurveyCache.$current.withValue(cache) { try body(cache) }
    }

    private func walk(_ url: URL) -> TreeWalk { TreeWalk.walk(url, limit: .max, deadline: nil) }

    private func same(_ a: TreeWalk, _ b: TreeWalk) -> Bool {
        a.stats == b.stats && a.checkout == b.checkout && a.dataless == b.dataless
    }

    @Test func aChangeDeepInATreeIsMeasuredAgainAndAnUnchangedTreeIsReused() throws {
        let root = try TestScratch.folder()
        defer { TestScratch.remove(root) }
        let support = root.appending(path: "support", directoryHint: .isDirectory)
        let tree = root.appending(path: "tree", directoryHint: .isDirectory)
        let quiet = root.appending(path: "quiet", directoryHint: .isDirectory)
        try write(tree.appending(path: "a/b/c/d/file"), bytes: 10)
        try write(quiet.appending(path: "x/y/file"), bytes: 10)
        settle(support)

        let first = try session(support, home: root) { _ in (TreeWalk.of(tree), TreeWalk.of(quiet)) }
        #expect(first.0.bytes > 0)

        // Neither the root nor any folder above the change is touched by writing inside an existing file.
        let deep = try FileHandle(forWritingTo: tree.appending(path: "a/b/c/d/file"))
        try deep.seekToEnd()
        try deep.write(contentsOf: Data(repeating: 1, count: 200_000))
        try deep.close()
        try session(support, home: root) { cache in
            #expect(cache.walk(SurveyCache.fold(tree.path)) == nil)
            // FSEvents drops events when it falls behind; then nothing kept may be trusted.
            #expect(cache.walk(SurveyCache.fold(quiet.path)) != nil || cache.lostHistory)
            let again = TreeWalk.of(tree)
            #expect(same(again, walk(tree)))
            #expect(again.bytes > first.0.bytes)
            #expect(same(TreeWalk.of(quiet), walk(quiet)))
        }
    }

    @Test func aDeletedFolderDropsOutAndItsParentIsMeasuredAgain() throws {
        let root = try TestScratch.folder()
        defer { TestScratch.remove(root) }
        let support = root.appending(path: "support", directoryHint: .isDirectory)
        let parent = root.appending(path: "parent", directoryHint: .isDirectory)
        let child = parent.appending(path: "child", directoryHint: .isDirectory)
        try write(child.appending(path: "deep/file"), bytes: 50_000)
        try write(parent.appending(path: "keep"), bytes: 10)
        try session(support, home: root) { _ in
            _ = TreeWalk.of(parent)
            _ = TreeWalk.of(child)
        }

        try FileManager.default.removeItem(at: child)

        try session(support, home: root) { cache in
            #expect(cache.walk(SurveyCache.fold(child.path)) == nil)
            #expect(cache.walk(SurveyCache.fold(parent.path)) == nil)
            #expect(same(TreeWalk.of(parent), walk(parent)))
        }
    }

    @Test func anotherVolumeHistoryOrAnImpossibleEventIdStartsOver() throws {
        let root = try TestScratch.folder()
        defer { TestScratch.remove(root) }
        let support = root.appending(path: "support", directoryHint: .isDirectory)
        let tree = root.appending(path: "tree", directoryHint: .isDirectory)
        try write(tree.appending(path: "file"), bytes: 10)
        settle(support)
        try session(support, home: root) { _ in _ = TreeWalk.of(tree) }
        let file = support.appending(path: SurveyCache.fileName)
        let saved = try PropertyListDecoder().decode(SurveyCache.Store.self, from: Data(contentsOf: file))
        #expect(!saved.walks.isEmpty)

        func reopened(_ change: (inout SurveyCache.Store) -> Void) throws -> Bool {
            var store = saved
            change(&store)
            try PropertyListEncoder().encode(store).write(to: file)
            return try session(support, home: root) {
                $0.walk(SurveyCache.fold(tree.path)) != nil || $0.lostHistory
            }
        }
        #expect(try reopened { _ in })
        #expect(try !reopened { $0.volume = UUID().uuidString })
        #expect(try !reopened { $0.cursor = UInt64.max - 1 })
        #expect(try !reopened { $0.created = Date().addingTimeInterval(-SurveyCache.lifetime - 60) })
    }

    @Test func lostOrCoarseHistoryDropsWhatItCovers() {
        var store = SurveyCache.Store(volume: "v", cursor: 1, created: Date())
        let empty = SurveyCache.Folder(identity: PathIdentity(stat()), children: [])
        for path in ["/a/b", "/a/bc", "/a/x/y", "/z"] {
            store.walks[path] = TreeWalk()
            store.folders[path] = empty
        }
        var changes = DiskChanges.Found()
        changes.folders = ["/a/b/deep/er", "/z/inner"]
        changes.scans = ["/a/x"]
        var pruned = store
        SurveyCache.prune(&pruned, changes)
        #expect(Set(pruned.walks.keys) == ["/a/bc"])
        // A folder listing depends only on the folder's own entries.
        #expect(Set(pruned.folders.keys) == ["/a/b", "/a/bc", "/z"])

        changes = DiskChanges.Found()
        changes.everything = true
        pruned = store
        SurveyCache.prune(&pruned, changes)
        #expect(pruned.walks.isEmpty && pruned.folders.isEmpty)
    }

    @Test func eventsDroppedAfterTheReplayBeganLoseNothing() {
        let dropped = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped)
        let done = FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)
        let live = DiskChanges.Reader(marker: "/marker", start: 100)
        live.add("/a/b", 0, 90)
        live.add("/", dropped, 101)
        live.add("/", done, 0)
        #expect(live.done.wait(timeout: .now()) == .success)
        #expect(!live.found.everything && live.found.scans.isEmpty && live.found.folders == ["/a/b"])

        // Dropped before the replay began, so the history itself has a hole.
        let history = DiskChanges.Reader(marker: "/marker", start: 100)
        history.add("/", dropped, 99)
        history.add("/marker", 0, 101)
        history.add("/", done, 0)
        #expect(history.done.wait(timeout: .now()) == .success)
        #expect(history.found.everything && history.found.scans == ["/"])
    }

    @Test func linkedFilesChangedFromOutsideTheTreeAreNoticed() throws {
        let root = try TestScratch.folder()
        defer { TestScratch.remove(root) }
        let support = root.appending(path: "support", directoryHint: .isDirectory)
        let tree = root.appending(path: "tree", directoryHint: .isDirectory)
        let file = tree.appending(path: "a/linked")
        try write(file, bytes: 10)
        let outside = root.appending(path: "outside")
        #expect(link(file.path, outside.path) == 0)
        try session(support, home: root) { _ in _ = TreeWalk.of(tree) }

        // Writing through the outside link changes the file without an event inside the tree.
        let handle = try FileHandle(forWritingTo: outside)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 1, count: 300_000))
        try handle.close()

        try session(support, home: root) { _ in #expect(same(TreeWalk.of(tree), walk(tree))) }
    }

    @Test func aSurveySavesItselfAndReadsBackExactly() async throws {
        let root = try TestScratch.folder()
        defer { TestScratch.remove(root) }
        let support = root.appending(path: "support", directoryHint: .isDirectory)
        let folder = root.appending(path: "folder", directoryHint: .isDirectory)
        try write(folder.appending(path: "file"), bytes: 4096)
        let rules = [SizeRule(folder: folder)]
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)

        let survey = await TidyEngine.survey(context(root, support: support), rules: rules, seconds: 30)
        // Only a survey of every shipped rule is saved as the snapshot.
        #expect(TidySurvey.saved(in: support) == nil)
        survey.save(in: support)
        let saved = try #require(TidySurvey.saved(in: support))
        #expect(saved.date == survey.date)
        #expect(saved.findings == survey.findings)
        #expect(saved.outcomes.map(\.seconds) == survey.outcomes.map(\.seconds))
        #expect(saved.liveness == survey.liveness)
    }

    @Test func aSecondSurveyMeasuresChangesAndActingNeverUsesTheCache() async throws {
        let root = try TestScratch.folder()
        defer { TestScratch.remove(root) }
        let support = root.appending(path: "support", directoryHint: .isDirectory)
        let folder = root.appending(path: "folder", directoryHint: .isDirectory)
        try write(folder.appending(path: "a/b/file"), bytes: 4096)
        let rules = [SizeRule(folder: folder)]

        let first = await TidyEngine.survey(context(root, support: support), rules: rules, seconds: 30)
        try write(folder.appending(path: "a/b/more"), bytes: 100_000)
        let second = await TidyEngine.survey(context(root, support: support), rules: rules, seconds: 30)
        #expect(second.findings.first?.bytes == TreeStats.measure(folder).bytes)
        #expect(second.findings.first?.bytes != first.findings.first?.bytes)

        // A cache that still describes the first survey is bound around acting; acting must not see it.
        let stale = try #require(SurveyCache.begin(in: support, home: root))
        defer { stale.end() }
        var poisoned = TreeWalk.walk(folder, limit: .max, deadline: nil)
        poisoned.bytes = first.findings.first?.bytes ?? 0
        poisoned.root = PathIdentity.of(folder.path)
        stale.remember(poisoned, at: SurveyCache.fold(folder.path))
        let fixture = try TidyFixture()
        let executor = fixture.executor(rules)
        let run = await SurveyCache.$current.withValue(stale) {
            #expect(TreeStats.measure(folder).bytes == poisoned.bytes)
            return await executor.apply(
                TidyPlan(findings: second.findings, created: Date()), trigger: .manual,
                context: context(root, support: support))
        }
        #expect(run.skipped.isEmpty)
        #expect(run.entries.map(\.original) == [folder.path])
    }
}
