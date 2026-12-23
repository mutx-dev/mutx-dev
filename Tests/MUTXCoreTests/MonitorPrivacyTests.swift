import Foundation
import Testing
@testable import MUTX
@testable import MUTXCore

@MainActor
@Suite(.attended) struct MonitorPrivacyTests {
    private func withMonitor(
        _ options: MonitorOptions,
        readBollard: @escaping @Sendable () async throws -> BollardActivity = {
            throw Failure("Bollard should be off.")
        },
        check: @MainActor (Monitor, URL) async throws -> Void
    ) async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let home = scratch.url.appending(path: "home")
        let temporary = scratch.url.appending(path: "temp")
        let shared = scratch.url.appending(path: "shared")
        let sessions = home.appending(path: ".codex/sessions")
        let safari = home.appending(path: "Library/Safari")
        for folder in [sessions, safari, temporary, shared] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        // Keep the Full Disk Access probe and the usage reader entirely inside the fixture.
        try Data().write(to: safari.appending(path: "Bookmarks.plist"))
        let log = """
            {"timestamp":"\(Date.now.addingTimeInterval(-60).ISO8601Format())","type":"event_msg",\
            "payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":11,"output_tokens":3}}}}
            """
        try Data((log + "\n").utf8).write(to: sessions.appending(path: "test.jsonl"))
        let suite = "mutx-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let monitor = Monitor(
            defaults: defaults, home: home, historyFile: home.appending(path: "Storage.plist"),
            temporary: temporary, shared: shared, readBollard: readBollard)
        defer { monitor.stop() }
        monitor.configure(options)

        try await check(monitor, home)
    }

    @Test func theUsageRefreshButtonNeverStartsAStorageWalk() async throws {
        let options = MonitorOptions(groups: [.captures], usage: true, minutes: 0)
        try await withMonitor(options) { monitor, home in
            monitor.attend(true, deferringStorage: true)
            await monitor.settled()
            let session = home.appending(path: ".codex/sessions/test.jsonl")
            let updated = try String(contentsOf: session, encoding: .utf8)
                .replacingOccurrences(of: #""input_tokens":11"#, with: #""input_tokens":311"#)
            try Data(updated.utf8).write(to: session)
            monitor.refreshUsage()
            #expect(monitor.readingUsage && !monitor.active)
            await monitor.settled()
            #expect(monitor.usage?.samples.map(\.tokens.total) == [314])
            #expect(monitor.scanned == nil && monitor.storage == nil)
            #expect(!FileManager.default.fileExists(atPath: home.appending(path: "Storage.plist").path))
        }
    }

    @Test func menuDoesNotForceStorageWhileCleanupIsVisible() async throws {
        try await withMonitor(MonitorOptions(groups: [.captures], minutes: 0)) { monitor, _ in
            monitor.attend(true, deferringStorage: true)
            monitor.attend(false, deferringStorage: true)
            monitor.refreshIfDue(automatically: true)
            monitor.refreshUsage()
            await monitor.settled()
            #expect(monitor.scanned == nil && monitor.storage == nil && monitor.usage == nil)
        }
    }

    @Test func cleanupDelaysOnlyStorageAndResumesWithoutRereadingUsage() async throws {
        let options = MonitorOptions(groups: [.captures], usage: true, minutes: 0)
        try await withMonitor(options) { monitor, home in
            monitor.attend(true, deferringStorage: true)
            #expect(monitor.readingUsage && !monitor.active && monitor.progress == nil)
            await monitor.settled()
            let usage = try #require(monitor.usage)
            #expect(usage.samples.map(\.tokens.total) == [14])
            monitor.attend(true, deferringStorage: true)
            #expect(!monitor.readingUsage && monitor.scanned == nil && monitor.storage == nil)
            #expect(!FileManager.default.fileExists(atPath: home.appending(path: "Storage.plist").path))

            monitor.deferStorage(false)
            #expect(monitor.active && monitor.scanned != nil && !monitor.readingUsage)
            await monitor.settled()
            #expect(monitor.usage?.scannedAt == usage.scannedAt)
            #expect(monitor.storage?.pending.isEmpty == true)
            monitor.deferStorage(false)
            monitor.attend(true)
            #expect(!monitor.active)
        }
    }

    @Test func manualRefreshPicksUpNewUsageWhileStorageIsDeferred() async throws {
        let options = MonitorOptions(groups: [.captures], usage: true, minutes: 0)
        try await withMonitor(options) { monitor, home in
            monitor.attend(true, deferringStorage: true)
            await monitor.settled()
            #expect(monitor.usage?.samples.map(\.tokens.total) == [14])
            let session = home.appending(path: ".codex/sessions/test.jsonl")
            let updated = try String(contentsOf: session, encoding: .utf8)
                .replacingOccurrences(of: #""input_tokens":11"#, with: #""input_tokens":111"#)
            try Data(updated.utf8).write(to: session)
            monitor.refresh()
            #expect(monitor.readingUsage && monitor.active)
            await monitor.settled()
            #expect(monitor.usage?.samples.map(\.tokens.total) == [114])
        }
    }

    @Test func deferredStorageKeepsEarlierNumbersAndWaitsForAttention() async throws {
        try await withMonitor(MonitorOptions(groups: [.captures], minutes: 0)) { monitor, _ in
            monitor.refresh()
            await monitor.settled()
            let previous = try #require(monitor.storage)
            monitor.stop()
            monitor.start()
            monitor.attend(true, deferringStorage: true)
            #expect(monitor.storage?.date == previous.date && monitor.scanned == nil)
            monitor.attend(false)
            monitor.deferStorage(false)
            #expect(!monitor.active && monitor.scanned == nil)
            monitor.attend(true)
            #expect(monitor.active && monitor.storage?.date == previous.date)
            await monitor.settled()
            #expect(monitor.storage?.pending.isEmpty == true && monitor.scanned != nil)
        }
    }

    @Test(arguments: [false, true])
    func explicitStorageRequestsBypassCleanup(menu: Bool) async throws {
        try await withMonitor(MonitorOptions(groups: [.captures], minutes: 0)) { monitor, _ in
            monitor.attend(true, deferringStorage: true)
            #expect(!monitor.active && monitor.scanned == nil)
            if menu {
                monitor.attend(false, deferringStorage: true)
                monitor.refreshIfDue()
            } else {
                monitor.refresh()
            }
            #expect(monitor.active && monitor.scanned != nil)
            await monitor.settled()
            #expect(monitor.storage?.pending.isEmpty == true && monitor.usage == nil)
        }
    }

    @Test func enablingAlertsReleasesDeferredStorageInTheBackground() async throws {
        let options = MonitorOptions(groups: [.captures], minutes: 0, freeGB: 0)
        try await withMonitor(options) { monitor, _ in
            monitor.attend(true, deferringStorage: true)
            monitor.attend(false, deferringStorage: true)
            #expect(!monitor.active)
            var alerting = options
            alerting.alerts = true
            monitor.configure(alerting)
            #expect(monitor.active && monitor.scanned != nil)
            await monitor.settled()
            #expect(monitor.storage?.pending.isEmpty == true)
        }
    }

    @Test func forgettingDuringDeferralDiscardsThePendingMeasurement() async throws {
        let options = MonitorOptions(groups: [.captures], usage: true, minutes: 0)
        try await withMonitor(options) { monitor, home in
            monitor.attend(true, deferringStorage: true)
            try await monitor.forget()
            monitor.deferStorage(false)
            await monitor.settled()
            #expect(monitor.storage == nil && monitor.usage == nil && monitor.scanned == nil)
            #expect(!FileManager.default.fileExists(atPath: UsageReader.defaultCache(home: home).path))
            monitor.configure(options)
            #expect(monitor.active && monitor.readingUsage)
            await monitor.settled()
            #expect(monitor.usage?.samples.map(\.tokens.total) == [14])
        }
    }

    @Test func disablingUsageCancelsItsReadButFinishesTheStorageScan() async throws {
        let options = MonitorOptions(groups: [.captures], usage: true, minutes: 0)
        try await withMonitor(options) { monitor, home in
            let cache = UsageReader.defaultCache(home: home)
            let first = try await UsageReader(home: home).read()
            #expect(first.samples.map(\.tokens.total) == [14])
            #expect(FileManager.default.fileExists(atPath: cache.path))
            monitor.usageFilter = .codex
            monitor.refresh()
            #expect(monitor.readingUsage)
            var disabled = options
            disabled.usage = false
            monitor.configure(disabled)
            #expect(!monitor.readingUsage && monitor.active)
            await monitor.settled()
            #expect(monitor.usage == nil && monitor.usageFilter == nil)
            #expect(!FileManager.default.fileExists(atPath: cache.path))
            #expect(monitor.storage?.pending.isEmpty == true)
            #expect(monitor.warnings.isEmpty)

            // Re-enabling while hidden must allow a first scan on return even with manual scheduling.
            monitor.configure(options)
            monitor.attend(true)
            await monitor.settled()
            #expect(monitor.usage?.samples == first.samples)
            #expect(monitor.usage?.isLoading == false && !monitor.readingUsage)
            #expect(FileManager.default.fileExists(atPath: cache.path))
        }
    }

    @Test func clearingHistoryDuringAReadRemovesTheConfiguredHomesCache() async throws {
        let options = MonitorOptions(groups: [.captures], usage: true, minutes: 0)
        try await withMonitor(options) { monitor, home in
            monitor.refresh()
            await monitor.settled()
            let cache = UsageReader.defaultCache(home: home)
            #expect(FileManager.default.fileExists(atPath: cache.path))
            #expect(monitor.usage?.samples.map(\.tokens.total) == [14])
            monitor.refresh()
            try await monitor.forget()
            await monitor.settled()
            #expect(monitor.options == nil && monitor.usage == nil && monitor.storage == nil)
            #expect(monitor.progress == nil && !monitor.readingUsage && !monitor.active)
            #expect(!FileManager.default.fileExists(atPath: cache.path))
            #expect(!FileManager.default.fileExists(atPath: home.appending(path: "Storage.plist").path))
        }
    }

    @Test func usageWithoutStorageDoesNotOpenTheDiskIndex() async throws {
        try await withMonitor(MonitorOptions(groups: [], usage: true, minutes: 0)) { monitor, home in
            monitor.attend(true, deferringStorage: true)
            #expect(monitor.scanned != nil && monitor.readingUsage)
            await monitor.settled()
            #expect(monitor.usage?.samples.map(\.tokens.total) == [14])
            let files = try FileManager.default.contentsOfDirectory(atPath: home.path)
            #expect(!files.contains { $0.hasPrefix("disk-index-") })
        }
    }

    @Test(arguments: [false, true])
    func disconnectingBollardDiscardsItsPendingResult(failure: Bool) async throws {
        let options = MonitorOptions(groups: [.captures], minutes: 0, bollard: true)
        let probe = BollardProbe()
        try await withMonitor(options, readBollard: { try await probe.read(failure: failure) }) { monitor, _ in
            probe.monitor = monitor
            monitor.refresh()
            await monitor.settled()
            #expect(probe.calls == 1)
            #expect(monitor.options?.bollard == false)
            #expect(monitor.activity == nil && monitor.bollardError == nil)
            #expect(monitor.storage?.pending.isEmpty == true)
        }
    }

    @Test func disconnectingBollardBeforeMeasurementFinishesSkipsTheRequest() async throws {
        let options = MonitorOptions(groups: [.captures], minutes: 0, bollard: true)
        let probe = BollardProbe()
        try await withMonitor(options, readBollard: { try await probe.read(failure: false) }) { monitor, _ in
            monitor.refresh()
            var disabled = options
            disabled.bollard = false
            monitor.configure(disabled)
            await monitor.settled()
            #expect(probe.calls == 0)
            #expect(monitor.activity == nil && monitor.bollardError == nil)
            #expect(monitor.storage?.pending.isEmpty == true)
        }
    }
}

@MainActor
private final class BollardProbe {
    weak var monitor: Monitor?
    private(set) var calls = 0

    func read(failure: Bool) throws -> BollardActivity {
        calls += 1
        if let monitor, var options = monitor.options {
            options.bollard = false
            monitor.configure(options)
        }
        if failure { throw Failure("Bollard disconnected.") }
        return try BollardActivity(data: Data(#"[{"directory":"/private/tmp/project"}]"#.utf8))
    }
}
