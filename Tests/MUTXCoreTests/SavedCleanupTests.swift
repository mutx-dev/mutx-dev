import Foundation
import Testing

@testable import MUTXCore

@Suite(.attended) struct SavedCleanupTests {
    private func inventory(_ fixture: TidyFixture, _ findings: [TidyFinding], at date: Date = .now)
        -> DeveloperInventory
    {
        DeveloperInventory(
            survey: TidySurvey(
                date: date, outcomes: [.init(rule: "app-caches", findings: findings, problem: nil, seconds: 0)],
                liveness: fixture.context().liveness.summary),
            repositories: [], folders: [], keeping: [], problems: [])
    }

    @Test func theLastScanComesBackWithoutWhatIsGone() throws {
        let fixture = try TidyFixture()
        let kept = try fixture.finding(fixture.folder("home/kept"), rule: "app-caches")
        let gone = try fixture.folder("home/gone")
        let findings = [kept, try fixture.finding(gone, rule: "app-caches")]
        try FileManager.default.createDirectory(at: fixture.support, withIntermediateDirectories: true)
        #expect(SavedCleanup.load(in: fixture.support) == nil)

        SavedCleanup(roots: [fixture.root], keeping: [], inventory: inventory(fixture, findings))
            .save(in: fixture.support)
        try FileManager.default.removeItem(at: gone)

        let saved = try #require(SavedCleanup.load(in: fixture.support))
        #expect(saved.roots == [fixture.root])
        // Everything the executor compares survives, dates included.
        #expect(saved.inventory.survey.findings == [kept])
        let file = fixture.support.appending(path: SavedCleanup.fileName)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func aSavedItemThatChangedIsNotRemoved() async throws {
        let fixture = try TidyFixture()
        let same = try fixture.folder("home/same")
        let changed = try fixture.folder("home/changed")
        let findings = try [same, changed].map { try fixture.finding($0, rule: "scratch") }
        try FileManager.default.createDirectory(at: fixture.support, withIntermediateDirectories: true)
        SavedCleanup(roots: [], keeping: [], inventory: inventory(fixture, findings)).save(in: fixture.support)
        let saved = try #require(SavedCleanup.load(in: fixture.support)).inventory.survey
        try FileManager.default.removeItem(at: changed)
        try FileManager.default.createDirectory(at: changed, withIntermediateDirectories: false)
        try Data("new work".utf8).write(to: changed.appending(path: "draft"))

        let run = await fixture.executor([StubRule(id: "scratch")]).apply(
            TidyPlan(findings: saved.findings, created: saved.date), trigger: .manual,
            context: fixture.context())

        #expect(run.entries.map(\.original) == [same.path])
        #expect(FileManager.default.fileExists(atPath: changed.appending(path: "draft").path))
    }

    @Test func measuredSizesCarryOverOnlyToUnchangedItems() throws {
        let fixture = try TidyFixture()
        var same = try fixture.finding(fixture.folder("home/same"), rule: "app-caches")
        var other = try fixture.finding(fixture.folder("home/other"), rule: "app-caches")
        let new = inventory(fixture, [same, other]).survey
        same.freeable = Freeable()
        other.freeable = same.freeable
        let replaced = TidyFinding(
            rule: other.rule, path: other.path, title: other.title, detail: other.detail, bytes: other.bytes,
            lastActivity: other.lastActivity, owner: other.owner, action: other.action, fingerprint: "older",
            freeable: other.freeable)

        let carried = new.carrying(inventory(fixture, [same, replaced]).survey)

        #expect(carried.findings.map { $0.freeable != nil } == [true, false])
    }

    @Test func onlyOldResultsSomeoneUsedLatelyAreMadeAgain() throws {
        let fixture = try TidyFixture()
        let now = Date.now
        func due(scanned: Double, opened: Double) -> Bool {
            SavedCleanup(
                roots: [], keeping: [],
                inventory: inventory(fixture, [], at: now.addingTimeInterval(-scanned * 3600)),
                opened: now.addingTimeInterval(-opened * 3600)
            ).due(at: now)
        }
        #expect(!due(scanned: 1, opened: 1))
        #expect(due(scanned: 3.5, opened: 3.5))
        #expect(!due(scanned: 24 * 8, opened: 24 * 8))
    }
}
