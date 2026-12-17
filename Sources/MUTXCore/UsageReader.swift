import Darwin
import Foundation
import os

/// A provider, model, source, speed and session in one local clock hour. Session IDs are hashed.
public struct UsageSample: Equatable, Sendable {
    public let provider: AgentProvider
    public let model: String
    public let hour: Date
    public let session: String
    public var tokens: TokenCounts
    public var requests: Int
    public let source: UsageSource
    public let speed: UsageSpeed

    public init(
        provider: AgentProvider, model: String, hour: Date, session: String, tokens: TokenCounts,
        requests: Int = 1, source: UsageSource = .other, speed: UsageSpeed = .standard
    ) {
        self.provider = provider
        self.model = model
        self.hour = hour
        self.session = session
        self.tokens = tokens
        self.requests = requests
        self.source = source
        self.speed = speed
    }
}

public struct UsageSnapshot: Equatable, Sendable {
    public let samples: [UsageSample]
    public let scannedAt: Date
    public let providers: Set<AgentProvider>
    public let skippedFiles: Int
    public let skippedRecords: Int
    public let codexLimits: [CodexLimit]
    /// Readings of the current Codex windows, oldest first, for monotonic bars and run-out times.
    public let limitHistory: [LimitReading]
    public let claudeLimits: [ClaudeLimitHit]
    /// True while a first scan is still reading older logs. Totals can only grow.
    public let isLoading: Bool
    public var isPartial: Bool { skippedFiles > 0 || skippedRecords > 0 }

    public init(
        samples: [UsageSample], scannedAt: Date, providers: Set<AgentProvider>, skippedFiles: Int = 0,
        skippedRecords: Int = 0, codexLimits: [CodexLimit] = [], limitHistory: [LimitReading] = [],
        claudeLimits: [ClaudeLimitHit] = [], isLoading: Bool = false
    ) {
        self.samples = samples
        self.scannedAt = scannedAt
        self.providers = providers
        self.skippedFiles = skippedFiles
        self.skippedRecords = skippedRecords
        self.codexLimits = codexLimits
        self.limitHistory = limitHistory
        self.claudeLimits = claudeLimits
        self.isLoading = isLoading
    }

    /// Present sources, most used first.
    public var sources: [UsageSource] {
        var tokens = [UsageSource: Int64]()
        for sample in samples { tokens[sample.source, default: 0] += sample.tokens.total }
        return tokens.keys.sorted { (tokens[$0] ?? 0, $1.rawValue) > (tokens[$1] ?? 0, $0.rawValue) }
    }
}

/// How much work the last read did, for tests and measurements.
public struct UsageScanStats: Equatable, Sendable {
    public var unchanged = 0
    public var resumed = 0
    public var parsed = 0
    public var bytes: Int64 = 0
    public var fromDisk = false
}

/// Keep one reader alive across refreshes. Logs are read once: afterwards only appended lines are read.
/// Hourly totals and resume cursors persist in `cache` so the next launch starts warm. The cache holds
/// counts, hashed identifiers and model names only. It never holds text from a transcript.
public actor UsageReader {
    /// Opting out cancels the read, then removes the cache. A write already underway must finish before removal.
    private static let cacheWrites = NSLock()
    private let home: URL
    private let cacheURL: URL?
    private var store = UsageStore()
    private var loaded = false
    private var fromDisk = false
    public private(set) var stats = UsageScanStats()

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, cache: URL? = nil) {
        self.home = home
        cacheURL = cache ?? Self.defaultCache(home: home)
    }

    public static func defaultCache(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        let identifier = TidyJournal.identifier
        return home.appending(path: "Library/Application Support/\(identifier)/usage-cache.bin")
    }

    /// Removes the persistent cache. Call when the person turns usage reading off.
    public static func forget(cache: URL = defaultCache()) {
        cacheWrites.withLock { _ = try? FileManager.default.removeItem(at: cache) }
    }

    /// The last persisted totals, without reading any log. Nil when there is no usable cache.
    public func cached(now: Date = Date(), calendar: Calendar = .current) -> UsageSnapshot? {
        guard !Task.isCancelled else { return nil }
        loadIfNeeded()
        guard !store.files.isEmpty, store.matches(calendar), now >= store.folded else { return nil }
        return store.snapshot(now: now, start: Self.start(now, calendar), skippedFiles: 0, loading: true)
    }

    private static func start(_ now: Date, _ calendar: Calendar) -> Date {
        let today = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -89, to: today) ?? today
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        if let cacheURL, let data = try? Data(contentsOf: cacheURL, options: .mappedIfSafe),
            let decoded = try? UsageStore(cache: data)
        {
            store = decoded
            fromDisk = true
        }
    }

    /// Today and the preceding 89 calendar days, including both occurrences of a repeated local hour.
    /// `progress` receives partial totals while a first scan reads older logs, newest first.
    public func read(
        now: Date = Date(), calendar: Calendar = .current,
        progress: (@Sendable (UsageSnapshot) -> Void)? = nil
    ) throws -> UsageSnapshot {
        try Task.checkCancellation()
        loadIfNeeded()
        let start = Self.start(now, calendar)
        var next = store
        if !next.matches(calendar) || now < next.folded || start < next.since {
            next = UsageStore()
        }
        next.calendar = calendar
        next.since = start
        next.folded = max(next.folded, now)
        var scan = UsageScan(home: home, now: now, start: start, calendar: calendar, progress: progress)
        try scan.run(&next)
        try Task.checkCancellation()
        stats = scan.stats
        stats.fromDisk = fromDisk
        fromDisk = false
        if scan.changed { save(next) }
        store = next
        return next.snapshot(now: now, start: start, skippedFiles: scan.skipped, loading: false)
    }

    private func save(_ store: UsageStore) {
        guard let cacheURL else { return }
        let folder = cacheURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = store.encoded()
            try Self.cacheWrites.withLock {
                try Task.checkCancellation()
                try data.write(to: cacheURL, options: [.atomic])
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cacheURL.path)
            }
        } catch {
            // The cache only saves time. Without it the next launch reads the logs again.
        }
    }
}

/// The per-log state the reader keeps between refreshes and launches.
struct UsageStore {
    var files = [UsageFileID: UsageFile]()
    var calendar = Calendar.current
    var since = Date.distantPast
    var folded = Date.distantPast

    func matches(_ other: Calendar) -> Bool {
        calendar.identifier == other.identifier && calendar.timeZone.identifier == other.timeZone.identifier
    }

    /// Codex can keep a session in more than one log, such as an archived copy. Count the most complete.
    func counted() -> [UsageFile] {
        var codex = [UInt64: UsageFile]()
        var result = [UsageFile]()
        for file in files.values {
            guard file.provider == .codex else {
                result.append(file)
                continue
            }
            if let other = codex[file.log.session] {
                let left = (other.ledger.lastEvent ?? .distantPast, other.version.size, other.version.id.inode)
                let right = (file.ledger.lastEvent ?? .distantPast, file.version.size, file.version.id.inode)
                if left >= right { continue }
            }
            codex[file.log.session] = file
        }
        return result + codex.values
    }

    func snapshot(now: Date, start: Date, skippedFiles: Int, loading: Bool) -> UsageSnapshot {
        struct Key: Hashable {
            let provider: AgentProvider
            let cell: UsageCell
        }
        var totals = [Key: UsageAmount]()
        var unresolved = 0
        for file in counted() {
            unresolved += file.ledger.unresolved
            for (cell, amount) in file.ledger.cells where cell.hour >= start && cell.hour <= now {
                let key = Key(provider: file.provider, cell: cell)
                totals[key, default: UsageAmount()].tokens += amount.tokens
                totals[key]?.requests += amount.requests
            }
        }
        var providers = Set<AgentProvider>()
        var skipped = unresolved
        var limits = UsageLimits()
        var hits = [ClaudeLimitHit]()
        for file in files.values {
            providers.insert(file.provider)
            skipped += file.log.skipped
            if file.provider == .codex { limits.merge(file.log.limits) } else { hits += file.log.hits }
        }
        let current = limits.current(at: now)
        let samples = totals.compactMap { key, amount -> UsageSample? in
            guard amount.tokens.total > 0 else { return nil }
            let cell = key.cell
            return UsageSample(
                provider: key.provider, model: cell.model, hour: cell.hour,
                session: String(cell.session, radix: 16),
                tokens: amount.tokens, requests: amount.requests, source: cell.source, speed: cell.speed)
        }
        return UsageSnapshot(
            samples: samples.sorted {
                ($0.hour, $0.provider.rawValue, $0.model, $0.session, $0.source.rawValue, $0.speed.rawValue)
                    < (
                        $1.hour, $1.provider.rawValue, $1.model, $1.session, $1.source.rawValue,
                        $1.speed.rawValue
                    )
            },
            scannedAt: now, providers: providers, skippedFiles: skippedFiles, skippedRecords: skipped,
            codexLimits: current,
            limitHistory: current.isEmpty
                ? []
                : limits.history.sorted {
                    ($0.observedAt, $0.windowMinutes) < ($1.observedAt, $1.windowMinutes)
                },
            claudeLimits: ClaudeLimitHit.current(hits, at: now), isLoading: loading)
    }
}

/// One refresh. Unchanged logs are reused, grown logs are read from their cursor and the rest from the start.
private struct UsageScan {
    let home: URL
    let now: Date
    let start: Date
    let calendar: Calendar
    let progress: (@Sendable (UsageSnapshot) -> Void)?
    var stats = UsageScanStats()
    var skipped = 0
    var changed = false
    /// Every tick of each Codex log read from the start, kept for forks that need their parent's counters.
    private var ticks = [UInt64: [CodexTick]]()
    private var stale = [UsageListing]()
    private var listed = [UsageFileID: UsageListing]()
    private var searched = Set<[String]>()
    private var published = ContinuousClock.now

    init(
        home: URL, now: Date, start: Date, calendar: Calendar, progress: (@Sendable (UsageSnapshot) -> Void)?
    ) {
        self.home = home
        self.now = now
        self.start = start
        self.calendar = calendar
        self.progress = progress
    }

    private enum Plan {
        case resume(Int32)
        case full
    }

    mutating func run(_ store: inout UsageStore) throws {
        let walk = try UsageWalk(home: home, since: start)
        skipped = walk.skipped
        stale = walk.stale
        listed = Dictionary(walk.listings.map { ($0.version.id, $0) }, uniquingKeysWith: { a, _ in a })
        var plans = [UsageFileID: Plan]()
        defer {
            for case .resume(let fd) in plans.values { close(fd) }
        }
        var released = Set<UInt64>()
        for (id, file) in store.files where listed[id] == nil {
            released.formUnion(file.ledger.claimed)
            store.files[id] = nil
            changed = true
        }
        for listing in walk.listings {
            try Task.checkCancellation()
            guard let file = store.files[listing.version.id] else {
                plans[listing.version.id] = .full
                continue
            }
            let due = (file.ledger.future ?? .distantFuture) <= now || file.log.limits.next <= now
            if file.version == listing.version, !due {
                stats.unchanged += 1
                continue
            }
            if !due, file.resumable, listing.version.size >= file.cursor.offset,
                let fd = UsageWalk.open(listing.path, from: home)
            {
                var info = stat()
                if fstat(fd, &info) == 0, UsageVersion(info).id == listing.version.id,
                    Int64(info.st_size) >= file.cursor.offset,
                    UsageLog.guardHash(fd, before: file.cursor.offset) == file.cursor.guardHash
                {
                    plans[listing.version.id] = .resume(fd)
                    continue
                }
                close(fd)
            }
            plans[listing.version.id] = .full
        }
        // A log read again from the start gives up its responses. Logs that deferred to it must be read again too.
        for (id, plan) in plans {
            if case .full = plan, let file = store.files[id] { released.formUnion(file.ledger.claimed) }
        }
        while !released.isEmpty {
            var more = Set<UInt64>()
            for (id, file) in store.files where !file.ledger.deferred.isDisjoint(with: released) {
                if case .resume(let fd) = plans[id] { close(fd) }
                if case .full = plans[id] { continue }
                plans[id] = .full
                more.formUnion(file.ledger.claimed)
            }
            released = more
        }
        var owners = [UInt64: UsageFileID]()
        for (id, file) in store.files where file.provider == .claude {
            if case .full = plans[id] { continue }
            for key in file.ledger.claimed { owners[key] = id }
        }
        var waiting = [(UsageListing, UsageFile)]()
        var scheduled = [(UsageListing, Plan)]()
        for listing in walk.listings {
            guard let plan = plans[listing.version.id] else { continue }
            // A resumed log's descriptor now belongs to its read, which closes it.
            plans[listing.version.id] = nil
            scheduled.append((listing, plan))
        }
        // Logs are parsed in parallel, a batch at a time, then accounted one by one in listing order, as before:
        // parsing a log reads only that log, while accounting depends on the logs before it.
        let workers = max(2, ProcessInfo.processInfo.activeProcessorCount / 2)
        var next = 0
        while next < scheduled.count {
            if Task.isCancelled {
                for case (_, .resume(let fd)) in scheduled[next...] { close(fd) }
                throw CancellationError()
            }
            let batch = Array(scheduled[next..<min(next + workers * 4, scheduled.count)])
            next += batch.count
            let parsed = parse(batch, store: store, workers: workers)
            for ((listing, plan), outcome) in zip(batch, parsed) {
                changed = true
                if case .resume = plan { stats.resumed += 1 }
                if case .full = plan, outcome.opened { stats.parsed += 1 }
                guard case .read(var file, let cursor, let info, let from) = outcome else {
                    skipped += 1
                    store.files[listing.version.id] = nil
                    continue
                }
                stats.bytes += cursor.offset - from
                // An active transcript may have grown between listing and opening.
                file.version = UsageVersion(info)
                file.cursor = cursor
                file.resumable = file.log.isSettled
                switch file.provider {
                case .claude:
                    file.ledger.account(
                        claude: file.log.responses, file: listing.version.id, owners: &owners, since: start,
                        now: now,
                        calendar: calendar)
                    file.log.responses = []
                    store.files[listing.version.id] = file
                case .codex:
                    if case .full = plan {
                        ticks[file.log.session, default: []] += file.log.ticks
                        searched.insert(listing.path)
                    }
                    if file.log.fork != nil, !file.ledger.started || file.ledger.checkingPrefix {
                        // Its parent may be a log this scan hasn't read yet.
                        waiting.append((listing, file))
                        continue
                    }
                    account(&file, store: store)
                    store.files[listing.version.id] = file
                }
                publish(store)
            }
        }
        for (listing, var file) in waiting {
            try Task.checkCancellation()
            account(&file, store: store)
            store.files[listing.version.id] = file
        }
    }

    private enum Parsed {
        /// The log couldn't be opened.
        case unopened
        /// It was opened but isn't the listed regular file any more, or couldn't be read.
        case unreadable
        case read(UsageFile, UsageCursor, stat, from: Int64)

        var opened: Bool {
            if case .unopened = self { return false }
            return true
        }
    }

    /// Reads each log of `batch` from its cursor on up to `workers` threads, closing every descriptor.
    private func parse(_ batch: [(UsageListing, Plan)], store: UsageStore, workers: Int) -> [Parsed] {
        let (home, now) = (home, now)
        let files = batch.map { listing, plan -> UsageFile? in
            if case .resume = plan { return store.files[listing.version.id] }
            return nil
        }
        let next = OSAllocatedUnfairLock(initialState: 0)
        return [Parsed](unsafeUninitializedCapacity: batch.count) { buffer, count in
            nonisolated(unsafe) let slots = buffer.baseAddress
            DispatchQueue.concurrentPerform(iterations: min(workers, batch.count)) { _ in
                while true {
                    let index = next.withLock { value in
                        defer { value += 1 }
                        return value
                    }
                    guard index < batch.count else { return }
                    let (listing, plan) = batch[index]
                    var file: UsageFile
                    let fd: Int32
                    switch plan {
                    case .resume(let open):
                        fd = open
                        file = files[index]!
                        file.log.now = now
                    case .full:
                        guard let open = UsageWalk.open(listing.path, from: home) else {
                            (slots! + index).initialize(to: .unopened)
                            continue
                        }
                        fd = open
                        file = UsageFile(
                            version: listing.version,
                            log: UsageLog(provider: listing.provider, name: listing.path.last!, now: now))
                    }
                    defer { close(fd) }
                    var info = stat()
                    let from = file.cursor.offset
                    guard fstat(fd, &info) == 0, Int(info.st_mode) & Int(S_IFMT) == Int(S_IFREG),
                        UsageVersion(info).id == listing.version.id,
                        let cursor = try? file.log.read(fd, from: from, size: Int64(info.st_size))
                    else {
                        (slots! + index).initialize(to: .unreadable)
                        continue
                    }
                    (slots! + index).initialize(to: .read(file, cursor, info, from: from))
                }
            }
            count = batch.count
        }
    }

    private mutating func account(_ file: inout UsageFile, store: UsageStore) {
        let newTicks = file.log.ticks
        file.log.ticks = []
        let parent = file.log.fork?.parent
        var lookup: [CodexTick]?
        file.ledger.account(codex: newTicks, log: file.log, since: start, now: now, calendar: calendar) {
            guard let parent else { return nil }
            if lookup == nil { lookup = parentTicks(parent, store: store) }
            return lookup
        }
    }

    /// Reads a parent log again only when a fork needs counters this scan didn't read:
    /// first a log in the window, then older logs, newest first.
    private mutating func parentTicks(_ session: UInt64, store: UsageStore) -> [CodexTick]? {
        if let known = ticks[session] { return known }
        let inWindow = store.files.values.filter { $0.provider == .codex && $0.log.session == session }
            .compactMap { listed[$0.version.id] }
        for listing in inWindow + stale where !searched.contains(listing.path) {
            guard !Task.isCancelled else { return nil }
            searched.insert(listing.path)
            guard let fd = UsageWalk.open(listing.path, from: home) else { continue }
            defer { close(fd) }
            var log = UsageLog(provider: .codex, name: listing.path.last!, now: now)
            var info = stat()
            guard fstat(fd, &info) == 0, (try? log.read(fd, from: 0, size: Int64(info.st_size))) != nil else {
                continue
            }
            ticks[log.session, default: []] += log.ticks
            if log.session == session { return ticks[session] }
        }
        return nil
    }

    private mutating func publish(_ store: UsageStore) {
        guard let progress, ContinuousClock.now - published > .milliseconds(250) else { return }
        published = .now
        progress(store.snapshot(now: now, start: start, skippedFiles: skipped, loading: true))
    }
}
