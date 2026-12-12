import Foundation

/// A limit observed in a local Codex transcript. The server may report more than 100 percent used.
public struct CodexLimit: Equatable, Sendable {
    public let windowMinutes: Int
    public let usedPercent: Double
    public let resetsAt: Date
    public let observedAt: Date

    public init(windowMinutes: Int, usedPercent: Double, resetsAt: Date, observedAt: Date) {
        self.windowMinutes = windowMinutes
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
        self.observedAt = observedAt
    }

    /// The share of the window that has passed, from 0 to 1.
    public func elapsed(at now: Date) -> Double {
        let length = Double(windowMinutes) * 60
        guard length > 0 else { return 0 }
        return min(1, max(0, 1 - resetsAt.timeIntervalSince(now) / length))
    }

    /// Percentage points used beyond even spending. Above 5 is ahead of pace, below −5 is under.
    public func pace(at now: Date) -> Double { usedPercent - elapsed(at: now) * 100 }

    /// A full longer window blocks every shorter one until it resets, whatever the shorter one reports.
    public static func effective(_ limits: [CodexLimit]) -> [CodexLimit] {
        guard
            let blocking = limits.filter({ $0.usedPercent >= 100 }).max(by: {
                $0.windowMinutes < $1.windowMinutes
            })
        else { return limits }
        return limits.map { limit in
            guard limit.windowMinutes < blocking.windowMinutes, limit.resetsAt < blocking.resetsAt else {
                return limit
            }
            return CodexLimit(
                windowMinutes: limit.windowMinutes, usedPercent: max(100, limit.usedPercent),
                resetsAt: blocking.resetsAt, observedAt: limit.observedAt)
        }
    }
}

/// One reading of a window, kept so a bar never moves backwards and a run-out time can be fitted.
public struct LimitReading: Equatable, Sendable {
    public let windowMinutes: Int
    public let usedPercent: Double
    public let resetsAt: Date
    public let observedAt: Date
}

/// When a window runs out at the current rate, fitted by least squares over the window's readings.
public struct LimitForecast: Equatable, Sendable {
    /// The highest reading in this window. Parallel sessions can report out of order.
    public let peakPercent: Double
    /// Nil when the window is safe until its reset at the current rate.
    public let runsOutAt: Date?
    /// Percentage points per hour.
    public let rate: Double?

    public init(limit: CodexLimit, readings: [LimitReading], now: Date) {
        let window = readings.filter {
            $0.windowMinutes == limit.windowMinutes && abs($0.resetsAt.timeIntervalSince(limit.resetsAt)) <= 120
                && $0.observedAt <= now
        }
        let peak = window.map(\.usedPercent).max().map { max($0, limit.usedPercent) } ?? limit.usedPercent
        peakPercent = peak
        var points = [(x: Double, y: Double)]()
        var running = -Double.infinity
        for reading in window.sorted(by: { $0.observedAt < $1.observedAt }) {
            running = max(running, reading.usedPercent)
            points.append((reading.observedAt.timeIntervalSince(limit.resetsAt) / 3600, running))
        }
        guard points.count >= 2, peak < 100 else {
            rate = nil
            runsOutAt = peak >= 100 ? limit.observedAt : nil
            return
        }
        let n = Double(points.count)
        let meanX = points.map(\.x).reduce(0, +) / n
        let meanY = points.map(\.y).reduce(0, +) / n
        let spread = points.map { ($0.x - meanX) * ($0.x - meanX) }.reduce(0, +)
        guard spread > 0 else {
            rate = nil
            runsOutAt = nil
            return
        }
        let slope = points.map { ($0.x - meanX) * ($0.y - meanY) }.reduce(0, +) / spread
        rate = slope
        guard slope > 0.01 else {
            runsOutAt = nil
            return
        }
        let hours = (100 - peak) / slope
        let date = max(now, limit.observedAt).addingTimeInterval(hours * 3600)
        runsOutAt = date < limit.resetsAt ? date : nil
    }
}

/// A Claude subscription limit hit, parsed from a local 429 line such as
/// "You've hit your 5-hour limit · resets 12:30am (Europe/Rome)".
public struct ClaudeLimitHit: Equatable, Sendable {
    public let name: String
    public let hitAt: Date
    public let resetsAt: Date

    public init(name: String, hitAt: Date, resetsAt: Date) {
        self.name = name
        self.hitAt = hitAt
        self.resetsAt = resetsAt
    }

    /// Resolves the reset in the IANA zone in parentheses: the next occurrence after the line's time.
    /// A repeated hour at a daylight-saving change resolves to the later instant.
    public static func parse(_ text: String, at time: Date) -> ClaudeLimitHit? {
        let pattern =
            /You(?:'|’)ve hit your (.{1,40}?) limit · resets (.{1,40}?) \(([A-Za-z_]{1,32}(?:\/[A-Za-z0-9_+\-]{1,32}){0,2})\)/
        guard let match = text.firstMatch(of: pattern),
            let zone = TimeZone(identifier: String(match.3))
        else { return nil }
        let name = String(match.1)
        guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == " " || $0 == "." }) else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        calendar.locale = Locale(identifier: "en_US_POSIX")
        let clock = /(?:([A-Z][a-z]{2}) (\d{1,2}) at )?(\d{1,2})(?::(\d{2}))? ?(am|pm)/
        guard let when = String(match.2).wholeMatch(of: clock), let hour12 = Int(when.3),
            (1...12).contains(hour12)
        else { return nil }
        let minute = when.4.flatMap { Int($0) } ?? 0
        guard (0..<60).contains(minute) else { return nil }
        var parts = DateComponents()
        parts.hour = hour12 % 12 + (when.5 == "pm" ? 12 : 0)
        parts.minute = minute
        parts.second = 0
        if let month = when.1 {
            let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
            guard let index = months.firstIndex(of: String(month)), let day = when.2.flatMap({ Int($0) }) else {
                return nil
            }
            parts.month = index + 1
            parts.day = day
        }
        // The message shows minutes, so a reset in the current minute has already been rounded up.
        let anchor = time.addingTimeInterval(-60)
        guard
            let reset = calendar.nextDate(
                after: anchor, matching: parts, matchingPolicy: .nextTime, repeatedTimePolicy: .last,
                direction: .forward),
            reset.timeIntervalSince(time) < 400 * 86_400
        else { return nil }
        return ClaudeLimitHit(name: name, hitAt: time, resetsAt: reset)
    }

    /// The newest hit per limit, while its reset is still ahead.
    public static func current(_ hits: [ClaudeLimitHit], at now: Date) -> [ClaudeLimitHit] {
        var newest = [String: ClaudeLimitHit]()
        for hit in hits where hit.hitAt <= now {
            if let earlier = newest[hit.name], earlier.hitAt >= hit.hitAt { continue }
            newest[hit.name] = hit
        }
        return newest.values.filter { $0.resetsAt > now }.sorted {
            ($0.resetsAt, $0.name) < ($1.resetsAt, $1.name)
        }
    }
}

/// Keep a single coherent report. A missing window may reflect a different account or plan.
struct UsageLimits {
    private(set) var observed = Date.distantPast
    private(set) var next = Date.distantFuture
    private(set) var windows = [CodexLimit]()
    /// Readings for the windows of the latest report, so bars can stay monotonic and run-out can be fitted.
    private(set) var history = [LimitReading]()

    init() {}

    init(observed: Date, next: Date, windows: [CodexLimit], history: [LimitReading]) {
        self.observed = observed
        self.next = next
        self.windows = windows
        self.history = history
    }

    func covers(_ now: Date) -> Bool {
        observed <= now && now < next
    }

    mutating func observe(_ report: Report, at time: Date, now: Date) {
        guard time >= observed, !report.windows.isEmpty else { return }
        guard time <= now else {
            next = min(next, time)
            return
        }
        var values = [CodexLimit]()
        for window in report.windows {
            let reset = Date(timeIntervalSince1970: Double(window.resets_at))
            let remaining = reset.timeIntervalSince(time)
            guard window.used_percent.isFinite, window.used_percent >= 0, window.window_minutes > 0,
                remaining > 0, remaining <= Double(window.window_minutes) * 60 + 60,
                !values.contains(where: { $0.windowMinutes == window.window_minutes })
            else { continue }
            values.append(
                CodexLimit(
                    windowMinutes: window.window_minutes, usedPercent: window.used_percent, resetsAt: reset,
                    observedAt: time))
        }
        guard !values.isEmpty else { return }
        select(values.sorted { $0.windowMinutes < $1.windowMinutes }, at: time)
        record(values)
    }

    mutating func merge(_ other: Self) {
        select(other.windows, at: other.observed)
        record(other.history)
    }

    private mutating func record(_ readings: [LimitReading]) {
        history += readings
        prune()
    }

    private mutating func record(_ values: [CodexLimit]) {
        record(
            values.map {
                LimitReading(
                    windowMinutes: $0.windowMinutes, usedPercent: $0.usedPercent, resetsAt: $0.resetsAt,
                    observedAt: $0.observedAt)
            })
    }

    /// Only readings from the current windows matter, and a few hundred are plenty for a fit.
    private mutating func prune() {
        let current = windows
        history.removeAll { reading in
            !current.contains {
                $0.windowMinutes == reading.windowMinutes
                    && abs($0.resetsAt.timeIntervalSince(reading.resetsAt)) <= 120
            }
        }
        if history.count > 256 {
            history.sort { $0.observedAt < $1.observedAt }
            history.removeFirst(history.count - 256)
        }
    }

    private mutating func select(_ values: [CodexLimit], at time: Date) {
        if time > observed {
            observed = time
            windows = values
        } else if time == observed, values != windows {
            // Conflicting reports with identical timestamps have no reliable ordering.
            windows = []
        }
    }

    func current(at now: Date) -> [CodexLimit] {
        guard observed <= now, now.timeIntervalSince(observed) < 24 * 3600 else { return [] }
        return windows.filter { now < $0.resetsAt }
    }

    struct Report: Decodable {
        private enum Key: CodingKey { case limit_id, limit_name, normal_model_slug, primary, secondary }
        struct Window: Decodable {
            let window_minutes: Int
            let used_percent: Double
            let resets_at: Int64
        }
        let windows: [Window]

        // A malformed optional limit must never invalidate a token counter on the same row.
        init(from decoder: Decoder) {
            do {
                let fields = try decoder.container(keyedBy: Key.self)
                let id = try fields.decodeIfPresent(String.self, forKey: .limit_id)
                let name = try fields.decodeIfPresent(String.self, forKey: .limit_name)
                // Older standard-limit records predate named buckets.
                let alias = try fields.decodeIfPresent(String.self, forKey: .normal_model_slug)
                guard (id ?? name?.lowercased() ?? "codex") == "codex", id != nil || alias == nil else {
                    windows = []
                    return
                }
                windows = [Key.primary, .secondary].compactMap { try? fields.decode(Window.self, forKey: $0) }
            } catch {
                windows = []
            }
        }
    }
}
