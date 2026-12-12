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
}

/// Keep a single coherent report. A missing window may reflect a different account or plan.
struct UsageLimits {
    private var observed = Date.distantPast
    private var next = Date.distantFuture
    private var windows = [CodexLimit]()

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
    }

    mutating func merge(_ other: Self) {
        select(other.windows, at: other.observed)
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
