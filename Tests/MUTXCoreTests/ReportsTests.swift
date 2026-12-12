import Foundation
import Testing

@testable import MUTXCore

struct ReportsTests {
    private let now = Date(timeIntervalSince1970: 1_798_986_600)
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    @Test func timeRangesUseClockHoursAndLocalCalendarDays() throws {
        var eastern = calendar
        eastern.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let date = try #require(eastern.date(from: .init(year: 2026, month: 11, day: 1, hour: 5)))
        let bins = TimeRange.hours.bins(ending: date, calendar: eastern)
        #expect(Set(bins).count == 24)
        #expect(bins.filter { eastern.component(.hour, from: $0) == 1 }.count == 2)
        for span in [TimeRange.week, .month, .quarter] {
            let days = span.bins(ending: date, calendar: eastern)
            #expect(days.count == span.rawValue)
            #expect(days.allSatisfy { eastern.startOfDay(for: $0) == $0 })
        }
    }

    @Test func modelCoverageAndSessionCountsSurviveGroupingAndFiltering() throws {
        let dates = TimeRange.hours.bins(ending: now, calendar: calendar)
        let samples: [UsageSample] = [
            .init(
                provider: .codex, model: "gpt-5.4", hour: dates[0], session: "a",
                tokens: .init(input: 1_000_000)),
            .init(provider: .codex, model: "unknown", hour: dates[1], session: "a", tokens: .init(input: 60)),
            .init(
                provider: .claude, model: "unknown", hour: dates[1], session: "a", tokens: .init(cached: 900)),
            .init(
                provider: .claude, model: "old", hour: dates[0].addingTimeInterval(-3600), session: "b",
                tokens: .init(input: 99)),
            .init(
                provider: .claude, model: "new", hour: now.addingTimeInterval(3600), session: "c",
                tokens: .init(input: 88)),
        ]
        let snapshot = UsageSnapshot(samples: samples, scannedAt: now, providers: [.codex, .claude])
        let report = UsageReport(snapshot: snapshot, range: .hours, calendar: calendar)
        #expect(report.total.count == 2)
        #expect(report.total.estimate == 2.5)
        #expect(report.total.unpriced == 960)
        #expect(report.total.tokens.total == 1_000_960)
        #expect(report.byProvider[.codex]?.count == 1)
        #expect(report.byProvider[.claude]?.estimate == nil)
        #expect(report.byDate[dates[1]]?.tokens.total == 960)
        #expect(report.byDate[dates[1]]?.count == 2)
        #expect(report.byModel.count == 3)
        let filtered = UsageReport(snapshot: snapshot, range: .hours, source: .claude, calendar: calendar)
        #expect(filtered.total.tokens.total == 900)
        #expect(filtered.total.estimate == nil)
        #expect(filtered.series.keys.sorted { $0.rawValue < $1.rawValue } == [.claude])
        let override = ModelRate(input: 1, cached: 0.1, output: 1)
        let custom = UsageReport(
            snapshot: snapshot, range: .hours, source: .claude,
            rates: .init(overrides: ["claude:unknown": override]), calendar: calendar)
        #expect(custom.total.estimate == 0.00009)
    }

    @Test func observationsIncludeOnlyComparableFoldersAndNeverBackfillMissingDays() throws {
        let dates = TimeRange.hours.bins(ending: now, calendar: calendar)
        var history = StorageHistory()
        history.record(["a": 20], at: dates[1])
        #expect(history.change(for: ["a"], since: dates[0]) == nil)
        history.record(["a": 22, "b": 66], at: dates[1].addingTimeInterval(100))
        history.record(["a": 21, "b": 50], at: dates[1].addingTimeInterval(200))
        #expect(history.points.count == 2)
        #expect(history.change(for: ["a"], since: dates[0])?.bytes == 1)
        #expect(history.change(for: ["a", "b"], since: dates[0]) == nil)
        history.record(["a": 44], at: dates[4])
        history.record(["a": 50, "b": 10], at: dates[6])
        #expect(history.change(for: ["a", "b"], since: dates[0])?.bytes == -11)
        #expect(history.change(for: ["a", "b"], since: dates[3]) == nil)
        let series = history.series(for: ["a", "b"], dates: dates)
        #expect(series[1] == 71 && series[4] == nil && series[6] == 60)
        #expect(series.compactMap { $0 }.count == 2)
        let file = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try history.save(to: file)
        let loaded = try StorageHistory.load(from: file)
        #expect(loaded.series(for: ["a", "b"], dates: dates) == series)
        history.record(["a": 11], at: now.addingTimeInterval(95 * 86_400))
        #expect(history.points.count == 1)
    }

    @Test func warningsAreEdgeTriggeredEvenWhenReadingsDropOut() {
        var pressure = StoragePressure()
        func update(_ free: Int64?, _ growth: Int64?) -> Bool {
            pressure.update(free: free, increase: growth, freeLimit: 10, growthLimit: 5)
        }
        #expect(!update(20, nil))
        #expect(update(8, 1))
        #expect(!update(nil, 1))
        #expect(!update(5, 2))
        #expect(update(5, 5))
        #expect(!update(16, 1))
        #expect(update(4, 1))
    }
}
