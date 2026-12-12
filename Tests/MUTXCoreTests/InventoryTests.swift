import Darwin
import Foundation
import MUTXCore
import Testing

private final class InventoryFixture {
    let directory: URL
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var old: Date { now.addingTimeInterval(-14 * 86_400) }
    private let manager = FileManager.default

    init() throws {
        let physical = try #require(realpath(manager.temporaryDirectory.path, nil))
        defer { free(physical) }
        let base = URL(fileURLWithPath: String(cString: physical), isDirectory: true)
        directory = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    deinit { try? manager.removeItem(at: directory) }

    func folder(_ path: String) throws -> URL {
        let url = directory.appendingPathComponent(path, isDirectory: true)
        try manager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    func file(_ path: String, size: Int = 10, time: Date? = nil) throws -> URL {
        let url = directory.appendingPathComponent(path, isDirectory: false)
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: size).write(to: url)
        try manager.setAttributes([.modificationDate: time ?? old], ofItemAtPath: url.path)
        return url
    }

    func bytes(_ url: URL) throws -> Int64 {
        var info = stat()
        try #require(lstat(url.path, &info) == 0)
        return info.st_blocks * 512
    }

    func scan(_ path: String, review: InventoryReview = .none, builds: Bool = false) throws -> InventorySummary
    {
        let root = InventoryRoot(id: "fixture", url: try folder(path), review: review, groupBuilds: builds)
        return try #require(Inventory.scan([root], now: now).first)
    }
}

@Test func inventoryCountsOnlySurvivingRegularFilesAndAllocatedBlocks() throws {
    let f = try InventoryFixture()
    let item = try f.file("Screenshots/a.png", size: 12_345)
    let same = f.directory.appendingPathComponent("Screenshots/duplicate.png")
    try FileManager.default.linkItem(at: item, to: same)
    let sub = try f.file("Screenshots/sub/space #é.png", time: f.now)
    let alias = f.directory.appendingPathComponent("Screenshots/alias.png")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: sub)
    let fifo = f.directory.appendingPathComponent("Screenshots/pipe.png")
    try #require(mkfifo(fifo.path, 0o600) == 0)
    let result = try f.scan("Screenshots", review: .captures)
    let expected = try f.bytes(item) + f.bytes(sub)
    #expect(result.isComplete)
    #expect(result.fileCount == 2)
    #expect(result.bytes == expected)
    #expect(result.lastModified == f.now)
    #expect(result.children.map(\.bytes).reduce(0, +) == expected)
    #expect(result.buckets.count == 2)
    #expect(result.buckets.values.reduce(0, +) == expected)
    #expect(result.candidates.isEmpty)
}

@Test func inventoryPartitionsOverlappingRootsAndShallowFilters() throws {
    let f = try InventoryFixture()
    try f.file("agent/logs.sqlite")
    try f.file("agent/logs.sqlite-wal")
    try f.file("agent/other.txt")
    try f.file("agent/archive/a.sqlite")
    try f.file("agent/sessions/one.jsonl")
    let agent = try f.folder("agent")
    let roots = [
        InventoryRoot(id: "all", url: agent),
        InventoryRoot(id: "archive", url: try f.folder("agent/archive")),
        InventoryRoot(id: "db", url: agent, scope: .shallow(["*.sqlite*"])),
        InventoryRoot(id: "repeat", url: agent, scope: .shallow(["*.sqlite"])),
        InventoryRoot(id: "alias", url: agent),
    ]
    let results = try Inventory.scan(roots)
    #expect(results.map(\.id) == roots.map(\.id))
    #expect(results.map(\.fileCount) == [2, 1, 2, 0, 0])
    #expect(results.allSatisfy { $0.isComplete })
    #expect(results[2].children.allSatisfy { !$0.isDirectory })
    let reverse = try Inventory.scan(roots.prefix(3).reversed())
    #expect(reverse.map(\.fileCount) == [2, 1, 2])
}

@Test func inventoryKeepsActualWorktreeAndOutermostBuildPaths() throws {
    let f = try InventoryFixture()
    try f.file("trees/abcd/one/.git")
    try f.file("trees/abcd/one/node_modules/project/dist/a.js")
    try f.file("trees/abcd/one/src/main.swift")
    try f.file("trees/two/.git/config")
    try f.file("trees/two/.build/debug/a.o")
    let result = try f.scan("trees", builds: true)
    #expect(result.fileCount == 5)
    #expect(Set(result.children.map(\.url.lastPathComponent)) == ["one", "two"])
    #expect(result.children.map(\.bytes).reduce(0, +) == result.bytes)
    #expect(Set(result.buildGroups.map(\.url.lastPathComponent)) == ["node_modules", ".build"])
    #expect(result.buildGroups.map(\.bytes).reduce(0, +) == result.buildBytes)
    #expect(result.buildGroups.allSatisfy { FileManager.default.fileExists(atPath: $0.url.path) })
    #expect(result.candidates.isEmpty)
}

@Test func inventoryRestrictsCandidatesByAgeTypeAndDirectParent() throws {
    let f = try InventoryFixture()
    let screenshots = "Pictures/screenshots"
    try f.file("\(screenshots)/first.JPG")
    try f.file("\(screenshots)/second.webp")
    try f.file("\(screenshots)/.hidden.png")
    try f.file("\(screenshots)/notes.md")
    try f.file("\(screenshots)/recent.png", time: f.old.addingTimeInterval(1))
    try f.file("\(screenshots)/sub/other.png")
    let exe = try f.file("\(screenshots)/executable.png")
    try #require(chmod(exe.path, 0o700) == 0)
    let shots = try f.scan(screenshots, review: .captures)
    #expect(Set(shots.candidates.map(\.url.lastPathComponent)) == ["first.JPG", "second.webp"])
    #expect(shots.candidateBytes == shots.candidates.map(\.bytes).reduce(0, +))
    #expect(shots.candidateCount == 2)
    #expect(try f.scan(screenshots).candidates.isEmpty)
    #expect(try f.scan(screenshots, review: .logs).candidates.isEmpty)
    for name in ["one.log", "one.log.12", "one.log.old", "one.log.1.gz", "db.sqlite", "session.jsonl"] {
        try f.file(".codex/log/\(name)")
    }
    let logs = try f.scan(".codex/log", review: .logs)
    #expect(Set(logs.candidates.map(\.url.lastPathComponent)) == ["one.log", "one.log.12"])
    try f.file(".claude/debug/\(UUID().uuidString).txt")
    try f.file(".claude/debug/user.txt")
    #expect(try f.scan(".claude/debug", review: .logs).candidateCount == 1)
    try f.file("T/codex-screenshot-001.png")
    try f.file("T/playwright-capture-test.jpeg")
    try f.file("T/other.png")
    try f.file("T/codex-screenshot-001.png.txt")
    #expect(try f.scan("T", review: .automationCaptures).candidateCount == 2)
    try f.file("tmp/codex-screenshot-001.png")
    #expect(try f.scan("tmp", review: .automationCaptures).candidates.isEmpty)
    try f.file("sessions/something.log")
    #expect(try f.scan("sessions", review: .logs).candidates.isEmpty)
}

@Test func inventoryRevalidationRejectsChangedFilesHardLinksAndSymlinks() throws {
    let f = try InventoryFixture()
    let path = "Screenshots/capture #1.png"
    let original = try f.file(path)
    let candidate = try #require(f.scan("Screenshots", review: .captures).candidates.first)
    #expect(try Inventory.validate(candidate, now: f.now) == original)
    #expect(throws: POSIXError.self) { try Inventory.validate(candidate, now: f.old) }
    let retained = f.directory.appendingPathComponent("retained")
    try FileManager.default.moveItem(at: original, to: retained)
    try f.file(path)
    #expect(throws: POSIXError.self) { try Inventory.validate(candidate, now: f.now) }
    let replaced = try #require(f.scan("Screenshots", review: .captures).candidates.first)
    try Data("changed".utf8).write(to: original)
    #expect(throws: POSIXError.self) { try Inventory.validate(replaced, now: f.now) }
    try f.file(path)
    let linked = try #require(f.scan("Screenshots", review: .captures).candidates.first)
    let alias = f.directory.appendingPathComponent("alias")
    try FileManager.default.linkItem(at: original, to: alias)
    #expect(throws: POSIXError.self) { try Inventory.validate(linked, now: f.now) }
    try FileManager.default.removeItem(at: original)
    try FileManager.default.createSymbolicLink(at: original, withDestinationURL: retained)
    #expect(throws: POSIXError.self) { try Inventory.validate(candidate, now: f.now) }
    #expect(try f.scan("Screenshots", review: .captures).fileCount == 0)
}

@Test func inventoryNeverFollowsRootOrAncestorLinksAndFlagsMissingRoots() throws {
    let f = try InventoryFixture()
    try f.file("chosen/Screenshots/a.jpg")
    let candidate = try #require(f.scan("chosen/Screenshots", review: .captures).candidates.first)
    let chosen = try f.folder("chosen")
    let moved = f.directory.appendingPathComponent("moved")
    try FileManager.default.moveItem(at: chosen, to: moved)
    try FileManager.default.createSymbolicLink(at: chosen, withDestinationURL: moved)
    let roots = [
        InventoryRoot(id: "ancestor", url: chosen.appendingPathComponent("Screenshots")),
        InventoryRoot(id: "link", url: chosen),
        InventoryRoot(id: "absent", url: f.directory.appendingPathComponent("missing")),
    ]
    let results = try Inventory.scan(roots)
    #expect(results.allSatisfy { $0.fileCount == 0 && !$0.isComplete })
    #expect(!results[0].issues.isEmpty && !results[1].issues.isEmpty)
    #expect(results[2].missing && results[2].issues.isEmpty)
    #expect(throws: POSIXError.self) { try Inventory.validate(candidate, now: f.now) }
}

@Test func inventoryCapsRowsWithoutLosingTotalsAndCancels() async throws {
    let f = try InventoryFixture()
    for i in 0..<1_005 { try f.file("Screenshots/shot-\(i).png", size: i == 999 ? 20_000 : 1) }
    let result = try f.scan("Screenshots", review: .captures)
    #expect(result.isComplete && result.childrenTruncated && result.candidatesTruncated)
    #expect(result.fileCount == 1_005 && result.candidateCount == 1_005)
    #expect(result.children.count == 200 && result.candidates.count == 1_000)
    #expect(result.children.first?.url.lastPathComponent == "shot-999.png")
    #expect(result.candidates.first?.url.lastPathComponent == "shot-999.png")
    #expect(result.candidateBytes == result.bytes)
    let root = result.root
    let task = Task {
        try Inventory.scan([root]) { _ in
            withUnsafeCurrentTask { $0?.cancel() }
        }
    }
    await #expect(throws: CancellationError.self) { try await task.value }
}

@Test func inventoryProtectsNestedWorktreesSessionsAndBuildOutputs() throws {
    let f = try InventoryFixture()
    for path in [".codex/worktrees/123/repo", ".codex/sessions", ".claude/projects", "project/.build"] {
        let shots = path + "/Screenshots"
        try f.file(shots + "/capture.png")
        let result = try f.scan(shots, review: .captures)
        #expect(result.fileCount == 1)
        #expect(result.candidates.isEmpty)
    }
}

@Test func inventoryReportsDepthLimit() throws {
    let f = try InventoryFixture()
    try f.file("deep/" + String(repeating: "d/", count: 129) + "leaf")
    let result = try f.scan("deep")
    #expect(!result.isComplete)
    #expect(!result.issues.isEmpty)
    #expect(result.fileCount == 0)
}

private func describe(_ summary: InventorySummary) -> String {
    func list(_ items: [InventoryItem]) -> String {
        items.map { "\($0.url.path)=\($0.bytes)/\($0.fileCount)/\($0.isDirectory)" }.joined(separator: ",")
    }
    return [
        "\(summary.bytes) \(summary.fileCount) \(String(describing: summary.lastModified)) \(summary.isComplete)",
        summary.buckets.sorted { $0.key < $1.key }.map { "\($0.key.timeIntervalSince1970)=\($0.value)" }
            .joined(separator: ","),
        list(summary.children), list(summary.buildGroups), "\(summary.buildBytes)",
        summary.candidates.map(\.url.path).joined(separator: ","), "\(summary.candidateBytes)",
        summary.families.map { "\($0.name)=\($0.bytes)/\($0.members)" }.joined(separator: ","),
        "\(summary.childrenTruncated) \(summary.buildGroupsTruncated) \(summary.candidatesTruncated)",
    ].joined(separator: "\n")
}

/// Independent of the scanner: lstat every entry, one device, owned regular files, each inode once.
private func referenceTotals(_ url: URL) throws -> (bytes: Int64, files: Int) {
    var root = stat()
    try #require(lstat(url.path, &root) == 0)
    var seen = Set<UInt64>()
    var bytes: Int64 = 0
    var files = 0
    var stack = [url.path]
    while let path = stack.popLast() {
        for name in try FileManager.default.contentsOfDirectory(atPath: path) {
            var info = stat()
            let child = path + "/" + name
            try #require(lstat(child, &info) == 0)
            guard info.st_dev == root.st_dev, info.st_uid == geteuid() else { continue }
            if info.st_mode & S_IFMT == S_IFDIR { stack.append(child) }
            guard info.st_mode & S_IFMT == S_IFREG, seen.insert(UInt64(info.st_ino)).inserted else { continue }
            bytes += info.st_blocks * 512
            files += 1
        }
    }
    return (bytes, files)
}

@Test func inventoryParallelWalkMatchesOneWorkerAndAnIndependentWalk() throws {
    let f = try InventoryFixture()
    for i in 0..<40 {
        try f.file("trees/w\(i)/.git/HEAD", size: 41)
        try f.file(
            "trees/w\(i)/src/\(i).swift", size: 100 * i, time: f.old.addingTimeInterval(Double(-i * 5_400)))
        try f.file("trees/w\(i)/node_modules/p/dist/index.js", size: 2_000 + i)
        try f.file("trees/group\(i % 3)/w\(i)/build/out.o", size: 512)
    }
    for i in 0..<30 { try f.file("trees/loose/d\(i)/e/f/g/h.txt", size: 7_000) }
    let shared = try f.file("trees/w0/src/shared.bin", size: 9_000)
    for i in 1..<12 {
        try FileManager.default.linkItem(
            at: shared, to: f.directory.appendingPathComponent("trees/w\(i)/src/shared.bin"))
    }
    for i in 0..<300 { try f.file("Screenshots/s\(i).png", size: 10 * i) }
    try f.file("tmp/archon-a.Xy12Z9/x/y.txt", size: 5_000)
    try f.file("tmp/archon-b/z.txt", size: 300)
    try f.file("tmp/pytest-of-me/pytest-1/t.txt", size: 70)
    try f.file("tmp/tmpk3j_x9w", size: 30)
    try f.file("tmp/tmpq9w8e7r/a", size: 30)
    try f.file("tmp/agent.db", size: 900)
    let roots = [
        InventoryRoot(id: "trees", url: try f.folder("trees"), groupBuilds: true),
        InventoryRoot(id: "shots", url: try f.folder("Screenshots"), review: .captures),
        InventoryRoot(id: "tmp", url: try f.folder("tmp"), families: true),
        InventoryRoot(id: "db", url: try f.folder("tmp"), scope: .shallow(["*.db"])),
        InventoryRoot(id: "loose", url: try f.folder("trees/loose")),
    ]
    let serial = try Inventory.scan(roots, now: f.now, workers: 1, observe: { _ in }, completed: { _ in })
    for _ in 0..<5 {
        let parallel = try Inventory.scan(roots, now: f.now, workers: 8, observe: { _ in }, completed: { _ in })
        #expect(parallel.map(describe) == serial.map(describe))
    }
    #expect(serial.allSatisfy { $0.isComplete })
    let trees = serial[0]
    let reference = try referenceTotals(roots[0].url)
    let loose = try referenceTotals(roots[4].url)
    #expect(trees.bytes + serial[4].bytes == reference.bytes)
    #expect(trees.fileCount + serial[4].fileCount == reference.files)
    #expect(serial[4].fileCount == 30 && serial[4].bytes == loose.bytes)
    #expect(trees.children.map(\.bytes).reduce(0, +) == trees.bytes)
    #expect(trees.children.count == 40 + 40 && Set(trees.children.map(\.url.lastPathComponent)).count == 40)
    #expect(trees.buildGroups.map(\.bytes).reduce(0, +) == trees.buildBytes)
    #expect(trees.buildGroups.count == 80 && trees.candidates.isEmpty)
    #expect(serial[1].candidateCount == 300 && serial[1].candidateBytes == serial[1].bytes)
    #expect(serial[2].families.map(\.name) == ["archon-*", "tmp*", "pytest-of-me"])
    #expect(serial[2].families.map(\.members) == [2, 2, 1])
    #expect(serial[2].fileCount == 5 && serial[3].fileCount == 1)
}

@Test func inventoryCountsAHardLinkedFileOnceForTheFirstRootThatHoldsIt() throws {
    let f = try InventoryFixture()
    let original = try f.file("b/0/blob", size: 50_000)
    for i in 1..<64 {
        try f.file("b/\(i)/other", size: 1)
        try FileManager.default.linkItem(at: original, to: f.directory.appendingPathComponent("b/\(i)/blob"))
    }
    try FileManager.default.createDirectory(
        at: f.directory.appendingPathComponent("a"), withIntermediateDirectories: true)
    try FileManager.default.linkItem(at: original, to: f.directory.appendingPathComponent("a/blob"))
    let blob = try f.bytes(original)
    let other = try f.bytes(f.directory.appendingPathComponent("b/1/other"))
    let roots = [
        InventoryRoot(id: "a", url: try f.folder("a")), InventoryRoot(id: "b", url: try f.folder("b")),
    ]
    for workers in [1, 8] {
        let results = try Inventory.scan(roots, workers: workers, observe: { _ in }, completed: { _ in })
        #expect(results[0].bytes == blob && results[0].fileCount == 1)
        #expect(results[1].fileCount == 63 && results[1].bytes == 63 * other)
        #expect(results[1].children.map(\.bytes).reduce(0, +) == results[1].bytes)
        let reversed = try Inventory.scan(
            roots.reversed(), workers: workers, observe: { _ in }, completed: { _ in })
        #expect(reversed[0].fileCount == 64 && reversed[1].bytes == 0)
        #expect(reversed[0].children.first { $0.url.lastPathComponent == "0" }?.bytes == blob)
    }
}

@Test func inventoryStreamsRootsInOrderAndReportsProgress() throws {
    let f = try InventoryFixture()
    for i in 0..<3 { try f.file("r\(i)/a/b.txt", size: 100) }
    let roots = (0..<4).map { InventoryRoot(id: "r\($0)", url: f.directory.appendingPathComponent("r\($0)")) }
    var streamed = [String]()
    var updates = [InventoryProgress]()
    let results = try Inventory.scan(
        roots, observe: { updates.append($0) }, completed: { streamed.append($0.id) })
    #expect(streamed == ["r0", "r1", "r2", "r3"])
    #expect(results[3].missing && results.prefix(3).allSatisfy { $0.fileCount == 1 })
    #expect(updates.first?.root == "r0" && updates.first?.total == 4)
}

@Test func inventoryCancelsDuringTheWalkWithoutLeakingDescriptors() async throws {
    let f = try InventoryFixture()
    try f.file("small/a.txt")
    for i in 0..<400 {
        for j in 0..<25 { try f.file("large/d\(i)/e/\(j).txt", size: 1) }
    }
    let roots = [
        InventoryRoot(id: "small", url: try f.folder("small")),
        InventoryRoot(id: "large", url: try f.folder("large")),
    ]
    func descriptors() throws -> Int { try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count }
    let before = try descriptors()
    for _ in 0..<3 {
        let task = Task {
            try Inventory.scan(
                roots, observe: { _ in }, completed: { _ in withUnsafeCurrentTask { $0?.cancel() } })
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
    #expect(try descriptors() <= before)
}

@Test func inventoryNeverOffersScreenshotsInsideAGitWorkTree() throws {
    let f = try InventoryFixture()
    try f.file("site/assets/Screenshots/a.png")
    let candidate = try #require(f.scan("site/assets/Screenshots", review: .captures).candidates.first)
    #expect(try Inventory.validate(candidate, now: f.now) == candidate.url)
    try f.file("site/.git/HEAD")
    #expect(try f.scan("site/assets/Screenshots", review: .captures).candidates.isEmpty)
    #expect(throws: POSIXError.self) { try Inventory.validate(candidate, now: f.now) }
}

/// Timing only. `MUTX_BENCH=1 swift test --filter inventoryBenchmark` builds 200,000 files and also reads (never writes)
/// the real `~/.codex` and `$TMPDIR`.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MUTX_BENCH"] != nil))
func inventoryBenchmark() throws {
    let f = try InventoryFixture()
    let tree = try f.folder("bench")
    let payload = Data(repeating: 7, count: 100)
    // Shaped like dependency trees: many small folders, a few levels deep.
    for package in 0..<2_000 {
        for part in 0..<10 {
            let folder = tree.appendingPathComponent(
                "p\(package / 100)/p\(package)/lib/m\(part)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for i in 0..<10 {
                try #require(
                    FileManager.default.createFile(
                        atPath: folder.appendingPathComponent("f\(i).js").path, contents: payload))
            }
        }
    }
    let home = FileManager.default.homeDirectoryForCurrentUser
    let temporary = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
    defer { free(temporary) }
    var targets = [("fixture", tree)]
    if ProcessInfo.processInfo.environment["MUTX_BENCH"] == "real" {
        targets += [
            ("~/.codex", home.appendingPathComponent(".codex", isDirectory: true)),
            ("$TMPDIR", URL(fileURLWithPath: String(cString: temporary), isDirectory: true)),
        ]
    }
    for (name, url) in targets {
        for pass in 1...2 {
            let start = Date()
            let result = try #require(Inventory.scan([InventoryRoot(id: name, url: url)]).first)
            print(
                "BENCH \(name) pass \(pass): \(String(format: "%.2f", Date().timeIntervalSince(start))) s,"
                    + " \(result.fileCount) files, \(result.bytes) bytes, complete \(result.isComplete)")
        }
    }
}
