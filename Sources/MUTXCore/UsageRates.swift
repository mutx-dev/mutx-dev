/// USD per million tokens. A missing cache-write rate means the duration is unsupported.
/// `fast` multiplies every rate for Fast mode (Codex's former priority tier); nil means fast use is unpriced.
public struct ModelRate: Codable, Equatable, Sendable {
    public var input: Double
    public var cached: Double
    public var write5m: Double?
    public var write1h: Double?
    public var output: Double
    public var fast: Double?

    public init(
        input: Double, cached: Double, write5m: Double? = nil, write1h: Double? = nil, output: Double,
        fast: Double? = nil
    ) {
        self.input = input
        self.cached = cached
        self.write5m = write5m
        self.write1h = write1h
        self.output = output
        self.fast = fast
    }

    public var isValid: Bool {
        [input, cached, write5m ?? 0, write1h ?? 0, output, fast ?? 1].allSatisfy { $0.isFinite && $0 >= 0 }
    }
}

/// One estimate split by token type. Cache writes combine both lifetimes.
public struct UsageCost: Equatable, Sendable {
    public var input = 0.0
    public var cacheRead = 0.0
    public var cacheWrite = 0.0
    public var output = 0.0
    /// What cached input would have cost as fresh input, less what it cost.
    public var cacheSavings = 0.0
    /// The cost above the standard rate for Fast mode.
    public var premium = 0.0

    public init() {}

    public var total: Double { input + cacheRead + cacheWrite + output }

    public static func += (lhs: inout UsageCost, rhs: UsageCost) {
        lhs.input += rhs.input
        lhs.cacheRead += rhs.cacheRead
        lhs.cacheWrite += rhs.cacheWrite
        lhs.output += rhs.output
        lhs.cacheSavings += rhs.cacheSavings
        lhs.premium += rhs.premium
    }
}

/// Offline, standard short-context API comparison. Subscription charges and credits are outside this model.
public struct UsageRates: Sendable {
    public static let checkedOn = "2026-12-12"

    public static func source(for provider: AgentProvider) -> String {
        switch provider {
        case .codex: "https://developers.openai.com/api/docs/pricing"
        case .claude: "https://platform.claude.com/docs/en/about-claude/pricing"
        }
    }

    public static func key(provider: AgentProvider, model: String) -> String {
        "\(provider.rawValue):\(model)"
    }

    private let overrides: [String: ModelRate]

    public init(overrides: [String: ModelRate] = [:]) {
        self.overrides = overrides
    }

    public func rate(provider: AgentProvider, model: String) -> ModelRate? {
        guard !model.isEmpty else { return nil }
        if let custom = overrides[Self.key(provider: provider, model: model)] {
            return custom.isValid ? custom : nil
        }
        guard var rate = standard(provider: provider, model: model) else { return nil }
        switch provider {
        // Fast mode, formerly priority processing, is billed at twice every rate.
        case .codex: rate.fast = 2
        case .claude:
            if ["claude-fable-5-2", "claude-mythos-5-2", "claude-opus-5-5", "claude-opus-5"].contains(model) {
                rate.fast = 2
            }
        }
        return rate
    }

    private func standard(provider: AgentProvider, model: String) -> ModelRate? {
        switch provider {
        case .codex:
            return switch model {
            case "gpt-6.3-astra", "gpt-6.2-astra": .init(input: 8, cached: 0.4, output: 40)
            case "gpt-6-astra": .init(input: 10, cached: 1, output: 50)
            case "gpt-6.2-sol", "gpt-6.1-sol": .init(input: 2, cached: 0.1, output: 10)
            case "gpt-6-sol": .init(input: 2, cached: 0.2, output: 10)
            case "gpt-6.1-terra": .init(input: 1, cached: 0.05, output: 5)
            case "gpt-6-luna": .init(input: 0.1, cached: 0.01, output: 0.5)
            case "gpt-5.6-sol", "gpt-5.5": .init(input: 5, cached: 0.5, output: 30)
            case "gpt-5.6-terra": .init(input: 2, cached: 0.2, output: 12)
            case "gpt-5.6-luna": .init(input: 0.2, cached: 0.02, output: 1.2)
            case "gpt-5.4": .init(input: 2.5, cached: 0.25, output: 15)
            case "gpt-5.4-mini": .init(input: 0.75, cached: 0.075, output: 4.5)
            case "gpt-5.4-nano": .init(input: 0.2, cached: 0.02, output: 1.25)
            case "gpt-5.3-codex", "gpt-5.2-codex", "gpt-5.2": .init(input: 1.75, cached: 0.175, output: 14)
            case "gpt-5.1-codex-mini": .init(input: 0.25, cached: 0.025, output: 2)
            case "gpt-5.1-codex-max", "gpt-5.1-codex", "gpt-5.1", "gpt-5-codex":
                .init(input: 1.25, cached: 0.125, output: 10)
            default: nil
            }
        case .claude:
            return switch model {
            case "claude-fable-5-2", "claude-mythos-5-2":
                .init(input: 8, cached: 0.2, write5m: 10, write1h: 16, output: 40)
            case "claude-fable-5-1", "claude-mythos-5-1":
                .init(input: 10, cached: 0.25, write5m: 12.5, write1h: 20, output: 50)
            case "claude-fable-5", "claude-mythos-5":
                .init(input: 10, cached: 1, write5m: 12.5, write1h: 20, output: 50)
            case "claude-opus-5-5":
                .init(input: 4, cached: 0.2, write5m: 5, write1h: 8, output: 20)
            case "claude-opus-5", "claude-opus-4-8", "claude-opus-4-7", "claude-opus-4-6",
                "claude-opus-4-5", "claude-opus-4-5-20251101":
                .init(input: 5, cached: 0.5, write5m: 6.25, write1h: 10, output: 25)
            case "claude-sonnet-5-5":
                .init(input: 2, cached: 0.1, write5m: 2.5, write1h: 4, output: 10)
            case "claude-sonnet-5":
                .init(input: 2, cached: 0.2, write5m: 2.5, write1h: 4, output: 10)
            case "claude-sonnet-4-6", "claude-sonnet-4-5", "claude-sonnet-4-5-20250929",
                "claude-sonnet-4-20250514":
                .init(input: 3, cached: 0.3, write5m: 3.75, write1h: 6, output: 15)
            case "claude-haiku-5-5":
                .init(input: 0.1, cached: 0.01, write5m: 0.125, write1h: 0.2, output: 0.5)
            case "claude-haiku-4-5", "claude-haiku-4-5-20251001":
                .init(input: 1, cached: 0.1, write5m: 1.25, write1h: 2, output: 5)
            case "claude-opus-4-20250514", "claude-opus-4-1-20250805":
                .init(input: 15, cached: 1.5, write5m: 18.75, write1h: 30, output: 75)
            default: nil
            }
        }
    }

    /// Returns unrounded USD for disjoint token counts. An unknown price must never count as free usage.
    public func estimate(
        provider: AgentProvider, model: String, tokens: TokenCounts, speed: UsageSpeed = .standard
    ) -> Double? {
        cost(provider: provider, model: model, tokens: tokens, speed: speed)?.total
    }

    /// The estimate split by token type, with cache savings and the Fast mode premium.
    public func cost(
        provider: AgentProvider, model: String, tokens: TokenCounts, speed: UsageSpeed = .standard
    ) -> UsageCost? {
        guard let rate = rate(provider: provider, model: model),
            tokens.input >= 0, tokens.cached >= 0, tokens.write5m >= 0, tokens.write1h >= 0, tokens.output >= 0,
            tokens.write5m == 0 || rate.write5m != nil,
            tokens.write1h == 0 || rate.write1h != nil
        else { return nil }
        let factor: Double
        switch speed {
        case .standard: factor = 1
        case .fast:
            guard let fast = rate.fast else { return nil }
            factor = fast
        }
        func usd(_ count: Int64, _ rate: Double) -> Double { Double(count) * rate / 1_000_000 * factor }
        var cost = UsageCost()
        cost.input = usd(tokens.input, rate.input)
        cost.cacheRead = usd(tokens.cached, rate.cached)
        cost.cacheWrite = usd(tokens.write5m, rate.write5m ?? 0) + usd(tokens.write1h, rate.write1h ?? 0)
        cost.output = usd(tokens.output, rate.output)
        cost.cacheSavings = usd(tokens.cached, max(0, rate.input - rate.cached))
        cost.premium = factor > 1 ? cost.total * (factor - 1) / factor : 0
        guard [cost.total, cost.cacheSavings, cost.premium].allSatisfy(\.isFinite) else { return nil }
        return cost
    }
}
