import Foundation

/// One clock hour of one session, model, source and speed. The unit of the persistent cache.
struct UsageCell: Hashable {
    let hour: Date
    let session: UInt64
    let model: String
    let source: UsageSource
    let speed: UsageSpeed
}

struct UsageAmount: Equatable {
    var tokens = TokenCounts()
    var requests = 0
}

/// A counter compared for exact repeats. Overlapping copies write the same counter at the same time.
struct CodexCounter: Hashable {
    let input: Int64
    let cached: Int64
    let output: Int64

    init(_ value: TokenCounts) {
        input = value.input
        cached = value.cached
        output = value.output
    }
}

/// Hourly totals one log contributes, plus the little state needed to continue from its resume cursor.
struct UsageLedger {
    struct Recent: Equatable {
        let cell: UsageCell
        let tokens: TokenCounts
        let time: Date
    }

    var cells = [UsageCell: UsageAmount]()
    /// Earliest record later than the scan time. The log is read again once that time has passed.
    var future: Date?
    var lastEvent: Date?

    // Codex
    var started = false
    var previous = TokenCounts()
    var checkingPrefix = false
    var stopped = false
    var lastTime: Date?
    var sameTime = Set<CodexCounter>()
    var unresolved = 0

    // Claude
    var claimed = Set<UInt64>()
    /// Responses counted by another log. If that log disappears, this one must be read again.
    var deferred = Set<UInt64>()
    /// Streaming copies of a response are adjacent, so only recent responses can be replaced.
    var recent = [UInt64: Recent]()
    var order = [UInt64]()

    private var interval = DateInterval(start: .distantPast, duration: 0)

    private mutating func hour(_ time: Date, _ calendar: Calendar) -> Date {
        if time < interval.start || time >= interval.end {
            interval = calendar.dateInterval(of: .hour, for: time) ?? DateInterval(start: time, duration: 0)
        }
        return interval.start
    }

    private mutating func add(_ cell: UsageCell, _ tokens: TokenCounts, requests: Int = 1) {
        cells[cell, default: UsageAmount()].tokens += tokens
        cells[cell]?.requests += requests
    }

    private mutating func remove(_ cell: UsageCell, _ tokens: TokenCounts) {
        guard var amount = cells[cell] else { return }
        amount.tokens.subtract(tokens)
        amount.requests -= 1
        cells[cell] = amount.requests <= 0 && amount.tokens.total <= 0 ? nil : amount
    }

    private mutating func later(_ time: Date) {
        future = min(future ?? time, time)
    }

    /// Ticks are cumulative, so each one is charged as the change since the previous one.
    mutating func account(
        codex ticks: [CodexTick], log: UsageLog, since start: Date, now: Date, calendar: Calendar,
        parent: () -> [CodexTick]?
    ) {
        let fork = log.fork
        if !started {
            started = true
            previous = fork?.restored ?? TokenCounts()
            checkingPrefix = fork != nil && fork?.restored == nil
        }
        guard !stopped else { return }
        var inherited: Set<CodexCounter>?
        var parentTicks: [CodexTick]?
        func parentList() -> [CodexTick] {
            if let parentTicks { return parentTicks }
            let list = parent() ?? []
            parentTicks = list
            return list
        }
        for tick in ticks.sorted(by: { $0.time < $1.time }) {
            guard tick.time <= now else {
                later(tick.time)
                continue
            }
            lastEvent = max(lastEvent ?? tick.time, tick.time)
            if tick.time != lastTime {
                sameTime.removeAll(keepingCapacity: true)
                lastTime = tick.time
            }
            // Overlapping active and archived logs may contain several events with the same timestamp.
            let value = tick.tokens
            let counter = CodexCounter(value)
            guard sameTime.insert(counter).inserted else { continue }
            defer { previous = value }
            if checkingPrefix, let fork {
                let cutoff = fork.created ?? .distantFuture
                if inherited == nil {
                    inherited = Set(
                        parentList().lazy.filter { $0.time <= cutoff }.map { CodexCounter($0.tokens) })
                }
                // Legacy forks can replay the parent prefix with fresh wrapper timestamps.
                if inherited?.contains(counter) == true || tick.time < (fork.created ?? .distantPast) {
                    continue
                }
                checkingPrefix = false
                if previous.total == 0 {
                    // Referenced forks start at the parent's counter without copying the rows.
                    let limit = fork.created ?? tick.time
                    let candidates = parentList().lazy.filter { $0.time <= limit && value.follows($0.tokens) }
                    if let anchor = candidates.max(by: { $0.time < $1.time }) {
                        previous = anchor.tokens
                    } else {
                        // An orphaned fork's first total can include all of its parent's usage.
                        unresolved += 1
                        if fork.copied {
                            stopped = true
                            return
                        }
                        continue
                    }
                }
            }
            guard tick.time >= start else { continue }
            // A resumed process can restart its cumulative counters.
            if !value.follows(previous) { previous = TokenCounts() }
            let delta = TokenCounts(
                input: value.input - previous.input, cached: value.cached - previous.cached,
                output: value.output - previous.output)
            guard delta.total > 0 else { continue }
            let cell = UsageCell(
                hour: hour(tick.time, calendar), session: log.session, model: tick.model, source: log.source,
                speed: tick.speed)
            add(cell, delta)
        }
    }

    /// Counts each response once across every log. `owners` maps a response to the log that counts it.
    mutating func account(
        claude responses: [ClaudeResponse], file: UsageFileID, owners: inout [UInt64: UsageFileID],
        since start: Date, now: Date, calendar: Calendar
    ) {
        for response in responses {
            guard response.time >= start else { continue }
            guard response.time <= now else {
                later(response.time)
                continue
            }
            if let owner = owners[response.key], owner != file {
                deferred.insert(response.key)
                continue
            }
            lastEvent = max(lastEvent ?? response.time, response.time)
            let cell = UsageCell(
                hour: hour(response.time, calendar), session: response.session, model: response.model,
                source: response.source, speed: response.speed)
            if claimed.contains(response.key) {
                // Streaming blocks report the same response many times. Keep the largest, then the earliest.
                guard let earlier = recent[response.key] else { continue }
                if earlier.tokens.total > response.tokens.total { continue }
                if earlier.tokens.total == response.tokens.total, earlier.time <= response.time { continue }
                remove(earlier.cell, earlier.tokens)
            } else {
                claimed.insert(response.key)
                owners[response.key] = file
                order.append(response.key)
                if order.count > 8 { recent[order.removeFirst()] = nil }
            }
            add(cell, response.tokens)
            recent[response.key] = Recent(cell: cell, tokens: response.tokens, time: response.time)
        }
    }
}

extension TokenCounts {
    func follows(_ previous: TokenCounts) -> Bool {
        input >= previous.input && cached >= previous.cached && output >= previous.output
    }

    package mutating func subtract(_ other: TokenCounts) {
        input -= other.input
        cached -= other.cached
        write5m -= other.write5m
        write1h -= other.write1h
        output -= other.output
    }
}
