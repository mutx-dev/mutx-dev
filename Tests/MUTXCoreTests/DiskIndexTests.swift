import CoreServices
import Darwin
import Foundation
import Testing

@testable import MUTXCore

/// Home, `$TMPDIR` and `/private/tmp` stand-ins, with the saved index kept beside them.
private final class IndexFixture {
    let base: URL
    var home: URL { base.appending(path: "home", directoryHint: .isDirectory) }
    var temporary: URL { base.appending(path: "T", directoryHint: .isDirectory) }
    var shared: URL { base.appending(path: "shared", directoryHint: .isDirectory) }
    var support: URL { base.appending(path: "support", directoryHint: .isDirectory) }
    /// Further roots, such as the rest of a volume; none unless a test asks.
    var system: [String] = []
    var scope: DiskIndexScope {
        DiskIndexScope(home: home, temporary: temporary, shared: shared, fullDiskAccess: true, system: system)
    }

    init() throws {
        base = try TestScratch.folder()
        for folder in [home, temporary, shared] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    deinit { TestScratch.remove(base) }

    func write(_ path: String, bytes: Int) throws {
        let url = base.appending(path: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 5, count: bytes).write(to: url)
    }

    func url(_ path: String) -> URL { base.appending(path: path) }

    /// Waits until FSEvents has every change made so far, so the next open replays them.
    func settle() {
        let now = FSEventsGetCurrentEventId()
        _ = DiskChanges.since(now, after: now, marker: base.appending(path: "settle"), timeout: 10)
    }

    func open(kept: Bool = true) throws -> (DiskIndex, DiskIndexStatus) {
        try #require(try DiskIndex.openBlocking(scope, in: kept ? support : nil, rebuild: true))
    }

    /// Every root walked with fts, the way `TreeStats` measures.
    func bruteForce() -> (bytes: Int64, files: Int) {
        [home, temporary, shared].reduce((0, 0)) { total, root in
            let walk = TreeWalk.walk(root, limit: .max, deadline: nil)
            return (total.0 + walk.bytes, total.1 + walk.files)
        }
    }

    func indexed(_ index: DiskIndex) -> (bytes: Int64, files: Int) {
        let walks = [home, temporary, shared].compactMap { index.walk($0, limit: .max) }
        return (walks.reduce(0) { $0 + $1.bytes }, walks.reduce(0) { $0 + $1.files })
    }
}

private func same(_ indexed: TreeWalk?, _ walked: TreeWalk) -> Bool {
    guard let indexed else { return false }
    return indexed.stats == walked.stats && indexed.checkout == walked.checkout
        && indexed.dataless == walked.dataless
}

/// A busy Mac makes FSEvents lose history, or drop events across what a small fixture holds; either rebuilds.
private func lostEvents(_ status: DiskIndexStatus) -> Bool {
    ["FSEvents lost events", "FSEvents dropped events across most of the disk"].contains(status.rebuilt)
}

/// FSEvents history is shared by the whole Mac, so these run one at a time to keep replays short.
@Suite(.serialized, .attended)
struct DiskIndexTests {
    @Test func anOptionalIndexNeverWaitsForAnotherBuilder() throws {
        let f = try IndexFixture()
        let scope = f.scope
        _ = try f.open()
        let lock = Darwin.open(f.support.appending(path: "disk-index-\(scope.key).lock").path, O_RDWR)
        try #require(lock >= 0)
        defer { close(lock) }
        try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)

        // Release the lock even if a regression makes the probe block. A passing test never waits.
        let finished = DispatchSemaphore(value: 0)
        let timedOut = DispatchSemaphore(value: 0)
        let watchdog = DispatchGroup()
        DispatchQueue.global().async(group: watchdog) {
            if finished.wait(timeout: .now() + 5) == .timedOut {
                timedOut.signal()
                flock(lock, LOCK_UN)
            }
        }
        defer {
            finished.signal()
            watchdog.wait()
        }
        let result = try DiskIndex.openBlocking(scope, in: f.support, rebuild: false)
        #expect(result == nil)
        #expect(timedOut.wait(timeout: .now()) == .timedOut)
    }

    @Test func aColdBuildEqualsAWalkOfEveryFolder() throws {
        let f = try IndexFixture()
        try f.write("home/a/b/c/deep.bin", bytes: 70_000)
        try f.write("home/a/small", bytes: 10)
        try f.write("home/repo/.git/HEAD", bytes: 20)
        try f.write("home/repo/src/main.swift", bytes: 3_000)
        try f.write("home/kept/.mutx-keep", bytes: 0)
        try f.write("home/kept/x/y", bytes: 9_000)
        try f.write("T/pytest-of-me/t", bytes: 2_000)
        try f.write("shared/mine/file", bytes: 4_000)
        try FileManager.default.createSymbolicLink(
            at: f.url("home/link"), withDestinationURL: f.url("shared"))
        let (index, status) = try f.open(kept: false)
        #expect(status.rebuilt != nil)
        #expect(f.indexed(index) == f.bruteForce())
        for path in ["home", "home/a", "home/a/b", "home/repo", "home/kept", "T", "shared/mine"] {
            #expect(
                same(
                    index.walk(f.url(path), limit: .max), TreeWalk.walk(f.url(path), limit: .max, deadline: nil)
                ))
        }
        #expect(index.walk(f.url("home/repo"), limit: .max)?.checkout == true)
        #expect(index.walk(f.url("home/kept"), limit: .max)?.kept == true)
        #expect(index.walk(f.url("home/a"), limit: .max)?.kept == false)
        // Reached through a symbolic link: only the disk can say.
        #expect(index.walk(f.url("home/link"), limit: .max) == nil)
    }

    @Test func aRootHoldingTheOthersCountsEveryFolderOnceAndReplays() throws {
        let f = try IndexFixture()
        let support = try TestScratch.folder()
        defer { TestScratch.remove(support) }
        f.system = [f.base.path, f.base.appending(path: "volume/inner").path]
        try f.write("home/a/file", bytes: 30_000)
        try f.write("T/t", bytes: 2_000)
        try f.write("volume/apps/app.bin", bytes: 50_000)
        try f.write("volume/inner/deep/x", bytes: 7_000)
        // The deeper extra root is found first, and the containing ones never walk into another root.
        #expect(
            f.scope.roots.map(\.path).suffix(2) == [f.base.appending(path: "volume/inner").path, f.base.path])
        let walked = TreeWalk.walk(f.base, limit: .max, deadline: nil)
        let (cold, _) = try #require(try DiskIndex.openBlocking(f.scope, in: support, rebuild: true))
        #expect(cold.bytes == walked.bytes)
        guard case .exact(let record) = cold.locate(f.home.path) else {
            Issue.record("home isn't a recorded folder")
            return
        }
        #expect(cold.root(of: record) == 0)
        #expect(cold.locate(f.base.appending(path: "volume/inner/deep").path) != .outside)
        #expect(same(cold.walk(f.home, limit: .max), TreeWalk.walk(f.home, limit: .max, deadline: nil)))
        // Its records leave out the roots inside it, so a walk of a folder holding one is the disk's to answer.
        #expect(cold.walk(f.base.appending(path: "volume"), limit: .max) == nil)
        #expect(cold.walk(f.base.appending(path: "volume/apps"), limit: .max) != nil)

        f.settle()
        try f.write("volume/apps/new/y", bytes: 40_000)
        try f.write("volume/inner/deep/z", bytes: 9_000)
        try f.write("home/a/more", bytes: 11_000)
        let (warm, status) = try #require(try DiskIndex.openBlocking(f.scope, in: support, rebuild: true))
        #expect(status.rebuilt == nil || lostEvents(status), "\(status.rebuilt ?? "")")
        let (fresh, _) = try #require(try DiskIndex.openBlocking(f.scope, in: nil, rebuild: true))
        #expect(warm.differences(from: fresh).isEmpty)
        #expect(warm.bytes == TreeWalk.walk(f.base, limit: .max, deadline: nil).bytes)
    }

    @Test func indexesOfDifferentScopesKeepFilesOfTheirOwn() throws {
        let f = try IndexFixture()
        try f.write("home/a/file", bytes: 1_000)
        let other = DiskIndexScope(
            home: f.home, temporary: f.temporary, shared: f.shared, fullDiskAccess: false, system: [])
        #expect(DiskIndex.fileName(for: f.scope) != DiskIndex.fileName(for: other))
        #expect(DiskIndex.fileName(for: f.scope) == DiskIndex.fileName(for: f.scope))
        let (_, first) = try #require(try DiskIndex.openBlocking(f.scope, in: f.support, rebuild: true))
        let (_, second) = try #require(try DiskIndex.openBlocking(other, in: f.support, rebuild: true))
        #expect(first.rebuilt == "there was none" && second.rebuilt == "there was none")
        // Two builds taking turns, one with Full Disk Access and one without, each find their own file.
        for _ in 0..<2 {
            #expect(try DiskIndex.openBlocking(f.scope, in: f.support, rebuild: false)?.1.rebuilt == nil)
            #expect(try DiskIndex.openBlocking(other, in: f.support, rebuild: false)?.1.rebuilt == nil)
        }
        // A file nothing opened for a week, such as one an older build left, goes when another is built.
        let stale = f.support.appending(path: "disk-index.bin")
        try Data([1]).write(to: stale)
        // Read and written eight days ago.
        var times = [timespec](repeating: timespec(tv_sec: time(nil) - 8 * 86_400, tv_nsec: 0), count: 2)
        utimensat(AT_FDCWD, stale.path, &times, 0)
        DiskIndex.sweep(keeping: f.support.appending(path: DiskIndex.fileName(for: f.scope)), now: Date())
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(
            FileManager.default.fileExists(
                atPath: f.support.appending(path: DiskIndex.fileName(for: other)).path))
    }

    /// System roots belong to root. They're only measured, so the index opens them though the person doesn't own them.
    @Test func aRootOwnedSystemRootIsWalked() throws {
        let f = try IndexFixture()
        f.system = ["/private/etc/ssh"]
        #expect(throws: POSIXError.self) { try openRoot(URL(filePath: "/private/etc/ssh")) }
        let (index, _) = try #require(try DiskIndex.openBlocking(f.scope, in: nil, rebuild: true))
        guard case .exact(let record) = index.locate("/private/etc/ssh") else {
            Issue.record("the system root isn't a recorded folder")
            return
        }
        #expect(!index.records[Int(record)].has(DiskIndex.Flag.unreadable))
        #expect(index.measuredBytes(under: "/private/etc/ssh") > 0)
    }

    @Test func dataVolumeRootsFollowTheFirmlinksListAndEndWithTheVolume() throws {
        let f = try IndexFixture()
        let list = f.base.appending(path: "firmlinks")
        try "/Applications\tApplications\n/Library\tLibrary\n/nonexistent-root\tx\n".write(
            to: list, atomically: true, encoding: .utf8)
        let roots = DiskIndexScope.dataVolumeRoots(firmlinks: list.path)
        #expect(roots.contains("/Applications") && roots.contains("/Library"))
        #expect(!roots.contains("/nonexistent-root"))
        #expect(roots.last == "/System/Volumes/Data")
    }

    @Test func aHardLinkedFileCountsOnce() throws {
        let f = try IndexFixture()
        try f.write("home/one/blob", bytes: 50_000)
        try FileManager.default.createDirectory(at: f.url("home/two"), withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: f.url("home/one/blob"), to: f.url("home/two/blob"))
        try FileManager.default.linkItem(at: f.url("home/one/blob"), to: f.url("home/one/copy"))
        let (index, _) = try f.open(kept: false)
        let whole = try #require(index.walk(f.home, limit: .max))
        #expect(whole.bytes == TreeWalk.walk(f.home, limit: .max, deadline: nil).bytes)
        #expect(whole.files == 1)
        #expect(index.bytes == whole.bytes)
        // Each subtree that holds a link counts the file once, like a walk of just that subtree.
        #expect(index.walk(f.url("home/two"), limit: .max)?.bytes == whole.bytes)
        #expect(index.links.count == 3)
    }

    @Test func replayCountsOnlyCurrentHardLinksBeforeCompaction() throws {
        let f = try IndexFixture()
        try f.write("home/build/blob", bytes: 50_000)
        let copy = f.url("home/build/copy")
        try FileManager.default.linkItem(at: f.url("home/build/blob"), to: copy)
        let (index, _) = try f.open(kept: false)
        #expect(index.status.links == 2)

        try FileManager.default.removeItem(at: copy)
        var changes = DiskChanges.Found()
        changes.reportedFolders = [f.url("home/build").path]
        let update = try index.apply(changes)
        #expect(!update.structural)
        #expect(index.garbage > 0)
        let (fresh, _) = try f.open(kept: false)
        #expect(index.bytes == fresh.bytes)
        #expect(index.status.links == 0)
        #expect(index.differences(from: fresh).isEmpty)
    }

    @Test func aDeepChangeIsPickedUpByReplay() throws {
        let f = try IndexFixture()
        try f.write("home/a/b/c/d/e/file", bytes: 10)
        try f.write("home/quiet/x", bytes: 10)
        _ = try f.open()
        f.settle()
        let handle = try FileHandle(forWritingTo: f.url("home/a/b/c/d/e/file"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 1, count: 300_000))
        try handle.close()
        try f.write("T/new/deeper/file", bytes: 20_000)
        let (index, status) = try f.open()
        // FSEvents drops events when the volume is busier than it can record; then it names subtrees to rescan, or
        // the index starts over when history itself was lost.
        let replayed = status.rebuilt == nil
        #expect(replayed || lostEvents(status), "\(status.rebuilt ?? "")")
        #expect(!replayed || status.applied.reread + status.applied.rescanned >= 1)
        #expect(f.indexed(index) == f.bruteForce())
        #expect(
            same(
                index.walk(f.url("home/a"), limit: .max),
                TreeWalk.walk(f.url("home/a"), limit: .max, deadline: nil)))
        #expect(
            same(
                index.walk(f.url("T/new"), limit: .max),
                TreeWalk.walk(f.url("T/new"), limit: .max, deadline: nil)))
    }

    @Test func aDeletedOrRenamedFolderMovesInTheIndex() throws {
        let f = try IndexFixture()
        try f.write("home/gone/inner/file", bytes: 40_000)
        try f.write("home/from/moved/file", bytes: 30_000)
        try f.write("home/to/stay", bytes: 10)
        _ = try f.open()
        f.settle()
        try FileManager.default.removeItem(at: f.url("home/gone"))
        try FileManager.default.moveItem(at: f.url("home/from/moved"), to: f.url("home/to/moved"))
        let (index, status) = try f.open()
        #expect(status.rebuilt == nil || lostEvents(status), "\(status.rebuilt ?? "")")
        #expect(index.walk(f.url("home/gone"), limit: .max) == nil)
        #expect(index.walk(f.url("home/from/moved"), limit: .max) == nil)
        #expect(
            same(
                index.walk(f.url("home/to"), limit: .max),
                TreeWalk.walk(f.url("home/to"), limit: .max, deadline: nil)))
        #expect(f.indexed(index) == f.bruteForce())
        // The incremental result is the one a cold build gives.
        let (cold, _) = try f.open(kept: false)
        #expect(index.directories == cold.directories)
        #expect(index.bytes == cold.bytes)
    }

    @Test func anotherVolumeAGapInHistoryOrAnOldIndexRebuilds() throws {
        let f = try IndexFixture()
        try f.write("home/file", bytes: 10)
        let (first, _) = try f.open()
        let file = f.support.appending(path: DiskIndex.fileName(for: f.scope))

        first.volume = "00000000-0000-0000-0000-000000000000"
        try first.save(to: file)
        #expect(try f.open().1.rebuilt == "it describes another volume")

        let (second, _) = try f.open()
        second.cursor = FSEventsGetCurrentEventId() + 1_000_000_000
        try second.save(to: file)
        #expect(try f.open().1.rebuilt == "it is ahead of FSEvents")

        let (third, _) = try f.open()
        third.created = Date().addingTimeInterval(-DiskIndex.lifetime - 60)
        try third.save(to: file)
        #expect(try f.open().1.rebuilt == "it is more than a day old")

        // Lost events, as FSEvents reports when it drops some or its ids wrap.
        let (fourth, _) = try f.open()
        var lost = DiskChanges.Found()
        lost.everything = true
        #expect(try fourth.apply(lost).rebuild != nil)
        // Dropped events alone name what to scan again.
        var dropped = DiskChanges.Found()
        dropped.everything = true
        dropped.droppedOnly = true
        dropped.reportedScans = [f.home.appending(path: "a").path]
        #expect(try fourth.apply(dropped).rebuild == nil)
        // A rescan of a folder above the roots would walk every root again, which a fresh build does for less.
        var above = DiskChanges.Found()
        above.reportedScans = [f.base.path]
        #expect(try fourth.apply(above).rebuild == "FSEvents dropped events across most of the disk")
        // One root is walked again and the rest kept.
        try f.write("T/more", bytes: 5_000)
        var root = DiskChanges.Found()
        root.reportedScans = [f.temporary.path]
        #expect(try fourth.apply(root).rescanned == 1)
        #expect(f.indexed(fourth) == f.bruteForce())
        let (fresh, _) = try #require(try DiskIndex.openBlocking(f.scope, in: nil, rebuild: true))
        #expect(fourth.differences(from: fresh).isEmpty)
    }

    @Test func aDamagedFileRebuilds() throws {
        let f = try IndexFixture()
        try f.write("home/a/file", bytes: 10_000)
        _ = try f.open()
        let file = f.support.appending(path: DiskIndex.fileName(for: f.scope))
        var data = try Data(contentsOf: file)
        data[data.count - 3] ^= 0xff
        try data.write(to: file)
        let (flipped, status) = try f.open()
        #expect(status.rebuilt == "its checksum doesn't match")
        #expect(f.indexed(flipped) == f.bruteForce())

        let whole = try Data(contentsOf: file)
        try whole.prefix(whole.count - 40).write(to: file)
        #expect(try f.open().1.rebuilt == "it is truncated")
        try Data("garbage".utf8).write(to: file)
        #expect(try f.open().1.rebuilt == "it was written by another version")
    }

    @Test func savingAndLoadingKeepsEveryRecord() throws {
        let f = try IndexFixture()
        for folder in 0..<30 { try f.write("home/f\(folder)/g/h", bytes: folder * 1_000) }
        let (built, _) = try f.open()
        let loaded = try DiskIndex.load(
            from: f.support.appending(path: DiskIndex.fileName(for: f.scope)), scope: f.scope
        )
        .get()
        #expect(loaded.directories == built.directories)
        #expect(loaded.bytes == built.bytes)
        #expect(loaded.path(Int32(loaded.directories - 1)) == built.path(Int32(built.directories - 1)))
    }

    @Test func storageSummariesFromTheIndexMatchAScan() throws {
        let f = try IndexFixture()
        let old = Date().addingTimeInterval(-30 * 86_400)
        try f.write("home/.codex/worktrees/w1/.git", bytes: 40)
        try f.write("home/.codex/worktrees/w1/node_modules/x/index.js", bytes: 12_000)
        try f.write("home/.codex/worktrees/w1/src/main.swift", bytes: 3_000)
        try f.write("home/.codex/worktrees/w2/build/out.o", bytes: 20_000)
        try f.write("home/.codex/worktrees/w2/notes/a.md", bytes: 1_000)
        try f.write("home/.codex/worktrees/w2/top.txt", bytes: 500)
        try f.write("home/.codex/state.sqlite", bytes: 9_000)
        try f.write("home/.codex/config.toml", bytes: 300)
        try f.write("home/.codex/sessions/2026/s.jsonl", bytes: 7_000)
        try FileManager.default.linkItem(
            at: f.url("home/.codex/sessions/2026/s.jsonl"), to: f.url("home/.codex/worktrees/w2/linked.jsonl"))
        try f.write("home/Pictures/Screenshots/old.png", bytes: 4_000)
        try FileManager.default.setAttributes(
            [.modificationDate: old], ofItemAtPath: f.url("home/Pictures/Screenshots/old.png").path)
        try f.write("home/Pictures/Screenshots/new.png", bytes: 4_000)
        try f.write("T/tmpk3j_x9w1/a", bytes: 2_000)
        try f.write("T/archon-1/a", bytes: 2_000)
        try f.write("T/archon-2/b/c", bytes: 3_000)
        try f.write("T/loose.log", bytes: 100)
        try f.write("T/TemporaryItems/hidden", bytes: 100)
        chmod(f.url("T/TemporaryItems").path, 0)
        try f.write("shared/mine/x", bytes: 5_000)
        let roots = [
            InventoryRoot(id: "trees", url: f.url("home/.codex/worktrees"), groupBuilds: true),
            InventoryRoot(id: "db", url: f.url("home/.codex"), scope: .shallow(["*.sqlite"])),
            InventoryRoot(id: "sessions", url: f.url("home/.codex/sessions")),
            InventoryRoot(id: "shots", url: f.url("home/Pictures/Screenshots"), review: .captures),
            InventoryRoot(id: "user", url: f.temporary, families: true, protectedNames: ["TemporaryItems"]),
            InventoryRoot(id: "shared", url: f.shared, families: true),
            InventoryRoot(id: "absent", url: f.url("home/.claude/nothing")),
        ]
        let now = Date()
        let scanned = try Inventory.scan(roots, now: now)
        let (index, _) = try f.open(kept: false)
        let indexed = Inventory.summaries(roots, index: index, now: now)
        for (scan, found) in zip(scanned, indexed) {
            let summary = try #require(found, "\(scan.root.id)")
            #expect(summary.bytes == scan.bytes, "\(scan.root.id)")
            #expect(summary.fileCount == scan.fileCount, "\(scan.root.id)")
            #expect(summary.lastModified == scan.lastModified, "\(scan.root.id)")
            #expect(summary.buckets == scan.buckets, "\(scan.root.id)")
            #expect(summary.children == scan.children, "\(scan.root.id)")
            #expect(summary.buildGroups == scan.buildGroups, "\(scan.root.id)")
            #expect(summary.families == scan.families, "\(scan.root.id)")
            #expect(summary.candidates.map(\.id) == scan.candidates.map(\.id), "\(scan.root.id)")
            #expect(
                summary.protected == scan.protected, "\(scan.root.id) \(summary.protected) \(scan.protected)")
            #expect(summary.issues == scan.issues, "\(scan.root.id)")
            #expect(summary.missing == scan.missing, "\(scan.root.id)")
        }
        #expect(scanned.first { $0.root.id == "shots" }?.candidates.count == 1)
        #expect(scanned.first { $0.root.id == "user" }?.protected.isEmpty == false)
    }
}
