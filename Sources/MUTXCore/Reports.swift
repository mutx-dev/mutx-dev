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
    private var sessions: Set<String> = []

    package var count: Int { sessions.count }
    package var estimate: Double? { unpriced < tokens.total && dollars.isFinite ? dollars : nil }

    fileprivate mutating func add(_ sample: UsageSample, price: Double?) {
        tokens += sample.tokens
        sessions.insert(sample.provider.rawValue + ":" + sample.session)
        if let price, (dollars + price).isFinite {
            dollars += price
        } else {
            unpriced = min(tokens.total - sample.tokens.total, unpriced) + sample.tokens.total
        }
    }
}

package struct UsageReport: Sendable {
    package private(set) var total = UsageTotal()
    package private(set) var byModel = [UsageModel: UsageTotal]()
    package private(set) var byProvider = [AgentProvider: UsageTotal]()
    package private(set) var byDate = [Date: UsageTotal]()
    package private(set) var series = [AgentProvider: [Date: UsageTotal]]()
    package let dates: [Date]

    package init(
        snapshot: UsageSnapshot, range: TimeRange, source: AgentProvider? = nil,
        rates: UsageRates = .init(), calendar: Calendar = .current
    ) {
        dates = range.bins(ending: snapshot.scannedAt, calendar: calendar)
        guard let start = dates.first else { return }
        for sample in snapshot.samples {
            guard (source == nil || sample.provider == source),
                sample.hour >= start, sample.hour <= snapshot.scannedAt, sample.tokens.total > 0
            else { continue }
            let model = UsageModel(provider: sample.provider, name: sample.model)
            let price = rates.estimate(provider: sample.provider, model: sample.model, tokens: sample.tokens)
            let date = range == .hours ? sample.hour : calendar.startOfDay(for: sample.hour)
            total.add(sample, price: price)
            byModel[model, default: UsageTotal()].add(sample, price: price)
            byProvider[sample.provider, default: UsageTotal()].add(sample, price: price)
            byDate[date, default: UsageTotal()].add(sample, price: price)
            series[sample.provider, default: [:]][date, default: UsageTotal()].add(sample, price: price)
        }
    }
}
