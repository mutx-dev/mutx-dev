import Foundation
import Testing

@testable import MUTXCore

@Suite(.attended) struct ReportsTests {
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
        let folder = try TestScratch.folder()
        defer { TestScratch.remove(folder) }
        let file = folder.appendingPathComponent("Storage.plist")
        try history.save(to: file)
        let loaded = try StorageHistory.load(from: file)
        #expect(loaded.series(for: ["a", "b"], dates: dates) == series)
        history.record(["a": 11], at: now.addingTimeInterval(95 * 86_400))
        #expect(history.points.count == 1)
    }

    @Test func emptyingOrRemovingAFolderCountsAsADecrease() throws {
        let home = try TestScratch.folder()
        defer { TestScratch.remove(home) }
        let manager = FileManager.default
        for (path, size) in [
            (".claude/debug/a.txt", 40_000), (".claude/projects/p/s.jsonl", 1_000), (".claude/tasks/t", 9_000),
        ] {
            let file = home.appending(path: path)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 1, count: size).write(to: file)
        }
        let locations = StorageLocation.locations(for: [.claude], home: home)
        let first = try StorageSnapshot(at: now.addingTimeInterval(-7_200), locations: locations, disk: home)
        var history = StorageHistory()
        history.record(first.sizes, at: first.date)
        try manager.removeItem(at: home.appending(path: ".claude/debug/a.txt"))
        try manager.removeItem(at: home.appending(path: ".claude/tasks"))
        try Data(repeating: 1, count: 5_000).write(to: home.appending(path: ".claude/projects/p/s.jsonl"))
        let second = try StorageSnapshot(at: now, locations: locations, disk: home)
        history.record(second.sizes, at: second.date)
        #expect(second.rows.map(\.id) == ["claude.projects"])
        let visible = history.change(for: Set(second.rows.map(\.id)), since: first.date)
        let all = try #require(history.change(for: second.comparable(.claude), since: first.date))
        #expect((visible?.bytes ?? 0) > 0)
        #expect(all.bytes < 0)
        #expect(second.comparable(.claude).isSuperset(of: ["claude.debug", "claude.tasks", "claude.projects"]))
        #expect(second.comparable(.codex).isEmpty)
    }

    @Test func storageStreamsRowsThenRestoresTheLastScan() throws {
        let home = try TestScratch.folder()
        defer { TestScratch.remove(home) }
        let manager = FileManager.default
        for (path, size) in [(".claude/debug/a.txt", 40_000), (".claude/projects/p/s.jsonl", 1_000)] {
            let file = home.appending(path: path)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 1, count: size).write(to: file)
        }
        let locations = StorageLocation.locations(for: [.claude], home: home)
        var streamed = [StorageRow]()
        var details = 0
        let scan = try StorageSnapshot(
            at: now, locations: locations, disk: home, detail: { _ in details += 1 },
            completed: { streamed.append($0) })
        #expect(Set(streamed.map(\.id)) == Set(locations.map(\.id)))
        #expect(details > 0)
        #expect(!scan.updating && scan.pending.isEmpty)

        let first = try #require(streamed.first { $0.id == "claude.debug" })
        let partial = StorageSnapshot.progress([first], over: nil, locations: locations, date: now)
        #expect(partial.updating && partial.isPending(.claude))
        #expect(partial.rows.map(\.id) == ["claude.debug"])
        #expect(partial.pending == Set(locations.map(\.id)).subtracting(["claude.debug"]))

        let file = home.appending(path: "StorageSummary.plist")
        try StoredStorage(scan).save(to: file)
        let restored = try #require(StoredStorage.load(from: file)?.snapshot(locations: locations))
        #expect(restored.restored && restored.updating)
        #expect(restored.rows.map(\.id) == scan.rows.map(\.id))
        #expect(restored.rows.map(\.bytes) == scan.rows.map(\.bytes))
        #expect(restored.sizes == scan.sizes)
        #expect(restored.date == scan.date && restored.available == scan.available)
        // A location no longer selected is left out.
        let fewer = locations.filter { $0.id != "claude.debug" }
        #expect(
            StoredStorage.load(from: file)?.snapshot(locations: fewer)?.rows.map(\.id) == ["claude.projects"])

        // New rows replace restored ones as they arrive; the rest keep the last scan's numbers.
        try Data(repeating: 1, count: 90_000).write(to: home.appending(path: ".claude/projects/p/s.jsonl"))
        let next = try StorageSnapshot(at: now.addingTimeInterval(60), locations: locations, disk: home)
        let projects = try #require(next.rows.first { $0.id == "claude.projects" })
        let mixed = StorageSnapshot.progress([projects], over: restored, locations: locations, date: now)
        #expect(!mixed.restored && mixed.updating && !mixed.pending.contains("claude.projects"))
        #expect(mixed.rows.map(\.id) == ["claude.projects", "claude.debug"])
        #expect(mixed.sizes["claude.projects"] == projects.bytes)
        #expect(mixed.sizes["claude.debug"] == scan.sizes["claude.debug"])
        #expect(mixed.date == restored.date)
    }

    @Test func aFolderMovedAsideBehindALinkIsMeasuredAtItsSibling() throws {
        let home = try TestScratch.folder()
        defer { TestScratch.remove(home) }
        let manager = FileManager.default
        let support = home.appending(path: "Library/Application Support/Claude")
        try manager.createDirectory(
            at: support.appending(path: "Cache.noindex"), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 5_000).write(to: support.appending(path: "Cache.noindex/blob"))
        try manager.createSymbolicLink(
            atPath: support.appending(path: "Cache").path, withDestinationPath: "Cache.noindex")
        let outside = home.appending(path: "outside")
        try manager.createDirectory(at: outside, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: support.appending(path: "GPUCache"), withDestinationURL: outside)
        let locations = StorageLocation.locations(for: [.claude], home: home)
        let urls = Dictionary(uniqueKeysWithValues: locations.map { ($0.id, $0.root.url) })
        #expect(urls["claude.desktop.Cache"]?.lastPathComponent == "Cache.noindex")
        #expect(urls["claude.desktop.GPUCache"]?.lastPathComponent == "GPUCache")
        let snapshot = try StorageSnapshot(at: now, locations: locations, disk: home)
        let rows = Dictionary(uniqueKeysWithValues: snapshot.rows.map { ($0.id, $0) })
        #expect(rows["claude.desktop.Cache"]?.summary.isComplete == true)
        #expect(rows["claude.desktop.Cache"]?.summary.fileCount == 1)
        #expect(rows["claude.desktop.GPUCache"]?.summary.isComplete == false)
    }

    @Test func hourlyBucketsFillBinsInHalfHourTimeZones() throws {
        var india = calendar
        india.timeZone = try #require(TimeZone(identifier: "Asia/Kolkata"))
        let folder = try TestScratch.folder()
        defer { TestScratch.remove(folder) }
        let modified = [
            now.addingTimeInterval(-600), now.addingTimeInterval(-3 * 3_600 - 600),
            now.addingTimeInterval(-40 * 3_600),
        ]
        for (index, date) in modified.enumerated() {
            let file = folder.appending(path: "\(index)")
            try Data(repeating: 1, count: 100).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        let root = InventoryRoot(id: "r", url: StorageLocation.physical(folder))
        let summary = try #require(Inventory.scan([root]).first)
        let bins = TimeRange.hours.bins(ending: now, calendar: india)
        #expect(
            bins.allSatisfy {
                india.component(.minute, from: $0) == 0 && calendar.component(.minute, from: $0) == 30
            })
        let values = summary.modified(in: bins, through: now)
        #expect(values.filter { $0 > 0 }.count == 2)
        #expect(values.reduce(0, +) == summary.bytes * 2 / 3)
        #expect(values[bins.count - 2] > 0 && values[bins.count - 5] > 0)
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
