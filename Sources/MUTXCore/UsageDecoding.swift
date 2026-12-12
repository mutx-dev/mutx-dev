import Darwin
import Foundation

struct UsageEvent {
    let time: Date
    let session: Int
    let model: String
    let tokens: TokenCounts
    let response: Int?
}

struct UsageFork {
    let parent: Int
    let created: Date?
    var copied = false
    var restored: TokenCounts?
}

/// Selectively decode only the fields needed for accounting. Never retain a JSON line or message content.
struct UsageLog {
    let provider: AgentProvider
    let since: Date
    private let now: Date
    var limits = UsageLimits()
    var events = [UsageEvent]()
    var skipped = 0
    private(set) var session: Int
    private(set) var fork: UsageFork?
    private var hasMetadata = false
    private var hasLocalSettings = false
    private var model: String? = "Unknown"
    private var baseline: Int?

    init(provider: AgentProvider, name: String, since: Date, now: Date) {
        self.now = now
        self.provider = provider
        self.since = since
        session = Self.identifier(provider, name)
    }

    mutating func decode(_ line: Data, with decoder: JSONDecoder) {
        do {
            switch provider {
            case .codex:
                guard
                    line.hasField(#""token_count""#) || line.hasField(#""turn_context""#)
                        || line.hasField(#""session_meta""#)
                        || (fork != nil && !hasLocalSettings && line.hasField(#""thread_settings_applied""#))
                else { return }
                let row = try decoder.decode(Codex.self, from: line)
                try readCodex(row)
            case .claude:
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
            if let parent = row.payload.forked_from_id, !parent.isEmpty, parent != id {
                fork = UsageFork(
                    parent: Self.identifier(.codex, parent),
                    created: try? Self.date(row.payload.timestamp ?? row.timestamp))
            }
        case "event_msg" where row.payload.type == "thread_settings_applied":
            guard fork != nil, !hasLocalSettings, let id = row.payload.thread_id,
                Self.identifier(.codex, id) == session
            else { return }
            hasLocalSettings = true
            if fork?.copied == true {
                // Codex writes the child's settings immediately after its copied history.
                fork?.restored = events.last?.tokens
                events.removeAll()
                baseline = nil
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
            let event = UsageEvent(time: time, session: session, model: model, tokens: tokens, response: nil)
            if time < since {
                // Preserve the last pre-window counter so a long-running session starts at the right delta.
                if let index = baseline {
                    if events[index].time <= time { events[index] = event }
                    return
                }
                baseline = events.count
            }
            events.append(event)
        default:
            break
        }
    }

    private mutating func readClaude(_ row: Claude) throws {
        guard row.type == "assistant", let message = row.message, message.model != "<synthetic>",
            let value = message.usage
        else { return }
        let time = try Self.date(row.timestamp)
        guard time >= since else { return }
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
        let response =
            id?.hashValue ?? [owner, time.hashValue, name.hashValue, tokens.total.hashValue].hashValue
        events.append(UsageEvent(time: time, session: owner, model: name, tokens: tokens, response: response))
    }

    private static func identifier(_ provider: AgentProvider, _ id: String) -> Int {
        var hash = Hasher()
        hash.combine(provider)
        hash.combine(id)
        return hash.finalize()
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
            let thread_id: String?
            let type: String?
            let model: String?
            let info: Info?
            let rate_limits: UsageLimits.Report?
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
        }
        struct Creation: Decodable {
            let ephemeral_5m_input_tokens: Int64?
            let ephemeral_1h_input_tokens: Int64?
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
