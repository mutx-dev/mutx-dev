import Foundation

/// A compact binary form of `UsageStore`: hourly counts by session, model, source and speed, hashed
/// identifiers, each log's `stat` version and resume cursor, and limit readings. Model names and limit
/// names are the only strings. Any inconsistency discards the whole cache, so a damaged file can only
/// cost a full read, never hide usage.
extension UsageStore {
    private static let magic = Data("MUTXUSG".utf8)
    private static let format: UInt8 = 1

    func encoded() -> Data {
        var out = CacheWriter()
        out.data.append(Self.magic)
        out.u8(Self.format)
        out.string(calendar.timeZone.identifier)
        out.string(String(describing: calendar.identifier))
        out.date(since)
        out.date(folded)
        var models = [String: UInt32]()
        var names = [String]()
        func model(_ name: String) -> UInt32 {
            if let index = models[name] { return index }
            let index = UInt32(names.count)
            models[name] = index
            names.append(name)
            return index
        }
        var body = CacheWriter()
        body.u32(files.count)
        for file in files.values.sorted(by: {
            ($0.version.id.device, $0.version.id.inode) < ($1.version.id.device, $1.version.id.inode)
        }) {
            body.u64(file.version.id.device)
            body.u64(file.version.id.inode)
            body.i64(file.version.size)
            body.i64(file.version.modified)
            body.i64(file.version.nanoseconds)
            body.i64(file.cursor.offset)
            body.bytes(file.cursor.guardHash)
            body.bool(file.resumable)
            body.u8(file.provider == .codex ? 0 : 1)
            let log = file.log
            body.u64(log.session)
            body.enumeration(log.source)
            body.bool(log.hasMetadata)
            body.bool(log.hasLocalSettings)
            body.optional(log.model) { $0.u32(model($1)) }
            body.enumeration(log.speed)
            body.i64(Int64(log.skipped))
            body.optional(log.fork) { out, fork in
                out.u64(fork.parent)
                out.optionalDate(fork.created)
                out.bool(fork.copied)
                out.optional(fork.restored) { $0.tokens($1) }
            }
            body.date(log.limits.observed)
            body.date(log.limits.next)
            body.u32(log.limits.windows.count)
            for window in log.limits.windows {
                body.reading(
                    LimitReading(
                        windowMinutes: window.windowMinutes, usedPercent: window.usedPercent,
                        resetsAt: window.resetsAt, observedAt: window.observedAt))
            }
            body.u32(log.limits.history.count)
            for reading in log.limits.history { body.reading(reading) }
            body.u32(log.hits.count)
            for hit in log.hits {
                body.string(hit.name)
                body.date(hit.hitAt)
                body.date(hit.resetsAt)
            }
            let ledger = file.ledger
            body.optionalDate(ledger.future)
            body.optionalDate(ledger.lastEvent)
            body.bool(ledger.started)
            body.tokens(ledger.previous)
            body.bool(ledger.checkingPrefix)
            body.bool(ledger.stopped)
            body.optionalDate(ledger.lastTime)
            body.u32(ledger.sameTime.count)
            for counter in ledger.sameTime {
                body.i64(counter.input)
                body.i64(counter.cached)
                body.i64(counter.output)
            }
            body.i64(Int64(ledger.unresolved))
            body.u32(ledger.claimed.count)
            for key in ledger.claimed.sorted() { body.u64(key) }
            body.u32(ledger.deferred.count)
            for key in ledger.deferred.sorted() { body.u64(key) }
            func cell(_ cell: UsageCell) {
                body.date(cell.hour)
                body.u64(cell.session)
                body.u32(model(cell.model))
                body.enumeration(cell.source)
                body.enumeration(cell.speed)
            }
            let recent = ledger.order.compactMap { key in ledger.recent[key].map { (key, $0) } }
            body.u32(recent.count)
            for (key, entry) in recent {
                body.u64(key)
                cell(entry.cell)
                body.tokens(entry.tokens)
                body.date(entry.time)
            }
            body.u32(ledger.cells.count)
            for (key, amount) in ledger.cells {
                cell(key)
                body.tokens(amount.tokens)
                body.i64(Int64(amount.requests))
            }
        }
        out.u32(names.count)
        for name in names { out.string(name) }
        out.data.append(body.data)
        return out.data
    }

    init(cache data: Data) throws {
        var input = CacheReader(data: data)
        guard try input.raw(Self.magic.count) == Self.magic, try input.u8() == Self.format else {
            throw CacheReader.Invalid()
        }
        let zone = try input.string()
        let identifier = try input.string()
        guard let timeZone = TimeZone(identifier: zone),
            let kind = [Calendar.Identifier.gregorian, .iso8601].first(where: {
                String(describing: $0) == identifier
            })
        else { throw CacheReader.Invalid() }
        var calendar = Calendar(identifier: kind)
        calendar.timeZone = timeZone
        self.init()
        self.calendar = calendar
        since = try input.date()
        folded = try input.date()
        let names = try (0..<input.count(minimum: 2)).map { _ in try input.string() }
        func model() throws -> String {
            let index = Int(try input.u32())
            guard names.indices.contains(index) else { throw CacheReader.Invalid() }
            return names[index]
        }
        func cell() throws -> UsageCell {
            UsageCell(
                hour: try input.date(), session: try input.u64(), model: try model(),
                source: try input.enumeration(),
                speed: try input.enumeration())
        }
        let now = Date()
        for _ in 0..<(try input.count(minimum: 64)) {
            let id = UsageFileID(device: try input.u64(), inode: try input.u64())
            let version = UsageVersion(
                id: id, size: try input.i64(), modified: try input.i64(), nanoseconds: try input.i64())
            let cursor = UsageCursor(offset: try input.i64(), guardHash: try input.bytes())
            let resumable = try input.bool()
            let provider: AgentProvider = try input.u8() == 0 ? .codex : .claude
            let session = try input.u64()
            let source: UsageSource = try input.enumeration()
            let hasMetadata = try input.bool()
            let hasLocalSettings = try input.bool()
            let current: String? = try input.bool() ? try model() : nil
            let speed: UsageSpeed = try input.enumeration()
            let skipped = Int(try input.i64())
            let fork: UsageFork? =
                try input.bool()
                ? UsageFork(
                    parent: try input.u64(), created: try input.optionalDate(), copied: try input.bool(),
                    restored: try input.bool() ? try input.tokens() : nil) : nil
            let observed = try input.date()
            let next = try input.date()
            let windows = try (0..<input.count(minimum: 32)).map { _ in
                let reading = try input.reading()
                return CodexLimit(
                    windowMinutes: reading.windowMinutes, usedPercent: reading.usedPercent,
                    resetsAt: reading.resetsAt, observedAt: reading.observedAt)
            }
            let history = try (0..<input.count(minimum: 32)).map { _ in try input.reading() }
            let hits = try (0..<input.count(minimum: 20)).map { _ in
                ClaudeLimitHit(name: try input.string(), hitAt: try input.date(), resetsAt: try input.date())
            }
            let log = UsageLog(
                provider: provider, now: now, session: session, source: source, fork: fork,
                hasMetadata: hasMetadata, hasLocalSettings: hasLocalSettings, model: current, speed: speed,
                limits: UsageLimits(observed: observed, next: next, windows: windows, history: history),
                hits: hits,
                skipped: skipped)
            var ledger = UsageLedger()
            ledger.future = try input.optionalDate()
            ledger.lastEvent = try input.optionalDate()
            ledger.started = try input.bool()
            ledger.previous = try input.tokens()
            ledger.checkingPrefix = try input.bool()
            ledger.stopped = try input.bool()
            ledger.lastTime = try input.optionalDate()
            for _ in 0..<(try input.count(minimum: 24)) {
                ledger.sameTime.insert(
                    CodexCounter(
                        TokenCounts(input: try input.i64(), cached: try input.i64(), output: try input.i64())))
            }
            ledger.unresolved = Int(try input.i64())
            for _ in 0..<(try input.count(minimum: 8)) { ledger.claimed.insert(try input.u64()) }
            for _ in 0..<(try input.count(minimum: 8)) { ledger.deferred.insert(try input.u64()) }
            for _ in 0..<(try input.count(minimum: 48)) {
                let key = try input.u64()
                let entry = UsageLedger.Recent(
                    cell: try cell(), tokens: try input.tokens(), time: try input.date())
                ledger.recent[key] = entry
                ledger.order.append(key)
            }
            for _ in 0..<(try input.count(minimum: 48)) {
                let key = try cell()
                let tokens = try input.tokens()
                let requests = Int(try input.i64())
                guard requests >= 0 else { throw CacheReader.Invalid() }
                ledger.cells[key] = UsageAmount(tokens: tokens, requests: requests)
            }
            guard files[id] == nil else { throw CacheReader.Invalid() }
            files[id] = UsageFile(
                version: version, cursor: cursor, resumable: resumable, log: log, ledger: ledger)
        }
        guard input.atEnd else { throw CacheReader.Invalid() }
    }
}

private struct CacheWriter {
    var data = Data()

    mutating func u8(_ value: UInt8) { data.append(value) }
    mutating func bool(_ value: Bool) { u8(value ? 1 : 0) }
    mutating func u32(_ value: Int) { u32(UInt32(value)) }
    mutating func u32(_ value: UInt32) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    mutating func u64(_ value: UInt64) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    mutating func i64(_ value: Int64) { u64(UInt64(bitPattern: value)) }
    mutating func date(_ value: Date) { u64(value.timeIntervalSinceReferenceDate.bitPattern) }
    mutating func optionalDate(_ value: Date?) { optional(value) { $0.date($1) } }
    mutating func bytes(_ value: Data) {
        u32(value.count)
        data.append(value)
    }
    mutating func string(_ value: String) { bytes(Data(value.utf8)) }
    mutating func enumeration<T: CaseIterable & Equatable>(_ value: T) {
        u8(UInt8(Array(T.allCases).firstIndex(of: value) ?? 0))
    }
    mutating func optional<T>(_ value: T?, _ write: (inout Self, T) -> Void) {
        bool(value != nil)
        if let value { write(&self, value) }
    }
    mutating func tokens(_ value: TokenCounts) {
        for part in [value.input, value.cached, value.write5m, value.write1h, value.output] { i64(part) }
    }
    mutating func reading(_ value: LimitReading) {
        i64(Int64(value.windowMinutes))
        u64(value.usedPercent.bitPattern)
        date(value.resetsAt)
        date(value.observedAt)
    }
}

private struct CacheReader {
    struct Invalid: Error {}
    let data: Data
    var offset = 0

    init(data: Data) {
        self.data = data
        offset = data.startIndex
    }

    var atEnd: Bool { offset == data.endIndex }

    mutating func raw(_ count: Int) throws -> Data {
        guard count >= 0, data.endIndex - offset >= count else { throw Invalid() }
        defer { offset += count }
        return data[offset..<offset + count]
    }

    private mutating func integer<T: FixedWidthInteger>(_: T.Type) throws -> T {
        let bytes = try raw(MemoryLayout<T>.size)
        var value = T.zero
        withUnsafeMutableBytes(of: &value) { $0.copyBytes(from: bytes) }
        return T(littleEndian: value)
    }

    mutating func u8() throws -> UInt8 { try integer(UInt8.self) }
    mutating func bool() throws -> Bool {
        switch try u8() {
        case 0: false
        case 1: true
        default: throw Invalid()
        }
    }
    mutating func u32() throws -> UInt32 { try integer(UInt32.self) }
    mutating func u64() throws -> UInt64 { try integer(UInt64.self) }
    mutating func i64() throws -> Int64 { try integer(Int64.self) }

    /// A count of items, each at least `minimum` bytes, that must fit in what's left.
    mutating func count(minimum: Int) throws -> Int {
        let value = Int(try u32())
        guard value <= (data.endIndex - offset) / max(1, minimum) else { throw Invalid() }
        return value
    }

    mutating func date() throws -> Date {
        let value = Double(bitPattern: try u64())
        guard value.isFinite else { throw Invalid() }
        return Date(timeIntervalSinceReferenceDate: value)
    }
    mutating func optionalDate() throws -> Date? { try bool() ? try date() : nil }
    mutating func bytes() throws -> Data { try raw(try count(minimum: 1)) }
    mutating func string() throws -> String {
        guard let value = String(data: try bytes(), encoding: .utf8) else { throw Invalid() }
        return value
    }
    mutating func enumeration<T: CaseIterable>() throws -> T {
        let all = Array(T.allCases)
        let index = Int(try u8())
        guard all.indices.contains(index) else { throw Invalid() }
        return all[index]
    }
    mutating func tokens() throws -> TokenCounts {
        TokenCounts(
            input: try i64(), cached: try i64(), write5m: try i64(), write1h: try i64(), output: try i64())
    }
    mutating func reading() throws -> LimitReading {
        let minutes = Int(try i64())
        let used = Double(bitPattern: try u64())
        guard minutes > 0, used.isFinite else { throw Invalid() }
        return LimitReading(
            windowMinutes: minutes, usedPercent: used, resetsAt: try date(), observedAt: try date())
    }
}
