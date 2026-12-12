import Foundation

/// A provider, model and session in one local clock hour. Session IDs are opaque and process-local.
public struct UsageSample: Equatable, Sendable {
    public let provider: AgentProvider
    public let model: String
    public let hour: Date
    public let session: String
    public var tokens: TokenCounts
    public var requests: Int

    public init(
        provider: AgentProvider, model: String, hour: Date, session: String, tokens: TokenCounts,
        requests: Int = 1
    ) {
        self.provider = provider
        self.model = model
        self.hour = hour
        self.session = session
        self.tokens = tokens
        self.requests = requests
    }
}

public struct UsageSnapshot: Equatable, Sendable {
    public let samples: [UsageSample]
    public let scannedAt: Date
    public let providers: Set<AgentProvider>
    public let skippedFiles: Int
    public let skippedRecords: Int
    public let codexLimits: [CodexLimit]
    public var isPartial: Bool { skippedFiles > 0 || skippedRecords > 0 }

    public init(
        samples: [UsageSample], scannedAt: Date, providers: Set<AgentProvider>, skippedFiles: Int = 0,
        skippedRecords: Int = 0, codexLimits: [CodexLimit] = []
    ) {
        self.samples = samples
        self.scannedAt = scannedAt
        self.providers = providers
        self.skippedFiles = skippedFiles
        self.skippedRecords = skippedRecords
        self.codexLimits = codexLimits
    }
}

/// Keep one reader alive across refreshes. The cache contains usage metadata only and never goes to disk.
public actor UsageReader {
    private let home: URL
    private var cache = UsageFiles.Cache()
    private var latest: (snapshot: UsageSnapshot, calendar: Calendar, nextEvent: Date)?

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
    }

    /// Today and the preceding 89 calendar days, including both occurrences of a repeated local hour.
    public func read(now: Date = Date(), calendar: Calendar = .current) throws -> UsageSnapshot {
        try Task.checkCancellation()
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -89, to: today) ?? today
        var scan = UsageFiles(previous: cache, now: now)
        try scan.read(home: home, since: start)
        var limits = UsageLimits()
        for file in scan.files.values where file.provider == .codex {
            limits.merge(file.limits)
        }
        let currentLimits = limits.current(at: now)
        if let latest, latest.calendar == calendar, latest.snapshot.scannedAt <= now, now < latest.nextEvent,
            calendar.isDate(latest.snapshot.scannedAt, inSameDayAs: now), cache.keys == scan.files.keys
        {
            cache = scan.files
            return UsageSnapshot(
                samples: latest.snapshot.samples, scannedAt: now, providers: latest.snapshot.providers,
                skippedFiles: scan.skipped, skippedRecords: latest.snapshot.skippedRecords,
                codexLimits: currentLimits)
        }
        var nextEvent = Date.distantFuture
        var totals = UsageBuckets(calendar: calendar)
        var codex = [Int: [UsageEvent]]()
        var forks = [Int: UsageFork]()
        var claude = [Int: UsageEvent]()
        var providers = Set<AgentProvider>()
        var skipped = 0
        for file in scan.files.values {
            try Task.checkCancellation()
            providers.insert(file.provider)
            skipped += file.skipped
            if let fork = file.fork, forks[file.session]?.restored == nil { forks[file.session] = fork }
            for event in file.events {
                try Task.checkCancellation()
                guard event.time <= now else {
                    nextEvent = min(nextEvent, event.time)
                    continue
                }
                if let response = event.response {
                    guard event.time >= start else { continue }
                    // Streaming blocks and copied transcripts can report the same response many times.
                    if let earlier = claude[response] {
                        if earlier.tokens.total > event.tokens.total { continue }
                        if earlier.tokens.total == event.tokens.total, earlier.time <= event.time { continue }
                    }
                    claude[response] = event
                } else {
                    codex[event.session, default: []].append(event)
                }
            }
        }
        for (session, events) in codex {
            try Task.checkCancellation()
            let fork = forks[session]
            let parent = fork.flatMap { codex[$0.parent] } ?? []
            try totals.addCodex(events, since: start, fork: fork, parent: parent)
        }
        for event in claude.values {
            try Task.checkCancellation()
            totals.add(.claude, event, tokens: event.tokens)
        }
        try Task.checkCancellation()
        let snapshot = UsageSnapshot(
            samples: totals.sorted(), scannedAt: now, providers: providers, skippedFiles: scan.skipped,
            skippedRecords: skipped + totals.unresolved, codexLimits: currentLimits)
        try Task.checkCancellation()
        cache = scan.files
        latest = (snapshot, calendar, nextEvent)
        return snapshot
    }
}

private struct UsageBuckets {
    struct Key: Hashable {
        let session: Int
        let model: String
        let hour: Date
    }

    struct Counter: Hashable {
        let input: Int64
        let cached: Int64
        let output: Int64

        init(_ value: TokenCounts) {
            input = value.input
            cached = value.cached
            output = value.output
        }
    }

    let calendar: Calendar
    var samples = [Key: UsageSample]()
    var unresolved = 0
    var interval = DateInterval(start: .distantPast, duration: 0)

    mutating func addCodex(
        _ events: [UsageEvent], since start: Date, fork: UsageFork?, parent: [UsageEvent]
    ) throws {
        var previous = fork?.restored ?? TokenCounts()
        var checkingPrefix = fork != nil && fork?.restored == nil
        let cutoff = fork?.created ?? .distantFuture
        let inherited =
            checkingPrefix ? Set(parent.lazy.filter { $0.time <= cutoff }.map { Counter($0.tokens) }) : []
        var lastTime: Date?
        var sameTime = Set<Counter>()
        for event in events.sorted(by: { $0.time < $1.time }) {
            try Task.checkCancellation()
            if event.time != lastTime {
                sameTime.removeAll(keepingCapacity: true)
                lastTime = event.time
            }
            // Overlapping active and archived logs may contain several events with the same timestamp.
            let value = event.tokens
            let counter = Counter(value)
            guard sameTime.insert(counter).inserted else { continue }
            defer { previous = value }
            if checkingPrefix, let fork {
                // Legacy forks can replay the parent prefix with fresh wrapper timestamps.
                if inherited.contains(counter) || event.time < (fork.created ?? .distantPast) { continue }
                checkingPrefix = false
                if previous.total == 0 {
                    // Referenced forks start at the parent's counter without copying the rows.
                    let cutoff = fork.created ?? event.time
                    let candidates = parent.lazy.filter { $0.time <= cutoff && value.follows($0.tokens) }
                    if let anchor = candidates.max(by: { $0.time < $1.time }) {
                        previous = anchor.tokens
                    } else {
                        // An orphaned fork's first total can include all of its parent's usage.
                        unresolved += 1
                        if fork.copied { return }
                        continue
                    }
                }
            }
            guard event.time >= start else { continue }
            // A resumed process can restart its cumulative counters.
            if !value.follows(previous) { previous = TokenCounts() }
            add(
                .codex, event,
                tokens: TokenCounts(
                    input: value.input - previous.input, cached: value.cached - previous.cached,
                    output: value.output - previous.output))
        }
    }

    mutating func add(_ provider: AgentProvider, _ event: UsageEvent, tokens: TokenCounts) {
        guard tokens.total > 0 else { return }
        if event.time < interval.start || event.time >= interval.end {
            interval =
                calendar.dateInterval(of: .hour, for: event.time)
                ?? DateInterval(start: event.time, duration: 0)
        }
        let hour = interval.start
        let key = Key(session: event.session, model: event.model, hour: hour)
        samples[
            key,
            default: UsageSample(
                provider: provider, model: event.model, hour: hour,
                session: String(event.session, radix: 16), tokens: TokenCounts(), requests: 0)
        ].tokens += tokens
        samples[key]?.requests += 1
    }

    func sorted() -> [UsageSample] {
        samples.values.sorted {
            ($0.hour, $0.provider.rawValue, $0.model, $0.session)
                < ($1.hour, $1.provider.rawValue, $1.model, $1.session)
        }
    }
}

private extension TokenCounts {
    func follows(_ previous: TokenCounts) -> Bool {
        input >= previous.input && cached >= previous.cached && output >= previous.output
    }
}
