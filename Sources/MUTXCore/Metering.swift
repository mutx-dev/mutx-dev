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

/// The app or tool that started a session, derived only from Codex `originator` and Claude `entrypoint`.
public enum UsageSource: String, CaseIterable, Codable, Hashable, Sendable {
    case codexApp, codexCLI, claudeCode, claudeDesktop, agentSDK, t3Code, ide, other

    /// Codex `session_meta.payload.originator`, such as "Codex Desktop", "codex_exec" or "T3 Code".
    static func codex(originator: String?) -> Self {
        guard let name = originator?.lowercased() else { return .other }
        if name.contains("t3") { return .t3Code }
        if name.contains("vscode") || name.contains("jetbrains") || name.contains("xcode") { return .ide }
        if name.contains("desktop") || name.contains("app") { return .codexApp }
        if name.contains("exec") || name.contains("cli") || name.contains("tui") { return .codexCLI }
        return .other
    }

    /// Claude `entrypoint`, such as "cli", "claude-desktop", "sdk-cli" or "t3-code".
    static func claude(entrypoint: String?) -> Self {
        guard let name = entrypoint?.lowercased() else { return .other }
        switch name {
        case "cli": return .claudeCode
        case "claude-desktop": return .claudeDesktop
        case "t3-code": return .t3Code
        default:
            if name.hasPrefix("sdk") { return .agentSDK }
            if name.contains("vscode") || name.contains("jetbrains") || name.contains("ide") { return .ide }
            return .other
        }
    }
}

/// Codex `service_tier` "priority" (renamed Fast mode) and Claude `usage.speed` "fast" are billed at a premium.
public enum UsageSpeed: String, CaseIterable, Codable, Hashable, Sendable {
    case standard, fast
}

/// FNV-1a. Unlike `Hasher`, it is the same in every process, so hashed identifiers can be cached on disk.
enum StableHash {
    static func of(_ parts: String...) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for (index, part) in parts.enumerated() {
            if index > 0 { hash = (hash ^ 0x1F) &* 0x100_0000_01b3 }
            for byte in part.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        }
        return hash
    }
}
