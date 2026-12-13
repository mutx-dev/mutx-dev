import Foundation
import MUTXCore

/// Local usage totals for the command line and MCP, with the person's own model rates.
struct HeadlessUsage: Sendable {
    var snapshot: UsageSnapshot
    var rates: [String: ModelRate] = [:]
}

extension HeadlessEnvironment {
    /// Nil unless the person turned usage reading on in the app. Shares the app's defaults and cache.
    static func readUsage() async throws -> HeadlessUsage? {
        let defaults = UserDefaults.standard
        let options = defaults.data(forKey: "monitor.options").flatMap {
            try? JSONDecoder().decode(MonitorOptions.self, from: $0)
        }
        guard options?.usage == true else { return nil }
        let rates =
            defaults.data(forKey: "monitor.rates").flatMap {
                try? JSONDecoder().decode([String: ModelRate].self, from: $0)
            } ?? [:]
        return HeadlessUsage(snapshot: try await UsageReader().read(), rates: rates)
    }
}

extension TimeRange {
    static let names: [(String, TimeRange)] = [
        ("24h", .hours), ("7d", .week), ("30d", .month), ("90d", .quarter),
    ]

    init?(name: String) {
        guard let match = Self.names.first(where: { $0.0 == name }) else { return nil }
        self = match.1
    }

    var name: String { Self.names.first { $0.1 == self }?.0 ?? "90d" }
}

extension Tidier {
    /// Token counts, an API list-price estimate and limits from local logs. Counts and model names only.
    func usage(range: TimeRange) async -> HeadlessReport {
        let input: HeadlessUsage?
        do {
            input = try await environment.usage()
        } catch {
            return .failure("Couldn’t read local usage. \(error.localizedDescription)")
        }
        guard let input else {
            return .failure(
                "Usage reading is off. Turn it on in MUTX under Usage to read local Codex and Claude Code logs.",
                code: HeadlessReport.refused)
        }
        let snapshot = input.snapshot
        let now = environment.now()
        let report = UsageReport(snapshot: snapshot, range: range, rates: UsageRates(overrides: input.rates))
        let total = report.total
        func usd(_ value: Double?) -> Any { value.map { ($0 * 100).rounded() / 100 as Any } ?? NSNull() }
        func row(_ total: UsageTotal) -> [String: Any] {
            ["tokens": total.tokens.total, "estimateUSD": usd(total.estimate), "sessions": total.count]
        }
        func ranked<Key>(_ totals: [Key: UsageTotal]) -> [(Key, UsageTotal)] {
            totals.sorted { $0.value.tokens.total > $1.value.tokens.total }
        }
        let current = snapshot.codexLimits.filter { $0.isCurrent(at: now) }
        let windows = CodexLimit.effective(current)
        let hits = ClaudeLimitHit.current(snapshot.claudeLimits, at: now)
        let models = ranked(report.byModel)
        let object: [String: Any] = [
            "range": range.name,
            "from": report.dates.first.map(Self.stamp) ?? NSNull(),
            "scannedAt": Self.stamp(snapshot.scannedAt),
            "estimateUSD": usd(total.estimate),
            "estimateNote":
                "API list prices checked \(UsageRates.checkedOn), applied to local token counts. Not a bill.",
            "unpricedTokens": total.unpriced,
            "cacheSavingsUSD": usd(total.estimate == nil ? nil : total.cost.cacheSavings),
            "fastPremiumUSD": usd(total.estimate == nil ? nil : total.cost.premium),
            "tokens": [
                "input": total.tokens.input, "cachedInput": total.tokens.cached,
                "cacheWrite5m": total.tokens.write5m, "cacheWrite1h": total.tokens.write1h,
                "output": total.tokens.output, "total": total.tokens.total,
            ],
            "sessions": total.count,
            "requests": total.requests,
            "providers": ranked(report.byProvider).map { provider, value in
                row(value).merging(["provider": provider.rawValue]) { $1 }
            },
            "models": models.map { model, value in
                row(value).merging(["provider": model.provider.rawValue, "model": model.name]) { $1 }
            },
            "sources": ranked(report.bySource).map { source, value in
                row(value).merging(["source": source.rawValue]) { $1 }
            },
            "limits": [
                "codex": windows.map { window in
                    [
                        "windowMinutes": window.windowMinutes, "usedPercent": window.usedPercent,
                        "resetsAt": Self.stamp(window.resetsAt), "observedAt": Self.stamp(window.observedAt),
                        "blocked": !current.contains(window),
                    ] as [String: Any]
                },
                "claude": hits.map {
                    ["name": $0.name, "hitAt": Self.stamp($0.hitAt), "resetsAt": Self.stamp($0.resetsAt)]
                },
            ],
            "skippedFiles": snapshot.skippedFiles,
            "skippedRecords": snapshot.skippedRecords,
        ]
        var lines = [
            "Usage, last \(range.name), as of \(Self.stamp(snapshot.scannedAt))",
            "Estimate\t\(Readout.usd(total.estimate)) at API list prices, not a bill"
                + (total.unpriced > 0 ? " · \(Readout.tokens(total.unpriced)) tokens unpriced" : ""),
            "Tokens\t\(Readout.tokens(total.tokens.total)) processed · \(Readout.tokens(total.tokens.cached)) cached input · "
                + "\(Readout.tokens(total.tokens.output)) output",
            "Sessions\t\(total.count)",
        ]
        for (provider, value) in ranked(report.byProvider) {
            lines.append(
                "\(provider.name)\t\(Readout.usd(value.estimate)) · \(Readout.tokens(value.tokens.total)) tokens · "
                    + "\(value.count) sessions")
        }
        for (model, value) in models.prefix(5) {
            lines.append(
                "  \(model.name)\t\(Readout.usd(value.estimate)) · \(Readout.tokens(value.tokens.total)) tokens"
            )
        }
        for window in windows {
            let blocked = !current.contains(window)
            lines.append(
                "Codex \(window.label) limit\t\(Int(window.usedPercent.rounded()))% used · resets "
                    + Self.stamp(window.resetsAt) + (blocked ? " · blocked by the weekly limit" : ""))
        }
        for hit in hits {
            lines.append("Claude \(hit.name) limit\treached · resets \(Self.stamp(hit.resetsAt))")
        }
        if snapshot.isPartial {
            lines.append(
                "Partial\t\(snapshot.skippedFiles) files and \(snapshot.skippedRecords) records couldn’t be counted"
            )
        }
        return HeadlessReport(
            code: total.tokens.total == 0 ? HeadlessReport.nothing : HeadlessReport.done, object: object,
            text: lines.joined(separator: "\n"))
    }
}
