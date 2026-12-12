import Foundation
import Testing
@testable import MUTX
@testable import MUTXCore

private struct FakeRule: TidyRule {
    let id: String
    var title: String { id }
    var summary: String { "Fake rule." }
    var group = TidyGroup.temporary
    var safety = TidySafety.regenerable
    var defaultHours: Int { 24 }
    func territory(in context: TidyContext) -> [URL] { [] }
    func findings(in context: TidyContext) async throws -> [TidyFinding] { [] }
    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {}
}

private func finding(_ rule: String, _ name: String, _ bytes: Int64) -> TidyFinding {
    TidyFinding(
        rule: rule, path: "/private/tmp/\(name)", title: name, detail: "Old.", bytes: bytes, lastActivity: nil,
        owner: nil, action: .trash, fingerprint: "1:2:3:4")
}

private func folder() throws -> URL {
    let url = StorageLocation.physical(URL.temporaryDirectory).appending(path: "mutx-app-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

struct PermissionProbeTests {
    @Test func firstExistingProbeDecidesAndMissingOnesAreSkipped() throws {
        let root = try folder()
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o644], ofItemAtPath: root.appending(path: "locked").path)
            try? FileManager.default.removeItem(at: root)
        }
        let readable = root.appending(path: "readable")
        let locked = root.appending(path: "locked")
        let missing = root.appending(path: "missing").path
        try Data().write(to: readable)
        try Data().write(to: locked)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)

        #expect(FullDiskAccess.check([missing]) == .unknown)
        #expect(FullDiskAccess.check([missing, readable.path]) == .granted)
        #expect(FullDiskAccess.check([missing, locked.path, readable.path]) == .denied)
    }

    @Test func aSymbolicLinkProbeIsNeverFollowed() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "target")
        try Data().write(to: target)
        let link = root.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(FullDiskAccess.check([link.path]) != .granted)
    }
}

struct DiscoveryTests {
    @Test func findsHarnessesAndOutermostProjectFoldersWithoutFollowingLinks() throws {
        let home = try folder()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = FileManager.default
        for path in [
            ".codex", ".t3", "Developer/Code/Repos/app/.git", "Projects/notes", "src/tool/.git",
            "dev/a/b/c/d/.git",
        ] {
            try manager.createDirectory(at: home.appending(path: path), withIntermediateDirectories: true)
        }
        try manager.createSymbolicLink(
            at: home.appending(path: "GitHub"), withDestinationURL: home.appending(path: "src"))
        try manager.createSymbolicLink(
            at: home.appending(path: ".claude"), withDestinationURL: home.appending(path: ".codex"))
        let bollard = home.appending(path: "Bollard.app")

        let found = Discovery.scan(home: home, bollard: bollard)

        #expect(found.projectFolders.map(\.lastPathComponent) == ["Developer", "src"])
        #expect(found.harnesses.filter(\.found).map(\.name) == ["Codex", "T3 Code"])
        #expect(!found.bollard)
        try manager.createDirectory(at: bollard, withIntermediateDirectories: true)
        #expect(Discovery.scan(home: home, bollard: bollard).bollard)
    }

    @Test func repositorySearchStopsAtItsDepthAndBudget() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appending(path: "a/b/c/.git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: root.appending(path: "node_modules/x/.git"), withIntermediateDirectories: true)
        #expect(Discovery.containsRepository(root, depth: 3))
        #expect(!Discovery.containsRepository(root, depth: 2))
        #expect(!Discovery.containsRepository(root, depth: 3, budget: 1))
        #expect(!Discovery.containsRepository(root.appending(path: "node_modules"), depth: 0))
    }

    @Test func aHugeFirstFolderCantHideARepositoryBesideIt() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default
        for index in 0..<30 {
            try manager.createDirectory(
                at: root.appending(path: "a-huge/\(index)"), withIntermediateDirectories: true)
        }
        try manager.createDirectory(at: root.appending(path: "z-repo/.git"), withIntermediateDirectories: true)
        #expect(Discovery.containsRepository(root, depth: 3, budget: 10))
    }

    @Test func foldersMatchByIdentityNotSpelling() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let developer = root.appending(path: "Developer")
        try FileManager.default.createDirectory(at: developer, withIntermediateDirectories: true)
        let respelled = root.appending(path: "developer/")
        let insensitive =
            try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames == false
        #expect(Discovery.contains([developer], respelled) == insensitive)
        #expect(Discovery.contains([developer], root.appending(path: "Developer/")))
        #expect(!Discovery.contains([developer], root))
    }
}

struct PolicyUpdateTests {
    @Test func anUpdateKeepsEditsMadeElsewhereSinceTheLastRead() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "MUTX/policy.json")
        try TidyPolicy.update(at: file) { $0.hours["scratch"] = 12 }
        // Another process, such as `mutx --protect`, saves without the app knowing.
        var outside = TidyPolicy.load(from: file)
        outside.protected.append("/private/tmp/keep")
        outside.automatic = true
        try outside.save(to: file)

        let saved = try TidyPolicy.update(at: file) { $0.hours["scratch"] = 48 }

        #expect(saved.protected == ["/private/tmp/keep"])
        #expect(saved.automatic)
        #expect(TidyPolicy.load(from: file).hours == ["scratch": 48])
    }

    @Test func anUnreadablePolicyIsNeverReplacedWithDefaults() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "policy.json")
        let broken = Data(#"{"protected": ["/private/tmp/keep"],"#.utf8)
        try broken.write(to: file)

        #expect(throws: Failure.self) { try TidyPolicy.update(at: file) { $0.automatic = true } }
        #expect(try Data(contentsOf: file) == broken)
    }
}

struct TidyOverviewTests {
    @Test func splitsAutomaticAndReviewAndIgnoresRulesThatAreOff() {
        let rules: [any TidyRule] = [
            FakeRule(id: "scratch"),
            FakeRule(id: "deps", group: .dependencies, safety: .recoverable),
            FakeRule(id: "logs", group: .agents, safety: .irreplaceable),
            FakeRule(id: "quiet"),
        ]
        var policy = TidyPolicy()
        policy.modes = ["logs": .automatic, "quiet": .off]
        let survey = TidySurvey(
            date: .now,
            outcomes: [
                .init(
                    rule: "scratch", findings: [finding("scratch", "a", 10), finding("scratch", "b", 30)],
                    problem: nil, seconds: 0),
                .init(rule: "deps", findings: [finding("deps", "c", 100)], problem: nil, seconds: 0),
                .init(rule: "logs", findings: [finding("logs", "d", 1000)], problem: nil, seconds: 0),
                .init(rule: "quiet", findings: [finding("quiet", "e", 5)], problem: nil, seconds: 0),
            ],
            liveness: Liveness.Summary(processes: 0, paths: 0, complete: true, bollard: false))

        let overview = TidyOverview(rules: rules, policy: policy, survey: survey)

        #expect(overview.automatic == 40)
        #expect(overview.review == 1100)
        #expect(overview.rules.map(\.mode) == [.automatic, .review, .review, .off])
        #expect(overview.rules[0].findings.map(\.title) == ["b", "a"])
        #expect(overview.automaticFindings.count == 2)
        #expect(overview.group(.temporary).map(\.id) == ["scratch", "quiet"])
        #expect(TidyOverview(rules: rules, policy: policy, survey: nil).total == 0)
    }

    @Test func reclaimedBinsSeparateRunsAndDropRestoredItems() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let dates = TimeRange.week.bins(ending: now, calendar: calendar)
        func run(_ trigger: TidyTrigger, _ started: Date, _ entries: [(Int64, TidyEntry.State)]) -> TidyRun {
            var run = TidyRun(id: UUID().uuidString, trigger: trigger, started: started)
            run.entries = entries.map { bytes, state in
                TidyEntry(
                    id: UUID().uuidString, run: run.id, rule: "r", original: "/x", trashed: nil, bytes: bytes,
                    date: started, state: state, restore: nil)
            }
            return run
        }
        let runs = [
            run(.scheduled, now, [(100, .trashed), (50, .restored)]),
            run(.manual, now, [(7, .purged)]),
            run(.hook, now.addingTimeInterval(-86_400), [(3, .removed)]),
            run(.scheduled, now.addingTimeInterval(-30 * 86_400), [(999, .trashed)]),
        ]

        let bins = TidyOverview.reclaimed(runs, dates: dates, range: .week, calendar: calendar)

        #expect(bins.unattended.suffix(2) == [3, 100])
        #expect(bins.manual.last == 7)
        #expect(bins.unattended.compactMap(\.self).reduce(0, +) == 103)
    }

    @Test func onlyUnseenDefaultAutomaticRulesAreHeldForReview() {
        let rules: [any TidyRule] = [
            FakeRule(id: "seen"), FakeRule(id: "new"), FakeRule(id: "chosen"),
            FakeRule(id: "deps", safety: .recoverable),
        ]
        var policy = TidyPolicy()
        policy.modes = ["chosen": .automatic]

        let held = TidyOverview.unannounced(rules, policy: policy, known: ["seen"])

        #expect(held.map(\.id) == ["new"])
    }

    @Test func announcesOnlyUnattendedRunsFinishedSinceTheLastNotice() {
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        func run(_ trigger: TidyTrigger, finished: Date?, bytes: Int64) -> TidyRun {
            var run = TidyRun(id: UUID().uuidString, trigger: trigger, started: since.addingTimeInterval(-60))
            run.finished = finished
            run.entries = [
                TidyEntry(
                    id: UUID().uuidString, run: run.id, rule: "r", original: "/x", trashed: nil, bytes: bytes,
                    date: since, state: .trashed, restore: nil)
            ]
            return run
        }
        let later = since.addingTimeInterval(600)
        let runs = [
            run(.scheduled, finished: since.addingTimeInterval(60), bytes: 100),
            run(.hook, finished: later, bytes: 20),
            run(.manual, finished: later, bytes: 5000),
            run(.scheduled, finished: since, bytes: 7),
            run(.scheduled, finished: nil, bytes: 9),
        ]

        let news = TidyOverview.announcement(runs, after: since)

        #expect(news?.bytes == 120)
        #expect(news?.items == 2)
        #expect(news?.latest == later)
        #expect(TidyOverview.announcement(runs, after: later) == nil)
    }

    @Test func freeSpaceKeepsTheLatestSamplePerHourAndBin() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let hour = Date(
            timeIntervalSince1970: 1_800_000_000 - 1_800_000_000.truncatingRemainder(dividingBy: 3600))
        var samples = [SpaceSample]()
        samples = SpaceSample.record(
            SpaceSample(date: hour.addingTimeInterval(-100 * 86_400), free: 1), in: samples, calendar: calendar)
        samples = SpaceSample.record(
            SpaceSample(date: hour.addingTimeInterval(60), free: 10), in: samples, calendar: calendar)
        samples = SpaceSample.record(
            SpaceSample(date: hour.addingTimeInterval(120), free: 20), in: samples, calendar: calendar)
        samples = SpaceSample.record(
            SpaceSample(date: hour.addingTimeInterval(3700), free: 30), in: samples, calendar: calendar)

        #expect(samples.map(\.free) == [20, 30])
        let dates = TimeRange.hours.bins(ending: hour.addingTimeInterval(3700), calendar: calendar)
        let values = TidyOverview.free(samples, dates: dates, range: .hours, calendar: calendar)
        #expect(values.suffix(2) == [20, 30])
        #expect(values.dropLast(2).allSatisfy { $0 == nil })
    }
}
