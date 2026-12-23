import Foundation
import MUTXCore
import Testing

@Suite(.attended) struct UsageRatesTests {
    private let rates = UsageRates()

    @Test func codexChargesFreshAndCachedInputOnce() throws {
        let tokens = TokenCounts(input: 2_000, cached: 9_000, output: 100)
        let cost = try #require(rates.estimate(provider: .codex, model: "gpt-5.3-codex", tokens: tokens))
        #expect(abs(cost - 0.006475) <= 1e-12)
        #expect(rates.rate(provider: .codex, model: "gpt-6.2-sol")?.cached == 0.1)
        #expect(rates.rate(provider: .codex, model: "gpt-6-sol")?.cached == 0.2)
    }

    @Test func claudeChargesBothCacheDurationsAtTheirOwnRates() throws {
        let tokens = TokenCounts(input: 1_000, cached: 2_000, write5m: 3_000, write1h: 4_000, output: 500)
        let cost = try #require(rates.estimate(provider: .claude, model: "claude-opus-5-5", tokens: tokens))
        #expect(abs(cost - 0.0614) <= 1e-12)
        #expect(rates.rate(provider: .claude, model: "claude-fable-5-2")?.cached == 0.2)
        #expect(rates.rate(provider: .claude, model: "claude-haiku-4-5-20251001")?.write5m == 1.25)
    }

    @Test func unknownModelsProvidersAndDurationsStayUnpriced() {
        let model = "gpt-5.6-sol"
        #expect(rates.rate(provider: .claude, model: model) == nil)
        #expect(rates.rate(provider: .codex, model: model + "-preview") == nil)
        #expect(rates.rate(provider: .claude, model: "claude-opus-4-5-20990101") == nil)
        #expect(rates.estimate(provider: .codex, model: "unknown", tokens: .init()) == nil)
        #expect(rates.estimate(provider: .codex, model: model, tokens: .init(write5m: 1)) == nil)
        #expect(rates.estimate(provider: .codex, model: model, tokens: .init(write1h: 1)) == nil)
        #expect(rates.estimate(provider: .codex, model: model, tokens: .init()) == 0)
    }

    @Test func overridesRoundTripAndApplyOnlyToAnExactPair() throws {
        let custom = ModelRate(input: 1, cached: 2, write5m: 3, write1h: 4, output: 5)
        let overrides = [
            UsageRates.key(provider: .claude, model: "future"): custom,
            UsageRates.key(provider: .codex, model: "gpt-5.4"): custom,
        ]
        let data = try JSONEncoder().encode(overrides)
        let local = UsageRates(overrides: try JSONDecoder().decode([String: ModelRate].self, from: data))
        let tokens = TokenCounts(input: 1, cached: 2, write5m: 3, write1h: 4, output: 5)
        let cost = try #require(local.estimate(provider: .claude, model: "future", tokens: tokens))
        #expect(abs(cost - 0.000055) <= 1e-12)
        #expect(local.rate(provider: .codex, model: "gpt-5.4") == custom)
        #expect(local.rate(provider: .codex, model: "future") == nil)
        #expect(local.rate(provider: .claude, model: "future-2") == nil)
    }

    @Test func invalidCountsAndRatesNeverProduceACharge() {
        let model = "gpt-5.4"
        let key = UsageRates.key(provider: .codex, model: model)
        #expect(rates.estimate(provider: .codex, model: model, tokens: .init(cached: -1)) == nil)
        for invalid in [-1, Double.nan, Double.infinity] {
            let custom = ModelRate(input: 1, cached: 2, write1h: invalid, output: 3)
            #expect(!custom.isValid)
            #expect(UsageRates(overrides: [key: custom]).rate(provider: .codex, model: model) == nil)
        }
        let huge = ModelRate(input: .greatestFiniteMagnitude, cached: 0, output: 0)
        let local = UsageRates(overrides: [key: huge])
        #expect(local.estimate(provider: .codex, model: model, tokens: .init(input: .max)) == nil)
    }
}
