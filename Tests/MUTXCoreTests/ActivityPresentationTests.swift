import Foundation
import Testing

@testable import MUTX
@testable import MUTXCore

struct ActivityPresentationTests {
    private let now = Date(timeIntervalSince1970: 1_755_007_200)
    private let id = "3254d393-c042-4338-a346-02bed5eafe34"

    private func entry(
        _ state: TidyEntry.State = .trashed, freeable: Int64 = 20,
        worktree: TidyEntry.Worktree? = nil, repository: TidyEntry.Repository? = nil
    ) -> TidyEntry {
        TidyEntry(
            id: UUID().uuidString, run: id, rule: "fixture", original: "/fixture/item",
            trashed: "/fixture/Trash/item", bytes: 100, date: now, state: state, restore: "legacy instructions",
            freeable: freeable, worktree: worktree, repository: repository)
    }

    @Test func historyAndEstimateUseExactlyTheVisibleBins() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Rome"))
        for range in TimeRange.allCases {
            let dates = range.bins(ending: now, calendar: calendar)
            let start = try #require(dates.first)
            var first = TidyRun(id: "first", trigger: .scheduled, started: start)
            first.entries = [entry(), entry(.restored, freeable: 900)]
            var last = TidyRun(id: "last", trigger: .manual, started: now)
            last.entries = [entry(.purged, freeable: 10), entry(.removed, freeable: 0)]
            var older = TidyRun(id: "older", trigger: .cli, started: start.addingTimeInterval(-1))
            older.entries = [entry(freeable: 300)]
            let later = now.addingTimeInterval(1)
            let future = TidyRun(id: "future", trigger: .hook, started: later)
            let activity = ActivityPresentation(
                runs: [future, last, first, older],
                space: [
                    SpaceSample(date: older.started, free: 500), SpaceSample(date: start, free: 99),
                    SpaceSample(date: now, free: 0), SpaceSample(date: later, free: 9_999),
                ], range: range, now: now, calendar: calendar)
            #expect(activity.dates == dates)
            #expect(activity.runs.map(\.id) == ["last", "first"])
            #expect(activity.older.map(\.id) == ["older"])
            #expect(activity.estimate == 30)
            #expect(activity.free.compactMap { $0 } == [99, 0])
            let collapsed = ActivityPresentation(
                runs: [future, last, first, older], space: nil, range: range, now: now, calendar: calendar)
            #expect(collapsed.free.isEmpty)
            #expect(collapsed.estimate == activity.estimate)
            #expect(collapsed.dates == activity.dates)
        }
    }

    @Test func hourlySamplesStaySeparateAcrossTheRepeatedAutumnHour() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Rome"))
        let formatter = ISO8601DateFormatter()
        let early = try #require(formatter.date(from: "2026-10-25T02:00:00+02:00"))
        let late = early.addingTimeInterval(3600)
        let samples = SpaceSample.record(
            SpaceSample(date: late, free: 8), in: [SpaceSample(date: early, free: 5)], calendar: calendar)
        #expect(samples.map(\.free) == [5, 8])
        let daily = TimeRange.week.bins(ending: late, calendar: calendar)
        let values = TidyOverview.free(
            Array(samples.reversed()), dates: daily, range: .week, calendar: calendar)
        #expect(values.compactMap { $0 } == [8])
    }

    @Test func ruleSearchIncludesToolsHeldForReference() throws {
        let rule = try #require(TidyEngine.rules.first { $0.id == "agent-app-data" })
        let report = TidyFinding(
            rule: rule.id, path: "/fixture/personal-folder", title: "Agent state",
            detail: "Includes a tool sandbox.",
            bytes: 42, lastActivity: nil, owner: "Example CLI", action: TidyAction(.report), fingerprint: "stub"
        )
        let row = RuleStatus(rule: rule, mode: .review, findings: [], reports: [report], problem: nil)
        #expect(row.matches("example cli"))
        #expect(row.matches("sandbox"))
        #expect(row.matches("personal-folder"))
        #expect(!row.matches("missing-tool-1234"))
    }

    @Test func aLocalReportFollowsPutBackAndPreservesFailedFindings() {
        var original = TidyRun(id: id, trigger: .manual, started: now)
        original.entries = [entry(), entry(freeable: 4)]
        original.skipped = [
            .init(finding: "failed", reason: "Operation failed."),
            .init(finding: "kept", reason: "In use."),
        ]
        let report = CleanupReport(run: original, failed: ["failed"])
        var latest = original
        latest.entries[0].state = .restored
        let other = TidyRun(id: "another", trigger: .scheduled, started: now)
        let updated = report.updated(in: [other, latest])
        #expect(updated.failures.map(\.finding) == ["failed"])
        #expect(updated.kept.map(\.finding) == ["kept"])
        #expect(updated.removed.filter { $0.state == .trashed }.map(\.id) == [latest.entries[1].id])
        let receipt = ActivityReceipt(updated.run)
        #expect(receipt.estimate == 4)
        #expect(receipt.outcome.contains("1 put back"))
        #expect(receipt.outcome.contains("1 in Trash"))
        latest.entries[1].state = .restored
        let restored = report.updated(in: [latest])
        #expect(!restored.removed.contains { $0.state == .trashed })
        #expect(ActivityReceipt(restored.run).estimate == 0)
        #expect(!ActivityReceipt(restored.run).outcome.contains("in Trash"))
        #expect(report.updated(in: [other]).removed == original.entries)
    }

    @Test func freeVolumeChangesAreSeparateFromCleanupEstimatesAndRestores() throws {
        var run = TidyRun(id: id, trigger: .scheduled, started: now)
        run.entries = [entry(freeable: 0)]
        run.space = .init(
            before: .init(free: 250, used: 400, purgeable: 50),
            after: .init(free: 230, used: 420, purgeable: nil))
        run.purge = .init(items: 2, promised: 100, freed: 25)
        let receipt = ActivityReceipt(run)
        #expect(receipt.estimate == 0)
        let change = try #require(receipt.volume)
        #expect(change.contains(Readout.delta(-20)))
        #expect(change.contains(Readout.delta(25)))
        #expect(!change.contains("100 B"))
        #expect(TidyFormat.reclaimed(run).contains("0 B"))
    }

    @Test func recoveryUsesOnlyTheQuotedBundleExecutableAndAnExactRunUUID() throws {
        let executable = URL(filePath: "/An Agent's $(test)/MUTX.app/Contents/MacOS/MUTX")
        let command = try #require(TidyFormat.recoveryCommand(for: id, executable: executable))
        #expect(command == "'/An Agent'\\''s $(test)/MUTX.app/Contents/MacOS/MUTX' --recovery \(id) --json")
        #expect(
            TidyFormat.recoveryCommand(for: id.uppercased(), executable: executable)?.contains(id.uppercased())
                == true)
        for invalid in ["", "legacy", "--undo", id + "\n", id + " --undo", id + "\0"] {
            #expect(TidyFormat.recoveryCommand(for: invalid, executable: executable) == nil)
        }
        #expect(TidyFormat.recoveryCommand(for: id, executable: nil) == nil)
        #expect(TidyFormat.recoveryCommand(for: id, executable: URL(filePath: "/bad\npath")) == nil)
        #expect(TidyFormat.recoveryCommand(for: id, executable: URL(string: "https://example.com/tool")) == nil)
    }

    @Test func receiptShowsExactProjectIdentityWithoutLegacyCommands() {
        let head = String(repeating: "a", count: 40)
        let repository = TidyEntry.Repository(owner: "owner", name: "sample", branch: "release/1", head: head)
        #expect(
            TidyFormat.revision(entry(repository: repository)) == "GitHub owner/sample · release/1 · \(head)")
        let tree = TidyEntry.Worktree(common: "/project/.git", head: head, branch: "main")
        #expect(TidyFormat.revision(entry(worktree: tree)) == "Git /project/.git · main · \(head)")
        let detached = TidyEntry.Worktree(common: "/project/.git", head: head, branch: nil)
        #expect(TidyFormat.revision(entry(worktree: detached)) == "Git /project/.git · Detached HEAD · \(head)")
        #expect(TidyFormat.revision(entry(.removed)) == nil)
    }

    @Test func distinguishesSizeOnlyFromAFullySharedSmallFile() {
        var finding = TidyFinding(
            rule: "fixture", path: "/fixture/item", title: "Test", detail: "",
            bytes: 4096, lastActivity: nil, owner: nil, action: .trash, fingerprint: "fixture")
        #expect(TidyFormat.measurement(finding) == nil)
        finding.freeable = .unmeasured(4096)
        #expect(TidyFormat.measurement(finding)?.label == "Size only")
        var shared = Freeable()
        shared.apparent = 4096
        shared.cloned = 4096
        finding.freeable = shared
        #expect(TidyFormat.measurement(finding)?.label == "Est. 0 B")
        #expect(TidyFormat.measurement(finding)?.help.contains("clones") == true)
    }

    @Test func permissionAndHourlyScheduleHaveIndependentStates() {
        for scheduled in [false, true] {
            let off = TidyFormat.permission(automatic: false, scheduled: scheduled, grace: 72)
            let on = TidyFormat.permission(automatic: true, scheduled: scheduled, grace: 72)
            for caption in [off, on] {
                #expect(caption.contains(scheduled ? "schedule on" : "schedule off"))
                #expect(caption.contains("command line"))
                #expect(!caption.contains("Tidy Now"))
            }
            #expect(off.contains("paused"))
            #expect(on.contains("3 days"))
        }
        #expect(
            TidyFormat.permission(automatic: true, scheduled: false, grace: 0).contains("leaves Trash alone"))
    }

    @Test(arguments: NukeLevel.allCases)
    func cleanupMotionFollowsTheReceiptAndNeverClaimsUnmovedBytes(level: NukeLevel) throws {
        var presentation = CleanupRunState(level: level, count: 4, started: 100)
        #expect(presentation.phase(at: 101) == 0)
        #expect(presentation.phase(at: 999) == 0)
        var run = TidyRun(id: id, trigger: .manual, started: now)
        run.entries = [entry(), entry(), entry(.restored), entry(.removed)]
        presentation.complete(.init(run: run, failed: []), at: 111)
        #expect(presentation.release == 111)
        #expect(presentation.phase(at: 111) == 0)
        #expect(presentation.phase(at: 111.05) > 0)
        #expect(presentation.phase(at: 114) == 1)
        #expect(presentation.moved == 2 && presentation.bytes == run.inTrash)
        #expect(presentation.bytes == 40)

        var fast = CleanupRunState(level: level, count: 4, started: 100)
        fast.complete(.init(run: run, failed: []), at: 100.04)
        #expect(fast.report != nil)
        #expect(try #require(fast.release) > 100.04)
        var stopped = CleanupRunState(level: level, count: 1, started: 100)
        run.entries = []
        run.skipped = [.init(finding: "fixture", reason: "In use.")]
        stopped.complete(.init(run: run, failed: []), at: 100.04)
        #expect(stopped.moved == 0 && stopped.bytes == 0)
        #expect(stopped.release == 100.04)
        #expect(stopped.phase(at: 100.35) == 1)
    }

    @Test func itemsDeletedForGoodCountAsClearedButNotAsTrashOrPutBack() {
        var run = TidyRun(id: id, trigger: .manual, started: now)
        run.entries = [entry(.deleted, freeable: 70), entry(.deleted, freeable: 30), entry()]
        var presentation = CleanupRunState(level: .sweep, count: 3, started: 100)
        presentation.complete(.init(run: run, failed: []), at: 111)
        #expect(presentation.moved == 3 && presentation.trashed == 1)
        #expect(presentation.deleted == 100 && presentation.bytes == 20)
        #expect(run.deleted == 100 && run.inTrash == 20)
        let receipt = ActivityReceipt(run)
        #expect(receipt.outcome.contains("2 deleted for good") && receipt.outcome.contains("1 in Trash"))
        #expect(receipt.estimate == 120)
        #expect(TidyEntry.State.deleted.label == "Deleted for good")
    }

    @Test func itemsMUTXCouldNotFinishDeletingNeverCountAsFreedOrDeleted() {
        var run = TidyRun(id: id, trigger: .manual, started: now)
        run.entries = [entry(.deleted, freeable: 70), entry(.retained, freeable: 30), entry()]
        #expect(run.deleted == 70 && run.retained == 1 && run.inTrash == 20)
        // Activity's headline, chart, receipt and notifications share this figure.
        #expect(TidyOverview.reclaimed(run) == 90)
        let bins = TidyOverview.reclaimed([run], dates: TimeRange.week.bins(ending: now), range: .week)
        #expect(bins.manual.compactMap { $0 }.reduce(0, +) == 90)
        let receipt = ActivityReceipt(run)
        #expect(receipt.estimate == 90)
        #expect(
            receipt.outcome.contains("1 deleted for good") && receipt.outcome.contains("1 not fully deleted"))
        #expect(TidyFormat.reclaimed(run) == "≈ \(Readout.size(Int64(90)))")
        #expect(TidyEntry.State.retained.label == "Not fully deleted")

        var presentation = CleanupRunState(level: .sweep, count: 3, started: 100)
        presentation.complete(.init(run: run, failed: []), at: 111)
        #expect(presentation.moved == 3 && presentation.deleted == 70 && presentation.retained == 1)
        // The cleanup result is made when the run returns; the purge can still leave the other item behind.
        var settled = run
        settled.entries[0].state = .retained
        presentation.settle(settled)
        #expect(presentation.deleted == 0 && presentation.retained == 2)
        #expect(TidyOverview.reclaimed(settled) == 20)
    }
}
