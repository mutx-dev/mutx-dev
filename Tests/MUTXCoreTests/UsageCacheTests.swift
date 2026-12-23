import Foundation
import Testing

@testable import MUTXCore

/// Resume cursors, the persistent cache and the source and speed dimensions. Every log here is synthetic.
@Suite(.attended) struct UsageCacheTests {
    private let now = Date(timeIntervalSince1970: 1_797_087_600)  // 2026-12-12 15:00 UTC
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    private func codex(_ time: String, _ input: Int, _ cached: Int, _ output: Int) -> String {
        """
        {"timestamp":"\(time)","type":"event_msg","payload":{"type":"token_count","info":{\
        "total_token_usage":{"input_tokens":\(input),"cached_input_tokens":\(cached),"output_tokens":\(output)}}}}
        """
    }

    private func claude(_ time: String, _ id: String, _ output: Int, speed: String = "standard") -> String {
        """
        {"type":"assistant","sessionId":"s","entrypoint":"cli","timestamp":"\(time)","message":{"id":"\(id)",\
        "model":"claude-opus-5-5","content":[{"type":"text","text":"PRIVATE-REPLY"}],\
        "usage":{"input_tokens":10,"cache_read_input_tokens":90,"output_tokens":\(output),"speed":"\(speed)"}}}
        """
    }

    private let prompt = #"{"type":"user","message":{"content":"PRIVATE-PROMPT"}}"#

    @Test func appendedLinesAreReadFromTheCursorAndMatchAFullRead() async throws {
        let home = try CacheHome()
        let lines = (0..<200).map {
            claude("2026-12-12T12:\(String(format: "%02d", $0 % 60)):00Z", "m\($0)", 5)
        }
        let file = try home.write(".claude/projects/p/a.jsonl", [prompt] + lines)
        _ = try await home.reader.read(now: now, calendar: utc)
        let before = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as! Int64
        let more = (200..<210).map {
            claude("2026-12-12T13:00:\(String(format: "%02d", $0 - 200))Z", "m\($0)", 7)
        }
        try home.append(file, more)
        let resumed = try await home.reader.read(now: now, calendar: utc)
        let after = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as! Int64
        #expect(await home.reader.stats.resumed == 1)
        #expect(await home.reader.stats.parsed == 0)
        #expect(await home.reader.stats.bytes == after - before)
        let full = try await UsageReader(home: home.url, cache: home.url.appending(path: "other.bin"))
            .read(now: now, calendar: utc)
        #expect(resumed.samples == full.samples)
        #expect(resumed.samples.map(\.requests).reduce(0, +) == 210)
    }

    @Test func anUnterminatedLastLineWaitsForItsNewline() async throws {
        let home = try CacheHome()
        let file = try home.write(".claude/projects/p/a.jsonl", [claude("2026-12-12T12:00:00Z", "one", 5)])
        let line = claude("2026-12-12T12:01:00Z", "two", 5)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line.prefix(40).utf8))
        let partial = try await home.reader.read(now: now, calendar: utc)
        #expect(partial.samples.map(\.requests) == [1])
        #expect(!partial.isPartial)
        try handle.write(contentsOf: Data((line.dropFirst(40) + "\n").utf8))
        try handle.close()
        let complete = try await home.reader.read(now: now, calendar: utc)
        #expect(complete.samples.map(\.requests) == [2])
        #expect(await home.reader.stats.resumed == 1)
    }

    @Test func aRewrittenLogIsReadAgainFromTheStart() async throws {
        let home = try CacheHome()
        let file = try home.write(".codex/sessions/a.jsonl", [codex("2026-12-12T12:00:00Z", 100, 0, 10)])
        _ = try await home.reader.read(now: now, calendar: utc)
        // Same inode, longer, but the bytes before the cursor changed.
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data((codex("2026-12-12T12:00:00Z", 200, 0, 10) + "\n").utf8))
        try handle.close()
        try home.append(file, [codex("2026-12-12T12:05:00Z", 300, 0, 10)])
        let result = try await home.reader.read(now: now, calendar: utc)
        #expect(await home.reader.stats.parsed == 1)
        #expect(result.samples.map(\.tokens.total) == [310])
    }

    @Test func aNewReaderStartsFromTheCacheWithoutReadingUnchangedLogs() async throws {
        let home = try CacheHome()
        try home.write(
            ".codex/sessions/a.jsonl",
            [
                #"{"type":"session_meta","payload":{"id":"PRIVATE-SESSION","originator":"Codex Desktop"}}"#,
                #"{"type":"turn_context","payload":{"model":"gpt-6.3-astra"}}"#, prompt,
                codex("2026-12-12T12:00:00Z", 100, 20, 10),
            ])
        try home.write(".claude/projects/p/a.jsonl", [prompt, claude("2026-12-12T13:00:00Z", "one", 5)])
        let first = try await home.reader.read(now: now, calendar: utc)
        let cache = try Data(contentsOf: home.cache)
        for secret in ["PRIVATE-PROMPT", "PRIVATE-REPLY", "PRIVATE-SESSION", "projects", ".jsonl"] {
            #expect(cache.range(of: Data(secret.utf8)) == nil)
        }
        let fresh = UsageReader(home: home.url, cache: home.cache)
        let instant = await fresh.cached(now: now, calendar: utc)
        #expect(instant?.samples == first.samples)
        #expect(instant?.isLoading == true)
        let warm = try await fresh.read(now: now, calendar: utc)
        #expect(warm == first)
        let stats = await fresh.stats
        #expect(stats.fromDisk && stats.parsed == 0 && stats.resumed == 0 && stats.unchanged == 2)
    }

    @Test func aDamagedCacheCostsOnlyAFullRead() async throws {
        let home = try CacheHome()
        try home.write(".claude/projects/p/a.jsonl", [claude("2026-12-12T13:00:00Z", "one", 5)])
        let first = try await home.reader.read(now: now, calendar: utc)
        var cache = try Data(contentsOf: home.cache)
        cache.removeLast(3)
        try cache.write(to: home.cache)
        let fresh = UsageReader(home: home.url, cache: home.cache)
        #expect(await fresh.cached(now: now, calendar: utc) == nil)
        #expect(try await fresh.read(now: now, calendar: utc) == first)
        #expect(await fresh.stats.parsed == 1)
    }

    @Test func copiedResponsesCountOnceAcrossLaunchesAndReturnWhenTheOriginalGoes() async throws {
        let home = try CacheHome()
        let shared = [claude("2026-12-12T12:00:00Z", "one", 5), claude("2026-12-12T12:01:00Z", "two", 5)]
        let parent = try home.write(".claude/projects/p/s.jsonl", shared)
        _ = try await home.reader.read(now: now, calendar: utc)
        // A subagent started after the cache was written copies the parent's responses.
        try home.write(
            ".claude/projects/p/s/subagents/agent.jsonl", shared + [claude("2026-12-12T12:02:00Z", "three", 5)])
        let fresh = UsageReader(home: home.url, cache: home.cache)
        let merged = try await fresh.read(now: now, calendar: utc)
        #expect(merged.samples.map(\.requests).reduce(0, +) == 3)
        #expect(await fresh.stats.parsed == 1)
        try FileManager.default.removeItem(at: parent)
        let alone = try await fresh.read(now: now, calendar: utc)
        #expect(alone.samples.map(\.requests).reduce(0, +) == 3)
    }

    @Test func sourcesAndSpeedComeFromTheLogsOwnFields() async throws {
        let home = try CacheHome()
        try home.write(
            ".codex/sessions/a.jsonl",
            [
                #"{"type":"session_meta","payload":{"id":"a","originator":"codex_exec"}}"#,
                #"{"type":"turn_context","payload":{"model":"gpt-6.3-astra"}}"#,
                codex("2026-12-12T12:00:00Z", 100, 0, 10),
                """
                {"type":"event_msg","payload":{"type":"thread_settings_applied","thread_id":"a",\
                "thread_settings":{"service_tier":"priority"}}}
                """,
                codex("2026-12-12T12:10:00Z", 150, 0, 20),
            ])
        try home.write(
            ".codex/sessions/b.jsonl",
            [
                #"{"type":"session_meta","payload":{"id":"b","originator":"T3 Code"}}"#,
                codex("2026-12-12T12:00:00Z", 5, 0, 5),
            ])
        try home.write(
            ".claude/projects/p/a.jsonl",
            [claude("2026-12-12T12:00:00Z", "one", 5), claude("2026-12-12T12:01:00Z", "two", 5, speed: "fast")])
        let result = try await home.reader.read(now: now, calendar: utc)
        let codex = result.samples.filter { $0.provider == .codex && $0.source == .codexCLI }
        #expect(codex.first { $0.speed == .standard }?.tokens.total == 110)
        #expect(codex.first { $0.speed == .fast }?.tokens.total == 60)
        #expect(result.samples.contains { $0.source == .t3Code })
        let claude = result.samples.filter { $0.provider == .claude }
        #expect(Set(claude.map(\.source)) == [.claudeCode])
        #expect(claude.map(\.speed).sorted { $0.rawValue < $1.rawValue } == [.fast, .standard])
        #expect(Set(result.sources) == [.codexCLI, .t3Code, .claudeCode])
        let report = UsageReport(snapshot: result, range: .hours, sources: [.codexCLI], calendar: utc)
        #expect(report.total.tokens.total == 170)
        #expect(report.bySpeed[.fast]?.tokens.total == 60)
        // gpt-6.3-astra: 50 input and 10 output at twice $8 and $40 per million.
        let premium = try #require(report.bySpeed[.fast]?.cost.premium)
        #expect(abs(premium - (50 * 8 + 10 * 40) / 1e6) < 1e-12)
    }

    @Test func claudeLimitHitsComeFromLocal429Lines() async throws {
        let home = try CacheHome()
        func hit(_ time: String, _ text: String) -> String {
            """
            {"type":"assistant","timestamp":"\(time)","isApiErrorMessage":true,"error":"rate_limit",\
            "apiErrorStatus":429,"message":{"model":"<synthetic>","content":[{"type":"text","text":"\(text)"}],\
            "usage":{"input_tokens":0,"output_tokens":0}}}
            """
        }
        try home.write(
            ".claude/projects/p/a.jsonl",
            [
                hit("2026-12-12T13:00:00Z", "You've hit your 5-hour limit · resets 4:30pm (Europe/Rome)"),
                hit("2026-12-12T14:00:00Z", "You've hit your 5-hour limit · resets 5pm (Europe/Rome)"),
                hit(
                    "2026-12-11T10:00:00Z", "You've hit your weekly limit · resets Dec 14 at 9am (Europe/Rome)"),
            ])
        let result = try await home.reader.read(now: now, calendar: utc)
        #expect(!result.isPartial)
        #expect(result.claudeLimits.map(\.name) == ["5-hour", "weekly"])
        #expect(result.claudeLimits.first?.resetsAt == Date(timeIntervalSince1970: 1_797_091_200))  // 16:00 UTC
        #expect(result.samples.isEmpty)
    }
}

private final class CacheHome {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var cache: URL { url.appending(path: "cache/usage-cache.bin") }
    let reader: UsageReader

    init() throws {
        reader = UsageReader(home: url, cache: url.appending(path: "cache/usage-cache.bin"))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    @discardableResult
    func write(_ name: String, _ lines: [String]) throws -> URL {
        let file = url.appending(path: name)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(lines.map { $0 + "\n" }.joined().utf8).write(to: file)
        return file
    }

    func append(_ file: URL, _ lines: [String]) throws {
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(lines.map { $0 + "\n" }.joined().utf8))
        try handle.close()
    }
}
