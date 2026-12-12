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
