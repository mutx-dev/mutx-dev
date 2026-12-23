import Foundation
import Testing
@testable import MUTX
@testable import MUTXCore

@Suite(.attended) struct StorageRefreshTests {
    @Test func cachedRowsAreBatchedAndProgressFlushesTheLastBurst() throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let locations = StorageLocation.locations(for: [.builds], home: scratch.url)
        var rows = [StorageRow]()
        let complete = try StorageSnapshot(
            at: .now, locations: locations, disk: scratch.url, completed: { rows.append($0) })
        try #require(rows.count >= 4)
        let start = ContinuousClock.now
        var updates = StorageUpdates(locations: locations, earlier: nil)

        let first = updates.partial(adding: rows[0], now: start)
        #expect(first?.pending == Set(rows.dropFirst().map(\.id)))
        for row in rows.dropFirst().dropLast() {
            let burst = updates.partial(adding: row, now: start.advanced(by: .milliseconds(99)))
            #expect(burst == nil)
        }
        let flushed = updates.partial(now: start.advanced(by: .milliseconds(100)))
        #expect(flushed?.pending == [rows[rows.count - 1].id])
        let unchanged = updates.partial(now: start.advanced(by: .milliseconds(200)))
        #expect(unchanged == nil)
        let last = updates.partial(adding: rows[rows.count - 1], now: start.advanced(by: .milliseconds(201)))
        #expect(last == nil && complete.pending.isEmpty)
    }

    @MainActor @Test func stoppingARefreshKeepsTheLastCompleteScan() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let suite = "mutx-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let home = scratch.url
        let safari = home.appending(path: "Library/Safari")
        try FileManager.default.createDirectory(at: safari, withIntermediateDirectories: true)
        try Data().write(to: safari.appending(path: "Bookmarks.plist"))
        let monitor = Monitor(
            defaults: defaults, home: home, historyFile: home.appending(path: "Storage.plist"),
            temporary: home.appending(path: "temporary"), shared: home.appending(path: "shared"))
        monitor.configure(MonitorOptions(groups: [.builds], minutes: 0))
        monitor.refresh()
        await monitor.settled()
        let complete = try #require(monitor.storage)
        #expect(complete.pending.isEmpty && !complete.sizes.isEmpty)

        monitor.refresh()
        #expect(monitor.active && monitor.progress != nil)
        monitor.stop()
        await monitor.settled()
        #expect(!monitor.active && monitor.progress == nil)
        #expect(monitor.storage?.date == complete.date && monitor.storage?.sizes == complete.sizes)
    }
}
