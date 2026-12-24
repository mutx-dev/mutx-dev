import Foundation
import MUTXCore
import Observation
import UserNotifications
import os

struct MonitorOptions: Codable, Equatable, Sendable {
    var groups: Set<StorageGroup> = [.codex, .claude, .captures, .temporary, .builds]
    var folders: [URL] = []
    var usage = false
    var menuBar = true
    var minutes = 30
    var bollard = false
    var alerts = false
    var freeGB = 20
    var growthGB = 5

    var canScan: Bool { !groups.isEmpty || !folders.isEmpty || usage }
    var selected: Set<StorageGroup> { folders.isEmpty ? groups : groups.union([.folders]) }
}

/// Progress of the scan in flight, for the storage header.
struct StorageProgress: Equatable, Sendable {
    var finished = 0
    var total = 0
    /// The location being measured and what it holds so far.
    var name: String?
    var bytes: Int64 = 0
    var entries = 0
}

/// Index hits arrive in bursts. Build partial reports on the worker, using the walk's own progress
/// callbacks to flush any waiting rows while a slower folder is being measured.
struct StorageUpdates {
    let locations: [StorageLocation]
    let earlier: StorageSnapshot?
    private var fresh = [StorageRow]()
    private var published = 0
    private var nextUpdate: ContinuousClock.Instant?

    init(locations: [StorageLocation], earlier: StorageSnapshot?) {
        self.locations = locations
        self.earlier = earlier
    }

    mutating func partial(adding row: StorageRow? = nil, now: ContinuousClock.Instant = .now)
        -> StorageSnapshot?
    {
        if let row { fresh.append(row) }
        // The worker returns the complete snapshot with its volume sizes and history separately.
        guard fresh.count > published, fresh.count < locations.count else { return nil }
        if let nextUpdate, now < nextUpdate { return nil }
        published = fresh.count
        nextUpdate = now.advanced(by: .milliseconds(100))
        return .progress(fresh, over: earlier, locations: locations, date: .now)
    }
}

private enum StorageEvent: Sendable {
    case snapshot(StorageSnapshot)
    case progress(String, InventoryProgress)
}

private actor StorageWorker {
    let home: URL
    let historyFile: URL
    let summaryFile: URL
    let temporary: URL
    let shared: URL

    init(home: URL, historyFile: URL, summaryFile: URL, temporary: URL, shared: URL) {
        self.home = home
        self.historyFile = historyFile
        self.summaryFile = summaryFile
        self.temporary = temporary
        self.shared = shared
    }

    nonisolated func locations(_ options: MonitorOptions) -> [StorageLocation] {
        StorageLocation.locations(
            for: options.selected, folders: options.folders, home: home, temporary: temporary, shared: shared)
    }

    /// The last complete scan of the locations `options` selects, shown until a new scan replaces it.
    nonisolated func restore(_ options: MonitorOptions) -> StorageSnapshot? {
        StoredStorage.load(from: summaryFile)?.snapshot(locations: locations(options))
    }

    /// Storage locations are all in home and the temporary folders, so this index leaves out the rest of the volume
    /// that Coverage measures, and doesn't replay its churn. Surveys use the same one.
    nonisolated var indexScope: DiskIndexScope {
        DiskIndexScope(
            home: home, temporary: temporary, shared: shared,
            fullDiskAccess: CoverageReport.hasFullDiskAccess(home: home), system: [])
    }

    nonisolated var indexFolder: URL { DiskIndex.directory(default: summaryFile.deletingLastPathComponent()) }

    /// Reuse existing indexes. A cold scan only walks selected locations, then makes the index in the background, so
    /// the alert's next checks read only what changed instead of every location again.
    func measure(
        _ locations: [StorageLocation], over earlier: StorageSnapshot?, clear: Bool,
        events: @escaping @Sendable (StorageEvent) -> Void
    ) async throws -> (snapshot: StorageSnapshot, history: StorageHistory, issue: String?) {
        let names = Dictionary(uniqueKeysWithValues: locations.map { ($0.id, $0.name) })
        let updates = OSAllocatedUnfairLock(
            initialState: StorageUpdates(locations: locations, earlier: earlier))
        func completed(_ row: StorageRow) {
            if let snapshot = updates.withLock({ $0.partial(adding: row) }) { events(.snapshot(snapshot)) }
        }
        func detail(_ progress: InventoryProgress) {
            if let snapshot = updates.withLock({ $0.partial() }) { events(.snapshot(snapshot)) }
            events(.progress(names[progress.root] ?? "Storage", progress))
        }
        let index =
            locations.isEmpty ? nil : try? await DiskIndex.open(indexScope, in: indexFolder, rebuild: false)?.0
        try Task.checkCancellation()
        let scan =
            try index.map {
                try StorageSnapshot(
                    at: Date(), locations: locations, index: $0, disk: home, detail: detail,
                    completed: completed)
            }
            ?? StorageSnapshot(
                at: Date(), locations: locations, disk: home, detail: detail, completed: completed)
        try Task.checkCancellation()
        if index == nil, !locations.isEmpty { buildIndex() }
        var history = StorageHistory()
        do {
            if !clear { history = try StorageHistory.load(from: historyFile) }
            history.record(scan.sizes, at: scan.date)
            try Task.checkCancellation()
            try history.save(to: historyFile)
            try StoredStorage(scan).save(to: summaryFile)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return (scan, history, "Couldn’t update disk history. \(error.localizedDescription)")
        }
        return (scan, history, nil)
    }

    private var building = false

    private func buildIndex() {
        guard !building else { return }
        building = true
        let (scope, folder) = (indexScope, indexFolder)
        Task.detached(priority: .unattended) {
            // Walking home takes hundreds of megabytes that malloc keeps. In a process of its own they all go back.
            if let program = Bundle.main.executableURL, TidyJournal.identifier.hasPrefix("dev.mutx.desktop"),
                Bundle.main.bundleIdentifier != nil, scope == .storage(fullDiskAccess: scope.fullDiskAccess)
            {
                await Self.run(program, ["--index", "--home", "--json"])
            } else {
                _ = try? await DiskIndex.open(scope, in: folder)
            }
            await relieveMemory()
            await self.built()
        }
    }

    private func built() { building = false }

    private static func run(_ program: URL, _ arguments: [String]) async {
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        process.qualityOfService = .utility
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        await withCheckedContinuation { done in
            process.terminationHandler = { _ in done.resume() }
            do { try process.run() } catch {
                process.terminationHandler = nil
                done.resume()
            }
        }
    }

    func clear() throws {
        for file in [historyFile, summaryFile] where FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
    }

    func available() -> Int64? {
        let info = try? home.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return info?.volumeAvailableCapacity.map(Int64.init)
    }
}

@Observable @MainActor
final class Monitor {
    private let defaults: UserDefaults
    private let home: URL
    private let worker: StorageWorker
    private let readBollard: @Sendable () async throws -> BollardActivity
    private var reader: UsageReader?
    @ObservationIgnored private var scan: Task<Void, Never>?
    /// Usage is read beside the storage scan, not after it, so the Usage page never waits on disk measurement.
    @ObservationIgnored private var usageScan: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var attended = false
    @ObservationIgnored private var storageDeferred = false
    @ObservationIgnored private var waitingForStorage = false
    /// When the last storage scan began.
    @ObservationIgnored private(set) var scanned: Date?
    private var ticket = 0
    private var started = false
    private var pressure = StoragePressure()
    private var clearBeforeScan = false
    private(set) var options: MonitorOptions?
    /// Dropping the partial report on cancellation or failure reveals the previous complete scan.
    private var completedStorage: StorageSnapshot?
    private var partialStorage: StorageSnapshot?
    var storage: StorageSnapshot? { partialStorage ?? completedStorage }
    private(set) var progress: StorageProgress?
    private(set) var history = StorageHistory()
    private(set) var usage: UsageSnapshot?
    private(set) var readingUsage = false
    private(set) var rates: [String: ModelRate]
    private(set) var activity: BollardActivity?
    private(set) var bollardError: String?
    private var stage: String?
    var phase: String? { progress?.name.map { "Measuring \($0)" } ?? stage }
    private(set) var warnings: [String] = []
    private(set) var freeBytes: Int64?
    private(set) var moving = false
    private(set) var receipts: [TrashReceipt] = []
    var notice: String?
    var range = TimeRange.month
    var storageFilter: StorageGroup?
    var usageFilter: AgentProvider?
    var menuBarEnabled: Bool { options?.menuBar == true }
    var active: Bool { stage != nil || moving }

    init(
        defaults: UserDefaults = .standard, home: URL = FileManager.default.homeDirectoryForCurrentUser,
        historyFile: URL? = nil, temporary: URL = FileManager.default.temporaryDirectory,
        shared: URL = URL(filePath: "/private/tmp"),
        readBollard: @escaping @Sendable () async throws -> BollardActivity = BollardActivity.read
    ) {
        self.defaults = defaults
        self.home = home
        self.readBollard = readBollard
        let identifier = TidyJournal.identifier
        let file =
            historyFile
            ?? home.appendingPathComponent("Library/Application Support/\(identifier)/Storage.plist")
        worker = StorageWorker(
            home: home, historyFile: file,
            summaryFile: file.deletingLastPathComponent().appending(path: "StorageSummary.plist"),
            temporary: temporary, shared: shared)
        options = defaults.data(forKey: "monitor.options").flatMap {
            try? JSONDecoder().decode(MonitorOptions.self, from: $0)
        }
        rates =
            defaults.data(forKey: "monitor.rates").flatMap {
                try? JSONDecoder().decode([String: ModelRate].self, from: $0)
            } ?? [:]
        // A small file; reading it here lets the first frame show the last numbers instead of a spinner.
        if let options { completedStorage = worker.restore(options) }
    }

    func start() {
        guard !started else { return }
        started = true
        schedule()
        if attended || options?.alerts == true { refresh(automatically: true) }
    }

    /// Whether someone can see MUTX. Growth alerts need scans regardless; otherwise a scan waits for someone.
    func attend(_ present: Bool, deferringStorage: Bool = false) {
        attended = present
        storageDeferred = deferringStorage
        if present { refreshIfDue(automatically: true) }
    }

    /// Delay directory scans until Storage is visible, unless the user enabled growth alerts.
    func deferStorage(_ deferred: Bool) {
        storageDeferred = deferred
        if !deferred, attended, waitingForStorage { refresh(automatically: true) }
    }

    /// Explicit refreshes may request storage even if the main window is in the background.
    func refreshIfDue(automatically: Bool = false) {
        guard started, let options, !active else { return }
        if Schedule.due(since: scanned, minutes: options.minutes, now: .now) {
            refresh(automatically: automatically)
        }
    }

    func stop() {
        ticket += 1
        scan?.cancel()
        usageScan?.cancel()
        readingUsage = false
        timer?.cancel()
        stage = nil
        scanned = nil
        waitingForStorage = false
        endProgress()
        started = false
    }

    func configure(_ next: MonitorOptions) {
        guard next.canScan, !moving else { return }
        if let options, options.selected != next.selected || options.folders != next.folders {
            completedStorage = worker.restore(next)
            history = StorageHistory()
            storageFilter = nil
            clearBeforeScan = true
        }
        if !next.usage, options?.usage == true { clearUsage() }
        if !next.bollard { activity = nil; bollardError = nil }
        if next.alerts != options?.alerts || next.freeGB != options?.freeGB
            || next.growthGB != options?.growthGB
        {
            pressure = StoragePressure()
        }
        let rescan =
            options == nil || clearBeforeScan || (next.usage && options?.usage != true)
            || (next.bollard && options?.bollard != true)
        options = next
        defaults.set(try? JSONEncoder().encode(next), forKey: "monitor.options")
        // Settings that don't change what is measured shouldn't throw away a scan in progress.
        if rescan || !started {
            stop()
            start()
        } else {
            schedule()
            if next.alerts, waitingForStorage { refresh(automatically: true) }
        }
    }

    func setMenuBar(_ enabled: Bool) {
        // The menu bar extra writes back its current state; an unchanged write would re-render every scene.
        guard var current = options, current.menuBar != enabled else { return }
        current.menuBar = enabled
        options = current
        defaults.set(try? JSONEncoder().encode(current), forKey: "monitor.options")
    }

    func setRate(_ rate: ModelRate?, for model: UsageModel) {
        guard rate?.isValid != false else { return }
        rates[model.id] = rate
        defaults.set(try? JSONEncoder().encode(rates), forKey: "monitor.rates")
    }

    func forget() async throws {
        guard !moving else { throw Failure("Wait for the move to finish.") }
        stop()
        options = nil
        defaults.removeObject(forKey: "monitor.options")
        clearUsage()
        completedStorage = nil
        storageFilter = nil
        activity = nil
        bollardError = nil
        freeBytes = nil
        warnings = []
        history = StorageHistory()
        clearBeforeScan = false
        pressure = StoragePressure()
        rates = [:]
        defaults.removeObject(forKey: "monitor.rates")
        try await worker.clear()
    }

    func refresh(automatically: Bool = false) {
        guard let options, !active else { return }
        // A deferred measurement and its usage read share one ticket. A manual refresh after the
        // read finished should still pick up new tokens.
        if waitingForStorage, automatically, options.usage,
            Schedule.due(since: usage?.scannedAt, minutes: options.minutes, now: .now)
        {
            refreshUsage()
        }
        if !waitingForStorage || (!automatically && !readingUsage) {
            ticket += 1
            warnings = []
            if freeBytes == nil { freeBytes = storage?.available }
            if options.usage { readUsage(ticket: ticket) }
        }
        waitingForStorage = automatically && storageDeferred && !options.alerts && !options.selected.isEmpty
        guard !waitingForStorage else { return }
        let id = ticket
        scanned = .now
        stage = "Measuring storage"
        let locations = worker.locations(options)
        let earlier = completedStorage
        progress = StorageProgress(total: locations.count)
        scan = Task(priority: .utility) {
            defer {
                if id == ticket {
                    stage = nil
                    endProgress()
                }
                relieveMemory()
            }
            if freeBytes == nil {
                let free = await worker.available()
                if id == ticket, freeBytes == nil { freeBytes = free }
            }
            do {
                let (snapshot, log, issue) = try await worker.measure(
                    locations, over: earlier, clear: clearBeforeScan
                ) { event in
                    DispatchQueue.main.async { self.receive(event, ticket: id) }
                }
                try Task.checkCancellation()
                guard id == ticket else { return }
                clearBeforeScan = false
                completedStorage = snapshot
                endProgress()
                freeBytes = snapshot.available
                history = log
                if let issue { warnings.append(issue) }
                if options.alerts { await checkPressure() }
                try Task.checkCancellation()
                if self.options?.bollard == true {
                    stage = "Checking active folders"
                    do {
                        let current = try await readBollard()
                        guard id == ticket, self.options?.bollard == true else { return }
                        activity = current
                        bollardError = nil
                    } catch {
                        guard id == ticket, self.options?.bollard == true else { return }
                        activity = nil
                        bollardError = error.localizedDescription
                    }
                }
            } catch {
                if !Task.isCancelled, id == ticket { warnings.append(error.localizedDescription) }
            }
        }
    }

    func refreshUsage() {
        guard started, options?.usage == true, !readingUsage else { return }
        readUsage(ticket: ticket)
    }

    private func clearUsage() {
        usageScan?.cancel()
        readingUsage = false
        reader = nil
        usage = nil
        usageFilter = nil
        UsageReader.forget(cache: UsageReader.defaultCache(home: home))
    }

    /// Shows the persisted totals at once, streams partial totals only when there are none, then the full read.
    private func readUsage(ticket id: Int) {
        let source = reader ?? UsageReader(home: home)
        reader = source
        usageScan?.cancel()
        readingUsage = true
        usageScan = Task(priority: .utility) {
            defer {
                if id == ticket, reader === source { readingUsage = false }
            }
            guard !Task.isCancelled else { return }
            if usage == nil, let stored = await source.cached() {
                guard id == ticket, reader === source else { return }
                usage = stored
            }
            do {
                let progress: (@Sendable (UsageSnapshot) -> Void)?
                if usage == nil {
                    progress = { partial in
                        Task { @MainActor in
                            guard id == self.ticket, self.reader === source, self.readingUsage else { return }
                            self.usage = partial
                        }
                    }
                } else {
                    progress = nil
                }
                let snapshot = try await source.read(progress: progress)
                try Task.checkCancellation()
                guard id == ticket, reader === source else { return }
                usage = snapshot
            } catch {
                if !Task.isCancelled, id == ticket { warnings.append(error.localizedDescription) }
            }
        }
    }

    func settled() async {
        await scan?.value
        await usageScan?.value
    }

    private func endProgress() {
        if progress != nil { progress = nil }
        if partialStorage != nil { partialStorage = nil }
    }

    private func receive(_ event: StorageEvent, ticket id: Int) {
        guard ticket == id, progress != nil else { return }
        switch event {
        case .snapshot(let snapshot):
            partialStorage = snapshot
        case .progress(let name, let detail):
            progress = StorageProgress(
                finished: detail.finished, total: detail.total, name: name, bytes: detail.bytes,
                entries: detail.entries)
        }
    }

    private func schedule() {
        timer?.cancel()
        guard let options, options.minutes > 0 else { return }
        timer = Task(priority: .background) { [weak self] in
            let delay = options.alerts ? 60 : max(5, options.minutes) * 60
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(delay), tolerance: .seconds(5)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                if Schedule.due(since: self.scanned, minutes: options.minutes, now: .now) {
                    if !self.active, self.attended || options.alerts { self.refresh(automatically: true) }
                } else if options.alerts {
                    let free = await self.worker.available()
                    guard !Task.isCancelled else { return }
                    self.freeBytes = free
                    await self.checkPressure()
                }
            }
        }
    }

    private func checkPressure() async {
        guard let options, options.alerts, let storage, !Task.isCancelled else { return }
        let growth = history.change(for: Set(storage.sizes.keys), since: Date().addingTimeInterval(-86_400))
        guard
            pressure.update(
                free: freeBytes, increase: growth?.bytes,
                freeLimit: Int64(options.freeGB) * 1_000_000_000,
                growthLimit: Int64(options.growthGB) * 1_000_000_000)
        else { return }
        let content = UNMutableNotificationContent()
        content.title = pressure.low ? "Your Mac is low on space" : "Watched folders are growing"
        let text =
            pressure.low
            ? "Less than \(options.freeGB) GB is available."
            : "Measured storage grew by at least \(options.growthGB) GB in the past 24 hours."
        content.body = text + " Open MUTX to see what changed."
        let request = UNNotificationRequest(identifier: "storage-pressure", content: content, trigger: nil)
        do { try await UNUserNotificationCenter.current().add(request) } catch {
            if !Task.isCancelled { warnings.append("Check notification permission in System Settings.") }
        }
    }

    func moveConfirmed(_ items: [ReviewedItem]) async {
        guard !active, let options, !items.isEmpty else { return }
        moving = true
        do {
            let result = try await TrashResult.move(items, useBollard: options.bollard)
            receipts = result.receipts
            let moved = "\(result.moved) \(result.moved == 1 ? "item" : "items") moved to Trash."
            let more =
                result.skipped.isEmpty
                ? "" : " \(result.skipped.count) skipped. " + (result.skipped.first ?? "")
            notice = moved + more
        } catch { notice = error.localizedDescription }
        moving = false
        refresh()
    }

    func restore() async {
        guard !active else { return }
        moving = true
        let items = receipts
        let remaining = await Task.detached(priority: .userInitiated) {
            items.filter { (try? $0.restore()) == nil }
        }.value
        receipts = remaining
        notice =
            remaining.isEmpty
            ? "Restored to the original locations."
            : "\(remaining.count) couldn’t be restored. Check Trash in Finder."
        moving = false
        refresh()
    }
}
