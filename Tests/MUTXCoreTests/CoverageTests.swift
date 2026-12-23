import Darwin
import Foundation
import MUTXSystem
import Testing

@testable import MUTXCore

private struct TerritoryRule: TidyRule {
    let id: String
    let paths: [URL]
    var title: String { id }
    var summary: String { id }
    var group: TidyGroup { .temporary }
    var safety: TidySafety { .regenerable }
    var defaultHours: Int { 1 }
    func territory(in context: TidyContext) -> [URL] { paths }
    func findings(in context: TidyContext) async throws -> [TidyFinding] { [] }
    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {}
}

private final class CoverageFixture {
    let base: URL
    var home: URL { base.appending(path: "home") }
    var temporary: URL { base.appending(path: "T") }
    var shared: URL { base.appending(path: "shared") }
    var context: TidyContext {
        TidyContext(
            home: home, temporary: temporary, now: Date(timeIntervalSince1970: 1_800_000_000),
            liveness: Liveness(holders: [], programs: [], complete: true), policy: TidyPolicy(),
            projectFolders: [])
    }

    init() throws {
        base = try TestScratch.folder()
        for folder in [home, temporary, shared] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    deinit { TestScratch.remove(base) }

    @discardableResult
    func file(_ path: String, size: Int) throws -> Int64 {
        let url = base.appending(path: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 3, count: size).write(to: url)
        var info = stat()
        try #require(lstat(url.path, &info) == 0)
        return info.st_blocks * 512
    }
}

@Suite(.attended) struct CoverageTests {
    @Test func attributesAreasToTerritoriesAndCountsEachByteOnce() async throws {
        let f = try CoverageFixture()
        let trees = try f.file("home/.codex/worktrees/a/main.swift", size: 8_000)
        let database = try f.file("home/.codex/thread.sqlite", size: 6_000)
        let cache = try f.file("home/Library/Caches/Foo/big", size: 100_000)
        let linked = try f.file("home/Library/Caches/Bar/blob", size: 40_000)
        try FileManager.default.linkItem(
            at: f.base.appending(path: "home/Library/Caches/Bar/blob"),
            to: f.base.appending(path: "home/Library/Caches/Bar/copy"))
        let repo = try f.file("home/Developer/Code/Repos/Y/.claude/worktrees/x/f", size: 50_000)
        let loose = try f.file("home/notes.txt", size: 1_000)
        let pytest = try f.file("T/pytest-of-me/pytest-1/t", size: 2_000)
        let mine = try f.file("shared/mine", size: 3_000)
        try f.file("outside/huge", size: 300_000)
        try FileManager.default.createSymbolicLink(
            at: f.home.appending(path: "link"), withDestinationURL: f.base.appending(path: "outside"))
        let secret = try f.file("home/Secret/hidden", size: 9_000)
        try #require(chmod(f.home.appending(path: "Secret").path, 0) == 0)
        let total = trees + database + cache + linked + repo + loose + pytest + mine

        let plain = try await CoverageReport.measure(
            f.context, rules: [], shared: f.shared, fullDiskAccess: true)
        #expect(plain.measured == total)
        #expect(plain.explained == trees + database)
        #expect(plain.complete && plain.fullDiskAccess && plain.unreadableOmitted == 0)
        let plainAreas = Dictionary(uniqueKeysWithValues: plain.areas.map { ($0.path, $0) })
        // Storage locations explain bytes without any rule.
        #expect(plainAreas[f.home.appending(path: ".codex/worktrees/a").path]?.explained == trees)
        #expect(plain.areas.map(\.explained).reduce(0, +) == plain.explained)
        #expect(plain.unreadable == [f.home.appending(path: "Secret").path])
        #expect(plain.used > 0 && plain.free > 0)
        #expect(secret > 0)

        let rules = [
            TerritoryRule(
                id: "repo-trees", paths: [f.home.appending(path: "Developer/Code/Repos/Y/.claude/worktrees")]),
            TerritoryRule(id: "pytest", paths: [f.temporary.appending(path: "pytest-of-me")]),
            TerritoryRule(id: "caches", paths: [f.home.appending(path: "Library/Caches/Foo")]),
        ]
        let report = try await CoverageReport.measure(
            f.context, rules: rules, shared: f.shared, fullDiskAccess: true)
        #expect(report.measured == total)
        #expect(report.explained == trees + database + repo + pytest + cache)
        let areas = Dictionary(uniqueKeysWithValues: report.areas.map { ($0.path, $0) })
        #expect(areas[f.home.appending(path: "Library/Caches/Foo").path]?.rules == ["caches"])
        #expect(areas[f.home.appending(path: "Library/Caches/Foo").path]?.explained == cache)
        #expect(areas[f.home.appending(path: "Library/Caches/Bar").path]?.rules == [])
        #expect(areas[f.home.appending(path: "Library/Caches/Bar").path]?.bytes == linked)
        #expect(areas[f.home.appending(path: "Library/Caches/Bar").path]?.explained == 0)
        #expect(areas[f.home.appending(path: "Developer/Code/Repos/Y").path]?.rules == ["repo-trees"])
        #expect(areas[f.home.appending(path: "Developer/Code/Repos/Y").path]?.explained == repo)
        #expect(areas[f.temporary.appending(path: "pytest-of-me").path]?.rules == ["pytest"])
        #expect(report.areas.map(\.explained).reduce(0, +) == report.explained)
        #expect(report.areas.map(\.bytes).reduce(0, +) == total)
        #expect(report.areas.map(\.bytes) == report.areas.map(\.bytes).sorted(by: >))
    }

    @Test func otherAppsApplicationSupportFoldersAreTheirData() {
        let home = StorageLocation.physical(FileManager.default.homeDirectoryForCurrentUser).path
        let support = home + "/Library/Application Support"
        for path in [
            support + "/Firefox", support + "/Claude/vm_bundles", "/System/Volumes/Data" + support + "/Code",
        ] {
            #expect(AppData.belongsToOtherApp(path), "\(path)")
        }
        for path in [
            support, support + "/", support + "/dev.mutx.desktop/Storage.plist",
            support + "/dev.mutx.desktop.debug",
            support + "/mutx", home + "/Library/Caches/Firefox", "/tmp/Library/Application Support/Firefox",
        ] {
            #expect(!AppData.belongsToOtherApp(path), "\(path)")
        }
    }

    @Test func skipsPromptingFoldersWithoutFullDiskAccessAndFoldsDeniedPaths() async throws {
        let f = try CoverageFixture()
        let open = try f.file("home/notes.txt", size: 1_000)
        try f.file("home/Desktop/a", size: 50_000)
        try f.file("home/Documents/b", size: 50_000)
        try f.file("home/Library/Containers/com.example.app/Data/c", size: 50_000)
        try f.file("home/Library/Mail/V10/m", size: 10)
        try f.file("home/Library/Mail b/m", size: 10)
        try f.file("home/Data/x/y/z/w/v/deep", size: 10)
        for path in ["Library/Mail", "Library/Mail b", "Data/x/y/z/w"] {
            try #require(chmod(f.home.appending(path: path).path, 0) == 0)
        }
        let report = try await CoverageReport.measure(
            f.context, rules: [], shared: f.shared, fullDiskAccess: false)
        #expect(report.measured == open)
        #expect(!report.fullDiskAccess)
        let home = f.home.path
        #expect(
            report.unreadable == [
                home + "/Desktop", home + "/Documents", home + "/Library/Containers", home + "/Library/Mail",
                home + "/Library/Mail b", home + "/Data/x/y/z",
            ])
        let granted = try await CoverageReport.measure(
            f.context, rules: [], shared: f.shared, fullDiskAccess: true)
        #expect(granted.measured > open + 150_000)
        #expect(granted.unreadable == [home + "/Library/Mail", home + "/Library/Mail b", home + "/Data/x/y/z"])
    }

    @Test func skipsContactsCalendarsAndPhotosLibrariesWithoutFullDiskAccess() async throws {
        let f = try CoverageFixture()
        let open = try f.file("home/Pictures/Screenshots/s.png", size: 1_000)
        try f.file("home/Library/Application Support/AddressBook/a", size: 10)
        try f.file("home/Library/Calendars/c", size: 10)
        try f.file("home/Pictures/Photos Library.photoslibrary/database/p", size: 10)
        try f.file("home/Pictures/Old/Archive.photoslibrary/p", size: 10)
        let report = try await CoverageReport.measure(
            f.context, rules: [], shared: f.shared, fullDiskAccess: false)
        #expect(report.measured == open)
        let home = f.home.path
        for path in [
            "/Library/Application Support/AddressBook", "/Library/Calendars",
            "/Pictures/Photos Library.photoslibrary",
            "/Pictures/Old/Archive.photoslibrary",
        ] {
            #expect(report.unreadable.contains(home + path))
        }
    }

    @Test func listsSystemProtectedFoldersAndTheMostUnexplainedAreas() async throws {
        let f = try CoverageFixture()
        let tool = try f.file("T/TemporaryDirectory.abc/x", size: 30_000)
        try f.file("T/TemporaryItems/hidden", size: 10)
        try #require(chmod(f.temporary.appending(path: "TemporaryItems").path, 0) == 0)
        try f.file("T/com.apple.daemon/TemporaryItems/hidden", size: 10)
        let daemon = try f.file("T/com.apple.daemon/state", size: 2_000)
        try #require(chmod(f.temporary.appending(path: "com.apple.daemon/TemporaryItems").path, 0) == 0)
        let big = try f.file("home/Big/data", size: 200_000)
        let mostly = try f.file("home/Mixed/loose", size: 60_000)
        let covered = try f.file("home/Mixed/cache/c", size: 100_000)
        let rules = [
            TerritoryRule(id: "tmp", paths: [f.temporary]),
            TerritoryRule(id: "mixed-cache", paths: [f.home.appending(path: "Mixed/cache")]),
        ]
        let report = try await CoverageReport.measure(
            f.context, rules: rules, shared: f.shared, fullDiskAccess: true)
        let protected = [
            f.temporary.appending(path: "TemporaryItems").path,
            f.temporary.appending(path: "com.apple.daemon/TemporaryItems").path,
        ]
        #expect(Set(report.unreadable) == Set(protected))
        #expect(report.systemProtected == protected.sorted())
        #expect(report.explained == tool + covered + daemon)
        #expect(report.unexplained.first?.path == f.home.appending(path: "Big").path)
        #expect(report.unexplained.first?.bytes == big)
        #expect(report.unexplained.dropFirst().first?.path == f.home.appending(path: "Mixed").path)
        #expect(report.unexplained.dropFirst().first.map { $0.bytes - $0.explained } == mostly)
        #expect(report.unexplained.allSatisfy { $0.bytes > $0.explained })
        #expect(!report.unexplained.contains { $0.path == f.temporary.path })
        #expect(
            report.unexplained.map(\.bytes).reduce(0, +) - report.unexplained.map(\.explained).reduce(0, +)
                == report.measured - report.explained)
    }

    @Test func namesTheRulesThatLookAfterAPath() throws {
        let f = try CoverageFixture()
        let rules = [
            TerritoryRule(id: "all-temp", paths: [f.temporary]),
            TerritoryRule(id: "node", paths: [f.temporary.appending(path: "node-compile-cache")]),
            TerritoryRule(id: "inside", paths: [f.temporary.appending(path: "node-compile-cache/v22")]),
            TerritoryRule(id: "elsewhere", paths: [f.home.appending(path: "Library/Caches")]),
            TerritoryRule(id: "sibling", paths: [f.temporary.appending(path: "node-compile-cache-old")]),
        ]
        let found = CoverageReport.rules(
            covering: f.temporary.appending(path: "node-compile-cache").path, in: f.context, rules: rules)
        #expect(found.map(\.id) == ["node", "inside"])
        let other = CoverageReport.rules(
            covering: f.temporary.appending(path: "com.example").path, in: f.context, rules: rules)
        #expect(other.map(\.id) == ["all-temp"])
        #expect(
            CoverageReport.rules(covering: f.base.appending(path: "x").path, in: f.context, rules: rules)
                .isEmpty)
    }

    @Test func fullDiskAccessProbesNeverUseTheMissingPerUserDatabase() throws {
        let f = try CoverageFixture()
        let probes = DiskAccess.probes(home: f.home)
        #expect(!probes.contains { $0.hasPrefix(f.home.path + "/Library/Application Support/com.apple.TCC") })
        #expect(probes.contains("/Library/Application Support/com.apple.TCC/TCC.db"))
        // No probe exists in a fresh home except the system one, which decides on its own.
        let result = DiskAccess.check(probes)
        #expect(result == DiskAccess.check(["/Library/Application Support/com.apple.TCC/TCC.db"]))
        #expect(CoverageReport.hasFullDiskAccess(home: f.home) == (result == .granted))
    }

    @Test func marksTheReportIncompleteBelowTheDepthLimit() async throws {
        let f = try CoverageFixture()
        try f.file("home/" + String(repeating: "d/", count: 258) + "leaf", size: 10)
        let report = try await CoverageReport.measure(
            f.context, rules: [], shared: f.shared, fullDiskAccess: true)
        #expect(!report.complete)
    }

    @Test func stopsWhenCancelled() async throws {
        let f = try CoverageFixture()
        for i in 0..<200 { try f.file("home/d\(i)/f", size: 10) }
        let context = f.context
        let shared = f.shared
        let task = Task {
            try await CoverageReport.measure(context, rules: [], shared: shared, fullDiskAccess: true)
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func checkoutsAndRepositoriesCountAsProjectWorkApartFromRules() async throws {
        let f = try CoverageFixture()
        let head = try f.file("home/Code/app/.git/HEAD", size: 100)
        let source = try f.file("home/Code/app/src/main.swift", size: 20_000)
        let modules = try f.file("home/Code/app/node_modules/x/index.js", size: 30_000)
        // A linked worktree's `.git` is a file.
        let linked =
            try f.file("home/Code/tree/.git", size: 50) + f.file("home/Code/tree/a.swift", size: 10_000)
        let bare =
            try f.file("home/Mirrors/m.git/HEAD", size: 100)
            + f.file("home/Mirrors/m.git/objects/p", size: 40_000)
            + f.file("home/Mirrors/m.git/refs/heads/main", size: 100)
        // Half a bare layout isn't a repository, and a dotfiles repository in home doesn't make home project work.
        let partial = try f.file("home/Odd/HEAD", size: 100) + f.file("home/Odd/refs/x", size: 100)
        let dotfiles = try f.file("home/.git/HEAD", size: 100)
        let notes = try f.file("home/Notes/n.txt", size: 50_000)
        let inTemporary = try f.file("shared/scratch/.git/HEAD", size: 100)
        let rule = TerritoryRule(id: "deps", paths: [f.home.appending(path: "Code/app/node_modules")])

        let report = try await CoverageReport.measure(
            f.context, rules: [rule], shared: f.shared, fullDiskAccess: true)
        #expect(report.explained == modules)
        #expect(report.project == head + source + linked + bare + inTemporary)
        #expect(report.measured == report.explained + report.project + partial + dotfiles + notes)
        #expect(report.unexplained.first?.path == f.home.appending(path: "Notes").path)
        #expect(report.unexplained.first?.unexplained == notes)
        #expect(!report.unexplained.contains { $0.path.hasPrefix(f.home.appending(path: "Code").path) })
    }

    @Test func everyMeasuredByteFallsInOneCategory() async throws {
        let f = try CoverageFixture()
        let music = try f.file("home/Music/Music/Media/song.m4a", size: 40_000)
        let archive = try f.file("home/Archives-Offline/2019/box.tar", size: 30_000)
        let library = try f.file("home/Old/Trip.photoslibrary/originals/a.heic", size: 20_000)
        let documentsRepo = try f.file("home/Documents/site/.git/HEAD", size: 100)
        let appData = try f.file("home/Library/Application Support/Some App/state.db", size: 25_000)
        let iCloud = try f.file("home/Library/Mobile Documents/com~apple~CloudDocs/notes.txt", size: 6_000)
        let cache = try f.file("home/Library/Caches/Tool/blob", size: 15_000)
        let loose = try f.file("home/Monero/chain.lmdb", size: 50_000)
        let app = try f.file("volume/Applications/Tool.app/Contents/MacOS/tool", size: 35_000)
        let shared = try f.file("volume/Users/Shared/Edit.fcpbundle/media", size: 12_000)
        let rule = TerritoryRule(id: "caches", paths: [f.home.appending(path: "Library/Caches/Tool")])

        let report = try await CoverageReport.measure(
            f.context, rules: [rule], shared: f.shared, fullDiskAccess: true,
            system: [f.base.appending(path: "volume").path])
        #expect(report.explained == cache)
        #expect(report.project == documentsRepo)
        #expect(report.personal == music + archive + library + iCloud + shared)
        #expect(report.system == appData + app)
        #expect(report.unexplainedBytes == loose)
        #expect(report.measured == report.explained + report.project + report.personal + report.system + loose)
        #expect(abs(report.coverage - Double(report.measured - loose) / Double(report.measured)) < 1e-9)
        #expect(report.unexplained.first?.path == f.home.appending(path: "Monero").path)
        #expect(report.unexplained.allSatisfy { $0.unexplained > 0 })
        #expect(report.areas.map(\.personal).reduce(0, +) == report.personal)
        #expect(report.areas.map(\.system).reduce(0, +) == report.system)
        #expect(report.areas.map(\.bytes).reduce(0, +) == report.measured)
    }

    @Test func theSystemHelperAddsOnlyWhatTheWalkCouldNotRead() async throws {
        struct Helper: SystemHelping {
            let measurements: [SystemMeasurement]
            var available: Bool { true }
            func measure() async throws -> [SystemMeasurement] { measurements }
            func candidates() async throws -> [SystemCandidate] { [] }
            func hold(_ request: SystemHoldRequest) async throws -> SystemHeldItem { throw SystemRefusal("no") }
            func restore(_ id: String) async throws {}
            func purge(_ id: String, graceHours: Int) async throws {}
            func held() async throws -> [SystemHeldItem] { [] }
            func purgePageCache() async throws {}
        }
        let f = try CoverageFixture()
        let open = try f.file("volume/db/open/file", size: 10_000)
        try f.file("volume/db/locked/secret", size: 10_000)
        try #require(chmod(f.base.appending(path: "volume/db/locked").path, 0) == 0)
        let db = f.base.appending(path: "volume/db").path
        // The helper sees the whole area, the part the walk read included, and a nested area inside it.
        let helper = Helper(measurements: [
            SystemMeasurement(
                area: "db", title: "Databases", path: db, bytes: open + 1_000_000, complete: true),
            SystemMeasurement(
                area: "locked", title: "Locked", path: db + "/locked", bytes: 1_000_000, complete: true,
                parent: "db"),
            SystemMeasurement(
                area: "other-accounts-temporary", title: "Others", path: "/private/var/folders", bytes: 500,
                complete: true, count: 1),
        ])
        let usage = APFSUsage(
            container: "disk9", capacity: 1_000_000_000, free: 400_000_000,
            volumes: [
                .init(name: "Data", roles: ["Data"], device: "disk9s5", used: 500_000_000),
                .init(name: "Macintosh HD", roles: ["System"], device: "disk9s1", used: 90_000_000),
            ], data: "disk9s5", others: [.init(name: "iOS Simulator", roles: [], device: "disk12s1", used: 5)])
        let report = try await CoverageReport.measure(
            f.context, rules: [], shared: f.shared, fullDiskAccess: true,
            system: [f.base.appending(path: "volume").path], helper: helper, volumes: { _ in usage })
        let locked = f.base.appending(path: "volume/db/locked").path
        #expect(report.rootOnly == [locked])
        #expect(report.privileged?.map(\.area) == ["db", "other-accounts-temporary"])
        #expect(report.privilegedBytes == 1_000_500)
        #expect(report.measured == open)
        let reconciliation = try #require(report.reconciliation)
        let lines = Dictionary(uniqueKeysWithValues: reconciliation.lines.map { ($0.id, $0) })
        #expect(lines["privileged"]?.bytes == 1_000_500 && lines["privileged"]?.source == .helper)
        #expect(lines["unattributed"]?.bytes == 500_000_000 - report.measured - 1_000_500)
        #expect(lines["volume.disk9s1"]?.bytes == 90_000_000 && lines["volume.disk9s1"]?.source == .macOS)
        #expect(lines["container"]?.bytes == 10_000_000)
        #expect(reconciliation.total == usage.used)
        #expect(reconciliation.others.map(\.name) == ["iOS Simulator"])
    }

    /// Timing only, read-only: `MUTX_BENCH=real swift test --filter realHome` measures this Mac's home and temporary folders.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MUTX_BENCH"] == "real")) func realHome()
        async throws
    {
        let context = TidyContext(
            home: FileManager.default.homeDirectoryForCurrentUser,
            temporary: StorageLocation.physical(FileManager.default.temporaryDirectory), now: Date(),
            liveness: Liveness(holders: [], programs: [], complete: true), policy: TidyPolicy(),
            projectFolders: [])
        let start = Date()
        let report = try await CoverageReport.measure(context, rules: TidyEngine.rules)
        print("COVERAGE full disk access \(report.fullDiskAccess), complete \(report.complete)")
        let gib = { (bytes: Int64) in String(format: "%.1f GiB", Double(bytes) / 1_073_741_824) }
        print(
            "COVERAGE \(String(format: "%.1f", Date().timeIntervalSince(start))) s, measured \(gib(report.measured)),"
                + " explained \(gib(report.explained)) (\(String(format: "%.1f", report.ratio * 100)) %),"
                + " project work \(gib(report.project)) (\(String(format: "%.1f", report.projectRatio * 100)) %),"
                + " used \(gib(report.used)), free \(gib(report.free)), \(report.areas.count) areas,"
                + " \(report.unreadable.count) unreadable")
        for area in report.areas {
            print("COVERAGE area", gib(area.bytes), "explained", gib(area.explained), area.rules, area.path)
        }
        for area in report.unexplained {
            print("COVERAGE unexplained", gib(area.unexplained), "of", gib(area.bytes), area.path)
        }
        for path in report.unreadable { print("COVERAGE unreadable", path) }
        print("COVERAGE system protected \(report.systemProtected)")
        print("COVERAGE unreadable omitted \(report.unreadableOmitted)")
    }

    @Test func aReplayedIndexAnswersExactlyLikeAColdWalk() async throws {
        let f = try CoverageFixture()
        let support = f.base.appending(path: "support")
        var context = f.context
        context.caches = support
        try f.file("home/Library/Caches/Foo/a", size: 20_000)
        try f.file("home/Developer/Code/Repos/Y/src/deep/x", size: 30_000)
        try f.file("home/gone/b", size: 9_000)
        try f.file("T/pytest-of-me/t", size: 2_000)
        let rules = [TerritoryRule(id: "caches", paths: [f.home.appending(path: "Library/Caches/Foo")])]
        _ = try await CoverageReport.measure(context, rules: rules, shared: f.shared, fullDiskAccess: true)
        let saved = try FileManager.default.contentsOfDirectory(atPath: support.path)
        #expect(saved.contains { $0.hasPrefix("disk-index-") && $0.hasSuffix(".bin") })

        try f.file("home/Library/Caches/Foo/new/c", size: 40_000)
        try f.file("home/Developer/Code/Repos/Y/src/deep/x", size: 60_000)
        try FileManager.default.removeItem(at: f.home.appending(path: "gone"))
        try FileManager.default.moveItem(
            at: f.temporary.appending(path: "pytest-of-me"),
            to: f.home.appending(path: "Library/Caches/Foo/moved"))
        let now = FSEventsGetCurrentEventId()
        _ = DiskChanges.since(now, after: now, marker: f.base.appending(path: "settle"), timeout: 10)

        let warm = try await CoverageReport.measure(
            context, rules: rules, shared: f.shared, fullDiskAccess: true)
        let cold = try await CoverageReport.measure(
            f.context, rules: rules, shared: f.shared, fullDiskAccess: true)
        #expect(
            warm.measured == cold.measured && warm.explained == cold.explained && warm.project == cold.project)
        #expect(warm.areas == cold.areas && warm.unexplained == cold.unexplained)
        #expect(warm.unreadable == cold.unreadable)
        #expect(warm.areas.first { $0.path == f.home.appending(path: "gone").path } == nil)
    }
}
