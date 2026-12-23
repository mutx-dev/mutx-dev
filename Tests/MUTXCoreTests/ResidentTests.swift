import CoreServices
import Darwin
import Foundation
import Testing

@testable import MUTXCore

/// Home, `$TMPDIR` and `/private/tmp` stand-ins, with the index folder beside them.
private final class ResidentFixture {
    let base: URL
    var home: URL { base.appending(path: "home", directoryHint: .isDirectory) }
    var temporary: URL { base.appending(path: "T", directoryHint: .isDirectory) }
    var shared: URL { base.appending(path: "shared", directoryHint: .isDirectory) }
    /// Inside home, as in use: the resident's marker for `synchronize` has to be somewhere it watches.
    var support: URL { home.appending(path: "Library/Application Support/MUTX", directoryHint: .isDirectory) }
    var scope: DiskIndexScope {
        DiskIndexScope(home: home, temporary: temporary, shared: shared, fullDiskAccess: true, system: [])
    }

    init() throws {
        base = try TestScratch.folder()
        for folder in [home, temporary, shared, support] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    deinit { TestScratch.remove(base) }

    func url(_ path: String) -> URL { base.appending(path: path) }

    func write(_ path: String, bytes: Int) throws {
        let url = url(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 3, count: bytes).write(to: url)
    }

    func build() throws -> DiskIndex {
        try DiskIndex.build(scope, volume: "", cursor: FSEventsGetCurrentEventId(), created: Date())
    }

    /// Every recorded folder's path.
    func paths(_ index: DiskIndex) -> [String] { (0..<index.records.count).map { index.path(Int32($0)) } }
}

private func same(_ shared: TreeWalk?, _ walked: TreeWalk?) -> Bool {
    guard let shared, let walked else { return shared == nil && walked == nil }
    return shared.bytes == walked.bytes && shared.files == walked.files && shared.entries == walked.entries
        && shared.complete == walked.complete && shared.kept == walked.kept
        && shared.checkout == walked.checkout
        && shared.dataless == walked.dataless && shared.newestSeconds == walked.newestSeconds
        && shared.newestNanoseconds == walked.newestNanoseconds
}

/// Polls until `condition` holds, for changes that arrive through FSEvents.
private func eventually(_ seconds: TimeInterval = 60, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        usleep(10_000)
    }
    return condition()
}

@Suite(.serialized, .attended)
struct ResidentTests {
    @Test func lookupsEqualTheIndexWalkForEveryFolder() throws {
        let f = try ResidentFixture()
        try f.write("home/a/b/c/deep.bin", bytes: 70_000)
        try f.write("home/a/small", bytes: 10)
        try f.write("home/repo/.git/HEAD", bytes: 20)
        try f.write("home/repo/src/main.swift", bytes: 3_000)
        try f.write("home/kept/.mutx-keep", bytes: 0)
        try f.write("home/kept/x/y", bytes: 9_000)
        try f.write("home/one/blob", bytes: 50_000)
        try FileManager.default.createDirectory(at: f.url("home/two"), withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: f.url("home/one/blob"), to: f.url("home/two/blob"))
        try FileManager.default.linkItem(at: f.url("home/one/blob"), to: f.url("home/one/copy"))
        try f.write("home/locked/inside/x", bytes: 100)
        chmod(f.url("home/locked/inside").path, 0)
        try f.write("T/pytest-of-me/t", bytes: 2_000)
        try f.write("shared/mine/file", bytes: 4_000)
        try FileManager.default.createSymbolicLink(at: f.url("home/link"), withDestinationURL: f.url("shared"))
        let index = try f.build()
        let writer = SharedIndexWriter(directory: f.support, scope: f.scope)
        try writer.publish(index, touched: nil, cursor: index.cursor, uncertain: false)
        let shared = try #require(SharedIndex.open(in: f.support))
        #expect(shared.covers(f.scope))
        // A snapshot of more roots stands in for an index of fewer, never the other way round.
        let wider = DiskIndexScope(
            home: f.home, temporary: f.temporary, shared: f.shared, fullDiskAccess: true,
            system: [f.url("other").path])
        #expect(!shared.covers(wider))
        #expect(
            !shared.covers(
                DiskIndexScope(
                    home: f.home, temporary: f.temporary, shared: f.shared, fullDiskAccess: false, system: [])))
        #expect(shared.generation == 1)
        for path in f.paths(index) + [f.url("home/link").path, f.url("home/absent").path] {
            let url = URL(filePath: path)
            #expect(same(shared.walk(url, limit: .max), index.walk(url, limit: .max)), "\(path)")
        }
        #expect(shared.folder(f.home.path)?.bytes == index.walk(f.home, limit: .max)?.bytes)
        #expect(shared.folder(f.url("home/two").path)?.files == 1)
        #expect(shared.children(of: f.url("home/a").path)?.map(\.name) == ["b"])
        // Spelled with another case, as APFS allows.
        #expect(
            shared.folder(f.url("home/A/B").path)?.bytes == index.walk(f.url("home/a/b"), limit: .max)?.bytes)
    }

    @Test func aPartialPublishMatchesAWholeOne() throws {
        let f = try ResidentFixture()
        try f.write("home/logs/session.log", bytes: 10_000)
        try f.write("home/logs/old/x", bytes: 5_000)
        try f.write("home/other/y", bytes: 1_000)
        let index = try f.build()
        let writer = SharedIndexWriter(directory: f.support, scope: f.scope)
        try writer.publish(index, touched: nil, cursor: 0, uncertain: false)
        let before = try #require(SharedIndex.open(in: f.support)).generation
        let handle = try FileHandle(forWritingTo: f.url("home/logs/session.log"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 1, count: 200_000))
        try handle.close()
        var changes = DiskChanges.Found()
        changes.reportedFolders = [f.url("home/logs").path]
        let applied = try index.apply(changes)
        #expect(!applied.structural && applied.touched.count == 1)
        // Twice, so both slots take a partial publish.
        #expect(try writer.publish(index, touched: applied.touched, cursor: 0, uncertain: false))
        #expect(try writer.publish(index, touched: [], cursor: 0, uncertain: false))
        let shared = try #require(SharedIndex.open(in: f.support))
        for path in f.paths(index) {
            let url = URL(filePath: path)
            #expect(same(shared.walk(url, limit: .max), index.walk(url, limit: .max)), "\(path)")
        }
        let grown = try #require(shared.changes(since: before, below: f.home.path))
        #expect(grown.map(\.path).contains(f.url("home/logs").path))
        #expect(grown.first { $0.path == f.url("home/logs").path }?.delta ?? 0 > 0)
        #expect(!grown.map(\.path).contains(f.url("home/other").path))
    }

    @Test func aReaderSeesOnlyWholeSnapshotsWhileTheWriterPublishes() async throws {
        let f = try ResidentFixture()
        try f.write("home/a/file", bytes: 4_096)
        try f.write("home/b/file", bytes: 4_096)
        try f.write("home/c/d/file", bytes: 4_096)
        let index = try f.build()
        let writer = SharedIndexWriter(directory: f.support, scope: f.scope)
        try writer.publish(index, touched: nil, cursor: 0, uncertain: false)
        let shared = try #require(SharedIndex.open(in: f.support))
        let a = f.url("home/a").path
        let b = f.url("home/b").path
        let home = f.home.path
        guard case .exact(let first) = index.locate(a), case .exact(let second) = index.locate(b) else {
            Issue.record("folders not indexed")
            return
        }
        let rest = try #require(shared.folder(home)).bytes - 2 * 4_096
        let stop = StopFlag()
        // Every snapshot has a and b equal, and home their sum plus the rest. A torn read breaks one of them.
        let readers = (0..<3).map { _ in
            Task.detached { () -> (reads: Int, torn: Int) in
                var reads = 0
                var torn = 0
                while !stop.isSet {
                    reads += 1
                    guard let x = shared.folder(a), let y = shared.folder(b), let whole = shared.folder(home)
                    else {
                        torn += 1
                        continue
                    }
                    // Separate reads may come from different generations; within one snapshot they must agree.
                    if x.changed == y.changed && y.changed == whole.changed
                        && (x.bytes != y.bytes || whole.bytes != x.bytes + y.bytes + rest)
                    {
                        torn += 1
                    }
                    // One read of both, so always from one snapshot.
                    let pair = shared.children(of: home)?.filter { $0.name == "a" || $0.name == "b" } ?? []
                    if pair.count != 2 || pair[0].bytes != pair[1].bytes || pair[0].changed != pair[1].changed {
                        torn += 1
                    }
                }
                return (reads, torn)
            }
        }
        for round in 1...20_000 {
            index.records[Int(first)].ownedBytes = Int64(round) * 512
            index.records[Int(second)].ownedBytes = Int64(round) * 512
            // Whole publishes every so often, so readers race both kinds.
            try writer.publish(
                index, touched: round % 50 == 0 ? nil : [first, second], cursor: 0, uncertain: false)
        }
        stop.set()
        var reads = 0
        for reader in readers {
            let result = await reader.value
            reads += result.reads
            #expect(result.torn == 0)
        }
        #expect(reads > 0)
        #expect(writer.incrementalPublishes > 19_000)
        #expect(shared.folder(a)?.bytes == Int64(20_000 * 512))
    }

    @Test func liveChangesMatchAColdWalk() throws {
        let f = try ResidentFixture()
        try f.write("home/gone/inner/file", bytes: 40_000)
        try f.write("home/from/moved/file", bytes: 30_000)
        try f.write("home/to/stay", bytes: 10)
        try f.write("home/grows/log", bytes: 1_000)
        var options = ResidentIndexer.Options()
        options.latency = 0.1
        options.tick = 0.5
        options.rebuildInterval = 0
        let resident = ResidentIndexer(scope: f.scope, directory: f.support, options: options)
        try resident.start()
        defer { resident.shutdown() }
        #expect(eventually { SharedIndex.open(in: f.support) != nil })
        try FileManager.default.removeItem(at: f.url("home/gone"))
        try FileManager.default.moveItem(at: f.url("home/from/moved"), to: f.url("home/to/moved"))
        try f.write("home/new/deeper/file", bytes: 20_000)
        let handle = try FileHandle(forWritingTo: f.url("home/grows/log"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 2, count: 300_000))
        try handle.close()
        #expect(resident.synchronize(timeout: 60) != nil)
        let shared = try #require(SharedIndex.open(in: f.support))
        let cold = try f.build()
        #expect(Set(f.paths(cold)) == Set(shared.paths()))
        for path in f.paths(cold) {
            let url = URL(filePath: path)
            #expect(same(shared.walk(url, limit: .max), cold.walk(url, limit: .max)), "\(path)")
        }
        #expect(shared.folder(f.url("home/gone").path) == nil)
        #expect(shared.folder(f.url("home/to/moved").path)?.bytes ?? 0 >= 30_000)
        // The resident's own index saves and loads like any other.
        #expect(resident.checkpoint())
        let saved = try DiskIndex.load(from: resident.file, scope: f.scope).get()
        #expect(saved.directories == cold.directories && saved.bytes == cold.bytes)
    }

    @Test func newFoldersWaitForTheStructuralIntervalWhileSizesDoNot() throws {
        let f = try ResidentFixture()
        try f.write("home/logs/log", bytes: 1_000)
        var options = ResidentIndexer.Options()
        options.latency = 0.1
        options.structuralInterval = 3_600
        let resident = ResidentIndexer(scope: f.scope, directory: f.support, options: options)
        try resident.start()
        defer { resident.shutdown() }
        #expect(eventually { SharedIndex.open(in: f.support) != nil })
        // The first folder applies at once and starts the interval.
        try FileManager.default.createDirectory(at: f.url("home/first"), withIntermediateDirectories: false)
        #expect(eventually { SharedIndex.open(in: f.support)?.folder(f.url("home/first").path) != nil })
        try FileManager.default.createDirectory(at: f.url("home/second"), withIntermediateDirectories: false)
        let handle = try FileHandle(forWritingTo: f.url("home/logs/log"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 1, count: 500_000))
        try handle.close()
        #expect(
            eventually {
                (SharedIndex.open(in: f.support)?.folder(f.url("home/logs").path)?.bytes ?? 0) > 500_000
            })
        #expect(SharedIndex.open(in: f.support)?.folder(f.url("home/second").path) == nil)
        // Waiting for every change applies what was held back.
        #expect(resident.synchronize(timeout: 60) != nil)
        #expect(SharedIndex.open(in: f.support)?.folder(f.url("home/second").path) != nil)
    }

    @Test func anOpenWriterGrowsBeforeItCloses() throws {
        let f = try ResidentFixture()
        try f.write("home/agent/session.jsonl", bytes: 0)
        var options = ResidentIndexer.Options()
        options.latency = 0.1
        options.tick = 0.3
        let resident = ResidentIndexer(scope: f.scope, directory: f.support, options: options)
        try resident.start()
        defer { resident.shutdown() }
        let folder = f.url("home/agent").path
        #expect(eventually { SharedIndex.open(in: f.support)?.folder(folder) != nil })
        let handle = try FileHandle(forWritingTo: f.url("home/agent/session.jsonl"))
        defer { try? handle.close() }
        #expect(resident.synchronize(timeout: 60) != nil)
        try handle.write(contentsOf: Data(repeating: 4, count: 1 << 20))
        try handle.synchronize()
        // FSEvents says nothing until the close; only the open-writer scan can see this.
        #expect(eventually { (SharedIndex.open(in: f.support)?.folder(folder)?.bytes ?? 0) >= 1 << 20 })
    }

    @Test func withoutAResidentEverythingFallsBack() throws {
        let f = try ResidentFixture()
        try f.write("home/a/file", bytes: 1_000)
        #expect(SharedIndex.open(in: f.support) == nil)
        #expect(!ResidentClient.running(in: f.support))
        // A stopped resident retires its snapshot: readers that held it see that, new ones find nothing.
        let resident = ResidentIndexer(scope: f.scope, directory: f.support)
        try resident.start()
        #expect(eventually { SharedIndex.open(in: f.support) != nil })
        let held = try #require(SharedIndex.open(in: f.support))
        #expect(held.live)
        resident.shutdown()
        #expect(!held.live)
        #expect(held.folder(f.home.path) == nil)
        #expect(SharedIndex.open(in: f.support) == nil)
        // A second resident for the same folder refuses to start while the first holds it.
        let first = ResidentIndexer(scope: f.scope, directory: f.support)
        try first.start()
        defer { first.shutdown() }
        #expect(throws: ResidentIndexer.StartFailure.self) {
            try ResidentIndexer(scope: f.scope, directory: f.support).start()
        }
    }

    /// `MUTX_BENCH=real swift test --filter ResidentTests/benchmark` with a resident indexer running reads its
    /// snapshot read-only and prints lookup times. Skipped otherwise.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MUTX_BENCH"] == "real"))
    func benchmark() throws {
        let directory = DiskIndex.directory(default: TidyJournal.directory)
        guard let shared = SharedIndex.open(in: directory) else {
            print("No resident indexer publishes in \(directory.path).")
            return
        }
        let result = ResidentBenchmark.lookups(shared)
        var load = [Double](repeating: 0, count: 3)
        getloadavg(&load, 3)
        print(
            "Lookups: \(result.lookups) of \(result.folders) folders, mean \(result.meanNanoseconds) ns, "
                + "p50 \(result.p50Nanoseconds) ns, p99 \(result.p99Nanoseconds) ns per lookup (batches of "
                + "\(result.batch)), \(result.misses) misses, load \(load)")
        #expect(result.misses == 0)
    }
}
