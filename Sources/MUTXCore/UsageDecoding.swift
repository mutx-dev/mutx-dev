import Darwin
import Foundation

/// A cumulative Codex counter. Deltas between ticks are the usage.
struct CodexTick: Equatable {
    let time: Date
    let model: String
    let speed: UsageSpeed
    let tokens: TokenCounts
}

/// One Claude response. Streaming blocks and copied transcripts repeat a response under the same key.
struct ClaudeResponse {
    let time: Date
    let key: UInt64
    let session: UInt64
    let model: String
    let source: UsageSource
    let speed: UsageSpeed
    let tokens: TokenCounts
}

struct UsageFork: Equatable {
    let parent: UInt64
    let created: Date?
    var copied = false
    var restored: TokenCounts?
}

/// Selectively decode only the fields needed for accounting. Never retain a JSON line or message content.
/// Decoded records wait in `ticks` and `responses` until the ledger takes them.
struct UsageLog {
    let provider: AgentProvider
    var now: Date
    var limits = UsageLimits()
    var hits = [ClaudeLimitHit]()
    var ticks = [CodexTick]()
    var responses = [ClaudeResponse]()
    var skipped = 0
    private(set) var session: UInt64
    private(set) var source = UsageSource.other
    private(set) var fork: UsageFork?
    private(set) var hasMetadata = false
    private(set) var hasLocalSettings = false
    private(set) var model: String? = "Unknown"
    private(set) var speed = UsageSpeed.standard

    init(provider: AgentProvider, name: String, now: Date) {
        self.now = now
        self.provider = provider
        session = Self.identifier(provider, name)
    }

    /// Restores a log from the cache. Its pending records are always empty.
    init(
        provider: AgentProvider, now: Date, session: UInt64, source: UsageSource, fork: UsageFork?,
        hasMetadata: Bool, hasLocalSettings: Bool, model: String?, speed: UsageSpeed, limits: UsageLimits,
        hits: [ClaudeLimitHit], skipped: Int
    ) {
        self.provider = provider
        self.now = now
        self.session = session
        self.source = source
        self.fork = fork
        self.hasMetadata = hasMetadata
        self.hasLocalSettings = hasLocalSettings
        self.model = model
        self.speed = speed
        self.limits = limits
        self.hits = hits
        self.skipped = skipped
    }

    /// A copied fork's history isn't settled until the child's own settings follow it.
    var isSettled: Bool { fork?.copied != true || hasLocalSettings }

    mutating func decode(_ line: Data, with decoder: JSONDecoder) {
        do {
            switch provider {
            case .codex:
                guard
                    line.hasField(#""token_count""#) || line.hasField(#""turn_context""#)
                        || line.hasField(#""session_meta""#) || line.hasField(#""thread_settings_applied""#)
                else { return }
                let row = try decoder.decode(Codex.self, from: line)
                try readCodex(row)
            case .claude:
                if line.hasField(#""apiErrorStatus":429"#) {
                    try readLimit(try decoder.decode(ClaudeError.self, from: line))
                    return
                }
                guard line.hasField(#""usage""#) else { return }
                let row = try decoder.decode(Claude.self, from: line)
                try readClaude(row)
            }
        } catch {
            skipped += 1
        }
    }

    private mutating func readCodex(_ row: Codex) throws {
        switch row.type {
        case "session_meta":
            guard let id = row.payload.id, !id.isEmpty else { throw Invalid.record }
            let key = Self.identifier(.codex, id)
            // Only the first session_meta owns this log. A fork can copy its ancestors' headers.
            if hasMetadata {
                if key == fork?.parent { fork?.copied = true }
                return
            }
            hasMetadata = true
            session = key
            source = UsageSource.codex(originator: row.payload.originator)
            if let parent = row.payload.forked_from_id, !parent.isEmpty, parent != id {
                fork = UsageFork(
                    parent: Self.identifier(.codex, parent),
                    created: try? Self.date(row.payload.timestamp ?? row.timestamp))
            }
        case "event_msg" where row.payload.type == "thread_settings_applied":
            guard let id = row.payload.thread_id, Self.identifier(.codex, id) == session else { return }
            if let tier = row.payload.thread_settings?.service_tier {
                speed = ["priority", "fast"].contains(tier.lowercased()) ? .fast : .standard
            }
            guard fork != nil, !hasLocalSettings else { return }
            hasLocalSettings = true
            if fork?.copied == true {
                // Codex writes the child's settings immediately after its copied history.
                fork?.restored = ticks.last?.tokens
                ticks.removeAll()
                model = "Unknown"
            }
        case "turn_context":
            model = row.payload.model == "<synthetic>" ? nil : Self.modelName(row.payload.model)
        case "event_msg" where row.payload.type == "token_count":
            guard let model, row.payload.info != nil || row.payload.rate_limits != nil else { return }
            let time = try Self.date(row.timestamp)
            if let report = row.payload.rate_limits, fork == nil || hasLocalSettings {
                limits.observe(report, at: time, now: now)
            }
            // A rate-limit update can legitimately have null usage info.
            guard let info = row.payload.info else { return }
            guard let value = info.total_token_usage else { throw Invalid.record }
            let cached = value.cached_input_tokens ?? 0
            guard cached >= 0, value.input_tokens >= cached, value.output_tokens >= 0 else {
                throw Invalid.record
            }
            // Cached input and reasoning output are already included in the corresponding raw totals.
            let tokens = TokenCounts(
                input: value.input_tokens - cached, cached: cached, output: value.output_tokens)
            ticks.append(CodexTick(time: time, model: model, speed: speed, tokens: tokens))
        default:
            break
        }
    }

    private mutating func readClaude(_ row: Claude) throws {
        guard row.type == "assistant", let message = row.message, message.model != "<synthetic>",
            let value = message.usage
        else { return }
        let time = try Self.date(row.timestamp)
        let one = value.cache_creation?.ephemeral_1h_input_tokens ?? 0
        let five = value.cache_creation?.ephemeral_5m_input_tokens ?? 0
        let written = value.cache_creation_input_tokens
        let cached = value.cache_read_input_tokens ?? 0
        guard one >= 0, five >= 0, cached >= 0, value.input_tokens >= 0, value.output_tokens >= 0,
            written.map({ $0 >= one && $0 - one >= five }) ?? true
        else { throw Invalid.record }
        // Older transcripts report only the combined creation count. The default cache lifetime is 5m.
        let tokens = TokenCounts(
            input: value.input_tokens, cached: cached, write5m: written.map { $0 - one } ?? five,
            write1h: one, output: value.output_tokens)
        guard tokens.total > 0 else { return }
        let owner = row.sessionId.flatMap { $0.isEmpty ? nil : Self.identifier(.claude, $0) } ?? session
        let name = Self.modelName(message.model)
        let id = [message.id, row.requestId, row.uuid].compactMap { $0 }.first { !$0.isEmpty }
        let key =
            id.map { StableHash.of("claude-response", $0) }
            ?? StableHash.of(
                "claude-response", String(owner), String(time.timeIntervalSince1970), name, String(tokens.total)
            )
        source = UsageSource.claude(entrypoint: row.entrypoint)
        responses.append(
            ClaudeResponse(
                time: time, key: key, session: owner, model: name, source: source,
                speed: value.speed?.lowercased() == "fast" ? .fast : .standard, tokens: tokens))
    }

    /// Local 429 lines record subscription limit hits with their reset time.
    private mutating func readLimit(_ row: ClaudeError) throws {
        guard row.isApiErrorMessage == true, row.apiErrorStatus == 429 else { return }
        let time = try Self.date(row.timestamp)
        guard time <= now, let text = row.message?.content?.first(where: { $0.type == "text" })?.text,
            let hit = ClaudeLimitHit.parse(text, at: time)
        else { return }
        if let index = hits.firstIndex(where: { $0.name == hit.name }) {
            if hits[index].hitAt < hit.hitAt { hits[index] = hit }
        } else {
            hits.append(hit)
        }
    }

    static func identifier(_ provider: AgentProvider, _ id: String) -> UInt64 {
        StableHash.of(provider.rawValue, id)
    }

    private static func modelName(_ name: String?) -> String {
        guard let name, !name.isEmpty, name.utf8.count <= 128,
            name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+-./:@_".contains($0)) })
        else { return "Unknown" }
        return name
    }

    private static func date(_ string: String?) throws -> Date {
        guard let string else { throw Invalid.record }
        return try Date(
            string, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: string.contains(".")))
    }

    private enum Invalid: Error { case record }

    private struct Codex: Decodable {
        let type: String
        let timestamp: String?
        let payload: Payload
        struct Payload: Decodable {
            let id: String?
            let timestamp: String?
            let forked_from_id: String?
            let originator: String?
            let thread_id: String?
            let thread_settings: Settings?
            let type: String?
            let model: String?
            let info: Info?
            let rate_limits: UsageLimits.Report?
        }
        struct Settings: Decodable {
            let service_tier: String?
        }
        struct Info: Decodable {
            let total_token_usage: Counts?
        }
        struct Counts: Decodable {
            let input_tokens: Int64
            let cached_input_tokens: Int64?
            let output_tokens: Int64
        }
    }

    private struct Claude: Decodable {
        let type: String
        let timestamp: String?
        let sessionId: String?
        let requestId: String?
        let uuid: String?
        let entrypoint: String?
        let message: Message?
        struct Message: Decodable {
            let id: String?
            let model: String?
            let usage: Counts?
        }
        struct Counts: Decodable {
            let input_tokens: Int64
            let output_tokens: Int64
            let cache_read_input_tokens: Int64?
            let cache_creation_input_tokens: Int64?
            let cache_creation: Creation?
            let speed: String?
        }
        struct Creation: Decodable {
            let ephemeral_5m_input_tokens: Int64?
            let ephemeral_1h_input_tokens: Int64?
        }
    }

    private struct ClaudeError: Decodable {
        let timestamp: String?
        let isApiErrorMessage: Bool?
        let apiErrorStatus: Int?
        let message: Message?
        struct Message: Decodable {
            let content: [Block]?
        }
        struct Block: Decodable {
            let type: String?
            let text: String?
        }
    }
}

private extension Data {
    func hasField(_ key: StaticString) -> Bool {
        guard count >= key.utf8CodeUnitCount else { return false }
        return withUnsafeBytes { bytes in
            memmem(bytes.baseAddress!, bytes.count, key.utf8Start, key.utf8CodeUnitCount) != nil
        }
    }
}
