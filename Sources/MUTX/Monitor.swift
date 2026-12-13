import Foundation
import MUTXCore
import Observation
import UserNotifications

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

private enum StorageEvent: Sendable {
    case row(StorageRow)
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

    /// Sizes come from the disk index when one is kept, brought up to date in about a second. Without one, every
    /// location is scanned, streaming rows as they finish, and `indexed` is false so the caller can build the index
    /// for next time.
    func measure(
        _ options: MonitorOptions, clear: Bool, events: @escaping @Sendable (StorageEvent) -> Void
    ) async throws -> (snapshot: StorageSnapshot, history: StorageHistory, issue: String?, indexed: Bool) {
        let locations = locations(options)
        let names = Dictionary(uniqueKeysWithValues: locations.map { ($0.id, $0.name) })
        let detail: @Sendable (InventoryProgress) -> Void = {
            events(.progress(names[$0.root] ?? "Storage", $0))
        }
        let index = try? await DiskIndex.open(indexScope, in: indexFolder, rebuild: false)?.0
        try Task.checkCancellation()
        let scan =
            try index.map {
                try StorageSnapshot(
                    at: Date(), locations: locations, index: $0, disk: home, detail: detail,
                    completed: { events(.row($0)) })
            }
            ?? StorageSnapshot(
                at: Date(), locations: locations, disk: home, detail: detail, completed: { events(.row($0)) })
        try Task.checkCancellation()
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
            return (scan, history, "Couldn’t update disk history. \(error.localizedDescription)", index != nil)
        }
        return (scan, history, nil, index != nil)
    }

    /// Walks home and the temporary folders once so later scans can read the index. Low priority: nothing waits.
    func prepareIndex() async {
        _ = try? await DiskIndex.open(indexScope, in: indexFolder, rebuild: true)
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
    private var reader: UsageReader?
    @ObservationIgnored private var scan: Task<Void, Never>?
    /// Usage is read beside the storage scan, not after it, so the Usage page never waits on disk measurement.
    @ObservationIgnored private var usageScan: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var attended = false
    /// When the last storage scan began.
    @ObservationIgnored private(set) var scanned: Date?
    private var ticket = 0
    private var started = false
    private var pressure = StoragePressure()
    private var clearBeforeScan = false
    private(set) var options: MonitorOptions?
    /// The latest measurement. While a scan runs it combines rows measured so far with the previous scan's.
    private(set) var storage: StorageSnapshot?
    private(set) var progress: StorageProgress?
    @ObservationIgnored private var streamed:
        (earlier: StorageSnapshot?, locations: [StorageLocation], fresh: [StorageRow]) = (nil, [], [])
    private(set) var history = StorageHistory()
    private(set) var usage: UsageSnapshot?
    private(set) var rates: [String: ModelRate]
    private(set) var activity: BollardActivity?
    private(set) var bollardError: String?
    private(set) var phase: String?
    private(set) var warnings: [String] = []
    private(set) var freeBytes: Int64?
    private(set) var moving = false
    private(set) var receipts: [TrashReceipt] = []
    var notice: String?
    var range = TimeRange.month
    var storageFilter: StorageGroup?
    var usageFilter: AgentProvider?
    var menuBarEnabled: Bool { options?.menuBar == true }
    var active: Bool { phase != nil || moving }

    init(
        defaults: UserDefaults = .standard, home: URL = FileManager.default.homeDirectoryForCurrentUser,
        historyFile: URL? = nil, temporary: URL = FileManager.default.temporaryDirectory,
        shared: URL = URL(filePath: "/private/tmp")
    ) {
        self.defaults = defaults
        self.home = home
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
        if let options { storage = worker.restore(options) }
    }

    func start() {
        guard !started else { return }
        started = true
        schedule()
        if attended || options?.alerts == true { refresh() }
    }

    /// Whether someone can see MUTX. Growth alerts need scans regardless; otherwise a scan waits for someone.
    func attend(_ present: Bool) {
        attended = present
        guard present, started, let options, !active else { return }
        if Schedule.due(since: scanned, minutes: options.minutes, now: .now) { refresh() }
    }

    func stop() {
        ticket += 1
        scan?.cancel()
        usageScan?.cancel()
        timer?.cancel()
        phase = nil
        started = false
    }

    func configure(_ next: MonitorOptions) {
        guard next.canScan, !moving else { return }
        if let options, options.selected != next.selected || options.folders != next.folders {
            storage = worker.restore(next)
            history = StorageHistory()
            storageFilter = nil
            clearBeforeScan = true
        }
        if !next.usage {
            usage = nil
            reader = nil
            usageFilter = nil
            if options?.usage == true { UsageReader.forget() }
        }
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
        usage = nil
        reader = nil
        UsageReader.forget()
        storage = nil
        progress = nil
        storageFilter = nil
        usageFilter = nil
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

    func refresh() {
        guard let options, !active else { return }
        ticket += 1
        let id = ticket
        scanned = .now
        warnings = []
        phase = "Measuring storage"
        let locations = worker.locations(options)
        let earlier = storage
        streamed = (earlier, locations, [])
        progress = StorageProgress(total: locations.count)
        if freeBytes == nil { freeBytes = earlier?.available }
        if options.usage { readUsage(ticket: id) }
        scan = Task(priority: .utility) {
            defer {
                if id == ticket {
                    phase = nil
                    progress = nil
                }
                relieveMemory()
            }
            if freeBytes == nil {
                let free = await worker.available()
                if id == ticket, freeBytes == nil { freeBytes = free }
            }
            do {
                let (snapshot, log, issue, indexed) = try await worker.measure(options, clear: clearBeforeScan)
                {
                    event in
                    Task { @MainActor in self.receive(event, ticket: id) }
                }
                if !indexed { Task.detached(priority: .background) { [worker] in await worker.prepareIndex() } }
                try Task.checkCancellation()
                guard id == ticket else { return }
                clearBeforeScan = false
                progress = nil
                storage = snapshot
                freeBytes = snapshot.available
                history = log
                if let issue { warnings.append(issue) }
                if options.alerts { await checkPressure() }
                try Task.checkCancellation()
                if options.bollard {
                    phase = "Checking active folders"
                    do {
                        let current = try await BollardActivity.read()
                        try Task.checkCancellation()
                        activity = current
                        bollardError = nil
                    } catch {
                        try Task.checkCancellation()
                        activity = nil
                        bollardError = error.localizedDescription
                    }
                }
            } catch {
                if !Task.isCancelled, id == ticket { warnings.append(error.localizedDescription) }
                // A failed scan must not leave half-measured rows labelled as current.
                if id == ticket, storage?.pending.isEmpty == false { storage = earlier }
            }
        }
    }

    /// Shows the persisted totals at once, streams partial totals only when there are none, then the full read.
    private func readUsage(ticket id: Int) {
        let source = reader ?? UsageReader(home: home)
        reader = source
        usageScan?.cancel()
        usageScan = Task(priority: .utility) {
            if usage == nil, let stored = await source.cached() {
                guard id == ticket else { return }
                usage = stored
            }
            do {
                let snapshot = try await source.read { partial in
                    Task { @MainActor in
                        guard id == self.ticket, self.usage?.isLoading != false else { return }
                        self.usage = partial
                    }
                }
                try Task.checkCancellation()
                guard id == ticket else { return }
                usage = snapshot
            } catch {
                if !Task.isCancelled, id == ticket { warnings.append(error.localizedDescription) }
            }
        }
    }

    /// Shows each location as soon as it is measured, over the previous scan's rows for the rest.
    private func receive(_ event: StorageEvent, ticket id: Int) {
        guard ticket == id, phase != nil else { return }
        switch event {
        case .row(let row):
            streamed.fresh.append(row)
            storage = .progress(
                streamed.fresh, over: streamed.earlier, locations: streamed.locations, date: .now)
        case .progress(let name, let detail):
            phase = "Measuring \(name)"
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
                    if !self.active, self.attended || options.alerts { self.refresh() }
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
