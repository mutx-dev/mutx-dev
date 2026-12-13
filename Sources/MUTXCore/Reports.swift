import Foundation

package enum TimeRange: Int, CaseIterable, Sendable {
    case hours = 1, week = 7, month = 30, quarter = 90

    package func bins(ending now: Date, calendar: Calendar = .current) -> [Date] {
        let hourly = self == .hours
        let unit: Calendar.Component = hourly ? .hour : .day
        let end = calendar.dateInterval(of: unit, for: now)?.start ?? now
        let count = hourly ? 24 : rawValue
        return (1...count).compactMap { calendar.date(byAdding: unit, value: $0 - count, to: end) }
    }
}

package struct UsageModel: Identifiable, Hashable, Sendable {
    package let provider: AgentProvider
    package let name: String
    package var id: String { UsageRates.key(provider: provider, model: name) }
}

package struct UsageTotal: Sendable {
    package private(set) var tokens = TokenCounts()
    package private(set) var unpriced: Int64 = 0
    package private(set) var dollars = 0.0
    /// The priced share split by token type, with cache savings and the Fast mode premium.
    package private(set) var cost = UsageCost()
    package private(set) var requests = 0
    /// The Fast mode share of `tokens`.
    package private(set) var fastTokens = TokenCounts()
    private var sessions: Set<String> = []

    package init() {}

    package var count: Int { sessions.count }
    package var estimate: Double? { unpriced < tokens.total && dollars.isFinite ? dollars : nil }
    /// The share of tokens without a price, from 0 to 1.
    package var unpricedShare: Double { tokens.total > 0 ? Double(unpriced) / Double(tokens.total) : 0 }
    /// Cache reads over all input. Cache writes count as misses.
    package var cacheHitRate: Double? {
        let input = tokens.input + tokens.cached + tokens.writes
        return input > 0 ? Double(tokens.cached) / Double(input) : nil
    }
    /// USD per million priced tokens.
    package var perMillion: Double? {
        let priced = tokens.total - unpriced
        guard priced > 0, let estimate else { return nil }
        return estimate / Double(priced) * 1_000_000
    }

    fileprivate mutating func add(_ sample: UsageSample, cost price: UsageCost?) {
        tokens += sample.tokens
        requests += sample.requests
        if sample.speed == .fast { fastTokens += sample.tokens }
        sessions.insert(sample.provider.rawValue + ":" + sample.session)
        if let price, (dollars + price.total).isFinite {
            dollars += price.total
            cost += price
        } else {
            unpriced = min(tokens.total - sample.tokens.total, unpriced) + sample.tokens.total
        }
    }
}

package struct UsageReport: Sendable {
    package private(set) var total = UsageTotal()
    package private(set) var byModel = [UsageModel: UsageTotal]()
    package private(set) var byProvider = [AgentProvider: UsageTotal]()
    package private(set) var bySource = [UsageSource: UsageTotal]()
    package private(set) var bySpeed = [UsageSpeed: UsageTotal]()
    package private(set) var byDate = [Date: UsageTotal]()
    package private(set) var series = [AgentProvider: [Date: UsageTotal]]()
    /// Per model and date, for the model detail view.
    package private(set) var modelSeries = [UsageModel: [Date: UsageTotal]]()
    package let dates: [Date]

    package init(
        snapshot: UsageSnapshot, range: TimeRange, source: AgentProvider? = nil,
        sources: Set<UsageSource>? = nil,
        rates: UsageRates = .init(), calendar: Calendar = .current
    ) {
        dates = range.bins(ending: snapshot.scannedAt, calendar: calendar)
        guard let start = dates.first else { return }
        for sample in snapshot.samples {
            guard source == nil || sample.provider == source, sources?.contains(sample.source) != false,
                sample.hour >= start, sample.hour <= snapshot.scannedAt, sample.tokens.total > 0
            else { continue }
            let model = UsageModel(provider: sample.provider, name: sample.model)
            let price = rates.cost(
                provider: sample.provider, model: sample.model, tokens: sample.tokens, speed: sample.speed)
            let date = range == .hours ? sample.hour : calendar.startOfDay(for: sample.hour)
            total.add(sample, cost: price)
            byModel[model, default: UsageTotal()].add(sample, cost: price)
            byProvider[sample.provider, default: UsageTotal()].add(sample, cost: price)
            bySource[sample.source, default: UsageTotal()].add(sample, cost: price)
            bySpeed[sample.speed, default: UsageTotal()].add(sample, cost: price)
            byDate[date, default: UsageTotal()].add(sample, cost: price)
            series[sample.provider, default: [:]][date, default: UsageTotal()].add(sample, cost: price)
            modelSeries[model, default: [:]][date, default: UsageTotal()].add(sample, cost: price)
        }
    }
}
