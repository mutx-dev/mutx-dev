public enum AgentProvider: String, CaseIterable, Codable, Hashable, Sendable {
    case codex, claude
}

/// Fresh input, cache reads, cache writes and output are mutually exclusive.
public struct TokenCounts: Codable, Equatable, Sendable {
    public var input: Int64
    public var cached: Int64
    public var write5m: Int64
    public var write1h: Int64
    public var output: Int64

    public init(input: Int64 = 0, cached: Int64 = 0, write5m: Int64 = 0, write1h: Int64 = 0, output: Int64 = 0)
    {
        self.input = input
        self.cached = cached
        self.write5m = write5m
        self.write1h = write1h
        self.output = output
    }

    public var writes: Int64 { Self.sum(write5m, write1h) }

    public var total: Int64 {
        [input, cached, write5m, write1h, output].reduce(0, Self.sum)
    }

    public static func += (lhs: inout TokenCounts, rhs: TokenCounts) {
        lhs.input = sum(lhs.input, rhs.input)
        lhs.cached = sum(lhs.cached, rhs.cached)
        lhs.write5m = sum(lhs.write5m, rhs.write5m)
        lhs.write1h = sum(lhs.write1h, rhs.write1h)
        lhs.output = sum(lhs.output, rhs.output)
    }

    private static func sum(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? .max : value
    }
}
