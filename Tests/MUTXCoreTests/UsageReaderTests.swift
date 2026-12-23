import Foundation
import Testing
@testable import MUTXCore

@Suite(.attended) struct UsageReaderTests {
    private let now = Date(timeIntervalSince1970: 1_797_087_600)  // 2026-12-12 15:00 UTC
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    private func codex(_ time: String, _ input: Int, _ cached: Int, _ output: Int) -> String {
        """
        {"timestamp":"\(time)","type":"event_msg","payload":{"type":"token_count","info":{\
        "total_token_usage":{"input_tokens":\(input),"cached_input_tokens":\(cached),\
        "output_tokens":\(output),"reasoning_output_tokens":1},"last_token_usage":{"input_tokens":99}}}}
        """
    }

    private func claude(
        _ time: String, _ id: String, _ output: Int, writes: String = "", model: String = "claude-sonnet-4-6"
    ) -> String {
        """
        {"type":"assistant","sessionId":"same","timestamp":"\(time)","message":{"id":"\(id)",\
        "model":"\(model)","usage":{"input_tokens":12,"cache_read_input_tokens":4,\
        "output_tokens":\(output)\(writes)}}}
        """
    }

    @Test func codexUsesDeltasAcrossCopiesModelSwitchesAndResets() async throws {
        let home = try UsageHome()
        defer { withExtendedLifetime(home) {} }
        let lines = [
            #"{"type":"session_meta","payload":{"id":"same"}}"#,
            #"{"type":"turn_context","payload":{"model":"gpt-5.3-codex"}}"#,
            codex("2026-09-13T23:59:59Z", 500, 100, 40),
            codex("2026-09-14T00:00:00.001Z", 520, 103, 51),
            codex("2026-09-14T00:01:00Z", 520, 103, 51),
            #"{"type":"event_msg","payload":{"type":"token_count","info":null}}"#,
            #"{"type":"turn_context","payload":{"model":"gpt-5.4"}}"#,
            codex("2026-12-12T12:05:00Z", 555, 120, 60),
            codex("2026-12-12T12:08:00Z", 570, 125, 73),
            codex("2026-12-12T12:15:00Z", 5, 1, 4),
            codex("2026-12-12T15:00:01Z", 9, 2, 6),
        ]
        try home.write(".codex/sessions/2026/09/session.jsonl", lines)
        try home.write(".codex/archived_sessions/renamed.jsonl", Array(lines.dropLast(2)))
        let snapshot = try await home.reader.read(now: now, calendar: utc)
        #expect(snapshot.providers == [.codex])
        #expect(!snapshot.isPartial)
        #expect(snapshot.samples.map(\.model) == ["gpt-5.3-codex", "gpt-5.4"])
        #expect(snapshot.samples.map(\.requests) == [1, 3])
        #expect(
            snapshot.samples.map(\.tokens) == [
                TokenCounts(input: 17, cached: 3, output: 11),
                TokenCounts(input: 32, cached: 23, output: 26),
            ])
        #expect(Set(snapshot.samples.map(\.session)).count == 1)
        #expect(snapshot.samples.first?.session != "same")
    }

    @Test func claudeMergesStreamingAndCopiedSubagentsAndCountsEachCacheWriteOnce() async throws {
        let home = try UsageHome()
        defer { withExtendedLifetime(home) {} }
        let time = "2026-12-12T13:02:01.123456Z"
        let split = """
            ,"cache_creation_input_tokens":17,\
            "cache_creation":{"ephemeral_5m_input_tokens":10,"ephemeral_1h_input_tokens":7}
            """
        let lines = [
            claude(time, "one", 4, writes: split),
            claude(time, "one", 21, writes: split),
            claude(time, "two", 5, writes: #","cache_creation_input_tokens":3"#),
            claude(time, "fake", 10_000, model: "<synthetic>"),
            #"{"type":"user","message":{"content":"unrelated"}}"#,
        ]
        try home.write(".claude/projects/project/session.jsonl", lines)
        try home.write(
            ".claude/projects/project/session/subagents/subagent.jsonl",
            [
                lines[0], lines[1], claude(time, "three", 2),
            ])
        try home.write(
            ".codex/archived_sessions/session.jsonl",
            [
                #"{"type":"session_meta","payload":{"id":"same"}}"#,
                codex(time, 11, 0, 3),
            ])
        let result = try await home.reader.read(now: now, calendar: utc)
        #expect(result.providers == [.codex, .claude])
        #expect(!result.isPartial)
        #expect(Set(result.samples.map(\.session)).count == 2)
        let sample = try #require(result.samples.first { $0.provider == .claude })
        #expect(sample.requests == 3)
        #expect(sample.tokens == TokenCounts(input: 36, cached: 12, write5m: 13, write1h: 7, output: 28))
        #expect(result.samples.first { $0.provider == .codex }?.model == "Unknown")
    }

    @Test func repeatedCivilHourAndChangingClockDoNotDropEvents() async throws {
        let home = try UsageHome()
        defer { withExtendedLifetime(home) {} }
        try home.write(
            ".claude/projects/one.jsonl",
            [
                claude("2026-11-01T05:30:01Z", "one", 1),
                claude("2026-11-01T06:30:01Z", "two", 2),
                claude("2026-11-01T06:59:01Z", "three", 3),
            ])
        var eastern = utc
        eastern.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let before = try Date("2026-11-01T06:31:00Z", strategy: .iso8601)
        let first = try await home.reader.read(now: before, calendar: eastern)
        #expect(first.samples.map(\.requests) == [1, 1])
        #expect(first.samples.map { eastern.component(.hour, from: $0.hour) } == [1, 1])
        let later = try await home.reader.read(now: now, calendar: eastern)
        #expect(later.samples.map(\.requests) == [1, 2])
        let future = try await home.reader.read(now: now.addingTimeInterval(90 * 86_400), calendar: eastern)
        #expect(future.samples.isEmpty)
        let back = try await home.reader.read(now: before, calendar: eastern)
        #expect(back == first)
    }

    @Test func appendsReplacementsAndDeletesInvalidateTheRightCacheEntries() async throws {
        let home = try UsageHome()
        defer { withExtendedLifetime(home) {} }
        let first = codex("2026-12-12T13:30:00Z", 100, 20, 2)
        let second = codex("2026-12-12T13:40:00Z", 115, 21, 5)
        let file = try home.write(".codex/sessions/a.jsonl", [first])
        let initial = try await home.reader.read(now: now, calendar: utc)
        #expect(initial.samples.first?.tokens.total == 102)
        #expect(try await home.reader.read(now: now, calendar: utc) == initial)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((second + "\n").utf8))
        try handle.close()
        let appended = try await home.reader.read(now: now, calendar: utc)
        #expect(appended.samples.first?.tokens.total == 120)
        #expect(appended.samples.first?.requests == 2)
        try home.write(".codex/sessions/a.jsonl", [second])
        let replaced = try await home.reader.read(now: now, calendar: utc)
        #expect(replaced.samples.first?.requests == 1)
        try FileManager.default.removeItem(at: file)
        let empty = try await home.reader.read(now: now, calendar: utc)
        #expect(empty.samples.isEmpty && empty.providers.isEmpty && !empty.isPartial)
    }

    @Test func corruptAndOversizedLinesAreReportedAndNextRecordSurvives() async throws {
        let home = try UsageHome()
        defer { withExtendedLifetime(home) {} }
        let time = "2026-12-12T13:05:00Z"
        let split =
            String(claude(time, "large", 10).dropLast()) + ",\"content\":\""
            + String(repeating: "a", count: 300_000) + "\"}"
        try home.write(
            ".claude/projects/large.jsonl",
            [
                #"{"type":"assistant","message":{"usage":"#,
                claude("bad-date", "bad", 10),
                claude(time, "negative", -1),
                String(repeating: "X", count: 4 * 1024 * 1024 + 10),
                split,
                claude(time, "last", 6),
            ])
        try home.write(".codex/sessions/bad.jsonl", [codex(time, 1, 8, 0)])
        let result = try await home.reader.read(now: now, calendar: utc)
        #expect(result.isPartial)
        #expect(result.skippedFiles == 0)
        #expect(result.skippedRecords == 5)
        #expect(result.samples.first?.requests == 2)
        #expect(result.samples.first?.tokens.output == 16)
    }

    @Test func refusesSymlinkedRootsDirectoriesAndFiles() async throws {
        let home = try UsageHome()
        defer { withExtendedLifetime(home) {} }
        let outside = try home.write("outside/secret.jsonl", [codex("2026-12-12T12:00:00Z", 111, 22, 33)])
        let files = FileManager.default
        try home.write(".codex/sessions/ignore.txt", ["untouched"])
        for (name, destination) in [
            (".codex/sessions/a.jsonl", outside),
            (".codex/sessions/nested", outside.deletingLastPathComponent()),
            (".codex/archived_sessions", outside.deletingLastPathComponent()), (".claude", home.url),
        ] {
            try files.createSymbolicLink(at: home.url.appending(path: name), withDestinationURL: destination)
        }
        let result = try await home.reader.read(now: now, calendar: utc)
        #expect(result.providers.isEmpty && result.samples.isEmpty)
        #expect(result.skippedFiles == 4)
    }

    @Test func unchangedFileStillAdmitsNewlyElapsedEventsAndUsesTheCurrentTimezone() async throws {
        let home = try UsageHome()
        defer { withExtendedLifetime(home) {} }
        let lines = [
            #"{"type":"turn_context","payload":{"model":"<synthetic>"}}"#,
            codex("2026-12-12T10:00:00Z", 5_000, 10, 4_000),
            #"{"type":"turn_context","payload":{"model":"gpt-5.4"}}"#,
            codex("2026-12-12T14:00:00Z", 12, 4, 8),
            codex("2026-12-12T15:00:01Z", 15, 5, 9),
        ]
        try home.write(".codex/sessions/log.jsonl", lines)
        let first = try await home.reader.read(now: now, calendar: utc)
        #expect(first.samples.map(\.tokens.total) == [20])
        let later = now.addingTimeInterval(2)
        let next = try await home.reader.read(now: later, calendar: utc)
        #expect(next.samples.map(\.tokens.total) == [20, 4])
        var kathmandu = utc
        kathmandu.timeZone = try #require(TimeZone(identifier: "Asia/Kathmandu"))
        let shifted = try await home.reader.read(now: later, calendar: kathmandu)
        #expect(shifted.samples.map { utc.component(.minute, from: $0.hour) } == [15, 15])
        let earlier = try await home.reader.read(now: now, calendar: utc)
        #expect(earlier == first)
    }

    @Test func identifyingFieldsCanFollowNestedContentAndLargePromptsAreIgnored() async throws {
        let home = try UsageHome()
        defer { withExtendedLifetime(home) {} }
        let prompt =
            #"{"type":"user","message":{"content":""# + String(repeating: "A", count: 4_500_000) + #""}}"#
        let record = """
            {"message":{"content":[{"type":"user"}],"model":"claude-haiku-4-5","usage":{\
            "input_tokens":10,"output_tokens":2,"cache_creation":{"ephemeral_1h_input_tokens":9}}},\
            "requestId":"req_1","type":"assistant","timestamp":"2026-12-12T12:15:00+01:00"}
            """
        try home.write(".claude/projects/a.jsonl", [prompt, record, record])
        let result = try await home.reader.read(now: now, calendar: utc)
        #expect(!result.isPartial)
        #expect(result.samples.map(\.requests) == [1])
        #expect(result.samples.first?.tokens == TokenCounts(input: 10, write1h: 9, output: 2))
        #expect(result.samples.first?.hour == now.addingTimeInterval(-4 * 3_600))
    }

    @Test func codexRecordsWithoutUsageAreSkippedWithoutCountingAsDamaged() async throws {
        let home = try UsageHome()
        defer { withExtendedLifetime(home) {} }
        let time = "2026-12-12T13:05:00Z"
        let history = String(repeating: "h", count: 4 * 1024 * 1024 + 10)
        let lines = [
            #"{"timestamp":"\#(time)","ordinal":0,"type":"session_meta","payload":{"id":"same"}}"#,
            #"{"timestamp":"\#(time)","ordinal":1,"type":"turn_context","payload":{"model":"gpt-5.4"}}"#,
            // Compacted history can be megabytes a line. It holds no usage, so it isn't a damaged record.
            #"{"timestamp":"\#(time)","ordinal":2,"type":"compacted","payload":{"message":"\#(history)"}}"#,
            // An event that only mentions a marker in its text is not a token count.
            #"{"timestamp":"\#(time)","type":"event_msg","payload":{"type":"agent_message","message":"\"token_count\""}}"#,
            codex(time, 500, 100, 40),
            codex("2026-12-12T13:06:00Z", 520, 103, 51),
        ]
        try home.write(".codex/sessions/2026/12/session.jsonl", lines)
        let snapshot = try await home.reader.read(now: now, calendar: utc)
        #expect(!snapshot.isPartial)
        #expect(snapshot.samples.map(\.model) == ["gpt-5.4"])
        #expect(snapshot.samples.map(\.requests) == [2])
        #expect(snapshot.samples.first?.tokens == TokenCounts(input: 417, cached: 103, output: 51))
    }

    @Test func manyLogsReadInParallelGiveTheSameTotalsAsOne() async throws {
        let home = try UsageHome()
        defer { withExtendedLifetime(home) {} }
        var all = [String]()
        for index in 0..<40 {
            let lines = (0..<5).map { minute in
                claude("2026-12-12T1\(index % 3):0\(minute):00Z", "r\(index)-\(minute)", index + minute + 1)
            }
            all += lines
            try home.write(".claude/projects/p\(index)/s.jsonl", lines)
        }
        let together = try UsageHome()
        defer { withExtendedLifetime(together) {} }
        try together.write(".claude/projects/one/s.jsonl", all)
        let split = try await home.reader.read(now: now, calendar: utc)
        let single = try await together.reader.read(now: now, calendar: utc)
        func totals(_ snapshot: UsageSnapshot) -> [Date: TokenCounts] {
            snapshot.samples.reduce(into: [:]) { $0[$1.hour, default: TokenCounts()] += $1.tokens }
        }
        #expect(totals(split) == totals(single))
        #expect(split.samples.reduce(0) { $0 + $1.requests } == 200)
    }

    private func window(_ minutes: Int, _ used: Double, resetIn seconds: Int) -> String {
        let reset = Int(now.timeIntervalSince1970) + seconds
        return #"{"window_minutes":\#(minutes),"used_percent":\#(used),"resets_at":\#(reset)}"#
    }

    private func limits(_ seconds: Int, _ primary: String, _ secondary: String = "null", scope: String = "")
        -> String
    {
        let time = now.addingTimeInterval(Double(seconds)).ISO8601Format()
        return """
            {"timestamp":"\(time)","type":"event_msg","payload":{"type":"token_count","info":null,\
            "rate_limits":{"primary":\(primary),"secondary":\(secondary)\(scope)}}}
            """
    }

    @Test func limitsChooseOneNewestStandardReportAcrossFilesAndPlans() async throws {
        let home = try UsageHome()
        defer { withExtendedLifetime(home) {} }
        let primary = window(300, 103.5, resetIn: 60)
        let weekly = window(10_080, 25, resetIn: 280_000)
        let old = limits(-180, window(300, 5, resetIn: 3600), weekly, scope: #","plan_type":"free""#)
        let latest = limits(-30, primary, primary, scope: #","limit_id":"codex","plan_type":"plus""#)
        try home.write(
            ".codex/sessions/open.jsonl",
            [
                latest, old,
                limits(-20, weekly, scope: #","limit_id":"codex_spark""#),
                limits(-15, weekly, scope: #","limit_id":null,"limit_name":"other group""#),
                limits(-10, weekly, scope: #","limit_id":123"#),
                limits(-5, weekly, scope: #","normal_model_slug":"model-specific""#),
            ])
        try home.write(".codex/archived_sessions/older.jsonl", [old, latest])
        let first = try await home.reader.read(now: now, calendar: utc)
        #expect(first.samples.isEmpty && !first.isPartial)
        #expect(
            first.codexLimits == [
                CodexLimit(
                    windowMinutes: 300, usedPercent: 103.5, resetsAt: now.addingTimeInterval(60),
                    observedAt: now.addingTimeInterval(-30))
            ])
        let afterReset = try await home.reader.read(now: now.addingTimeInterval(60), calendar: utc)
        #expect(afterReset.codexLimits.isEmpty)
    }

    @Test func limitsRefreshOnClockChangesWithoutFileChangesAndSuppressStaleReports() async throws {
        let home = try UsageHome()
        defer { withExtendedLifetime(home) {} }
        let weekly = window(10_080, 25, resetIn: 280_000)
        try home.write(
            ".codex/sessions/reports.jsonl",
            [
                limits(-30, weekly, window(300, 37, resetIn: 2)),
                limits(4, window(300, 1, resetIn: 7200), weekly),
            ])
        let current = try await home.reader.read(now: now, calendar: utc)
        #expect(current.codexLimits.map(\.windowMinutes) == [300, 10_080])
        let expired = try await home.reader.read(now: now.addingTimeInterval(3), calendar: utc)
        #expect(expired.codexLimits.map(\.windowMinutes) == [10_080])
        let newer = try await home.reader.read(now: now.addingTimeInterval(4), calendar: utc)
        #expect(newer.codexLimits.map(\.usedPercent) == [1, 25])
        let stale = try await home.reader.read(now: now.addingTimeInterval(86_405), calendar: utc)
        #expect(stale.codexLimits.isEmpty)
        let back = try await home.reader.read(now: now, calendar: utc)
        #expect(back == current)
    }

    @Test func invalidLimitMetadataNeverDropsValidUsageOrOverridesCredibleLimits() async throws {
        let home = try UsageHome()
        defer { withExtendedLifetime(home) {} }
        let first = codex("2026-12-12T14:59:40Z", 120, 10, 20)
        let second = codex("2026-12-12T14:59:50Z", 145, 15, 25)
        try home.write(
            ".codex/sessions/invalid.jsonl",
            [
                limits(-60, #"{"used_percent":"bad"}"#, window(10_080, 72, resetIn: 180_000)),
                limits(-55, window(300, -5, resetIn: 30)),
                limits(-52, window(0, 40, resetIn: 120)),
                limits(-50, window(300, 40, resetIn: 2_000_000)),
                String(first.dropLast(2)) + #","rate_limits":"malformed"}}"#,
                String(second.dropLast(2)) + #","rate_limits":{"primary":{"used_percent":"bad"}}}}"#,
            ])
        let snapshot = try await home.reader.read(now: now, calendar: utc)
        #expect(snapshot.samples.first?.tokens == TokenCounts(input: 130, cached: 15, output: 25))
        #expect(snapshot.samples.first?.requests == 2)
        #expect(!snapshot.isPartial)
        #expect(snapshot.codexLimits.map(\.usedPercent) == [72])
    }

    @Test func conflictingReportsWithIdenticalTimestampsAreNotCombined() async throws {
        let home = try UsageHome()
        defer { withExtendedLifetime(home) {} }
        try home.write(".codex/sessions/one.jsonl", [limits(-1, window(300, 43, resetIn: 60))])
        try home.write(".codex/sessions/two.jsonl", [limits(-1, window(10_080, 3, resetIn: 60))])
        let snapshot = try await home.reader.read(now: now, calendar: utc)
        #expect(snapshot.codexLimits.isEmpty)
    }

    @Test func copiedForkKeepsTheFirstHeaderAndExcludesInheritedUsageAndLimits() async throws {
        let home = try UsageHome()
        defer { withExtendedLifetime(home) {} }
        let parent = #"{"type":"session_meta","payload":{"id":"root"}}"#
        try home.write(
            ".codex/sessions/parent.jsonl",
            [
                parent,
                #"{"type":"turn_context","payload":{"model":"parent"}}"#,
                codex("2026-12-12T11:00:00Z", 100, 50, 10),
                codex("2026-12-12T11:15:00Z", 250, 120, 30),
                limits(-11_500, window(300, 30, resetIn: 100)),
            ])
        let child = [
            #"{"type":"session_meta","payload":{"id":"child","forked_from_id":"root"}}"#,
            parent,
            #"{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_id":"root"}}"#,
            codex("2026-12-12T12:00:00Z", 100, 50, 10),
            codex("2026-12-12T12:00:01Z", 250, 120, 30),
            limits(-10_500, window(300, 3, resetIn: 100)),
            #"{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_id":"child"}}"#,
            #"{"type":"turn_context","payload":{"model":"child"}}"#,
            codex("2026-12-12T12:07:00Z", 260, 125, 35),
            codex("2026-12-12T12:08:00Z", 260, 125, 35),
        ]
        try home.write(".codex/sessions/child.jsonl", child)
        try home.write(".codex/archived_sessions/child-copy.jsonl", child)
        let result = try await home.reader.read(now: now, calendar: utc)
        #expect(!result.isPartial)
        #expect(result.codexLimits.map(\.usedPercent) == [30])
        #expect(result.samples.map(\.model) == ["parent", "child"])
        #expect(result.samples.map(\.requests) == [2, 1])
        #expect(result.samples.map(\.tokens.total) == [280, 15])
        #expect(Set(result.samples.map(\.session)).count == 2)
    }

    @Test func referencedAndLegacyForksSubtractOnlyTheInheritedParentCounter() async throws {
        let home = try UsageHome()
        defer { withExtendedLifetime(home) {} }
        try home.write(
            ".codex/sessions/parent.jsonl",
            [
                #"{"type":"session_meta","payload":{"id":"parent"}}"#,
                codex("2026-12-12T11:00:00Z", 100, 50, 10),
                codex("2026-12-12T11:15:00Z", 250, 120, 30),
                codex("2026-12-12T12:10:00Z", 500, 250, 60),
            ])
        try home.write(
            ".codex/sessions/referenced.jsonl",
            [
                """
                {"type":"session_meta","payload":{"id":"referenced","forked_from_id":"parent",\
                "timestamp":"2026-12-12T12:00:00Z"}}
                """,
                #"{"type":"turn_context","payload":{"model":"referenced"}}"#,
                codex("2026-12-12T12:20:00Z", 300, 145, 40),
            ])
        try home.write(
            ".codex/sessions/legacy.jsonl",
            [
                """
                {"type":"session_meta","payload":{"id":"legacy","forked_from_id":"parent",\
                "timestamp":"2026-12-12T12:00:00Z"}}
                """,
                #"{"type":"session_meta","payload":{"id":"parent"}}"#,
                codex("2026-12-12T12:00:00Z", 100, 50, 10),
                codex("2026-12-12T12:00:01Z", 250, 120, 30),
                #"{"type":"turn_context","payload":{"model":"legacy"}}"#,
                codex("2026-12-12T12:15:00Z", 270, 130, 40),
            ])
        let snapshot = try await home.reader.read(now: now, calendar: utc)
        #expect(!snapshot.isPartial)
        #expect(snapshot.samples.first { $0.model == "referenced" }?.tokens.total == 60)
        #expect(snapshot.samples.first { $0.model == "legacy" }?.tokens.total == 30)
        #expect(snapshot.samples.map(\.tokens.total).reduce(0, +) == 650)
        #expect(Set(snapshot.samples.map(\.session)).count == 3)
    }

    @Test func earlierForkPointCannotBeMistakenForACounterReset() async throws {
        let home = try UsageHome()
        defer { withExtendedLifetime(home) {} }
        try home.write(
            ".codex/sessions/parent.jsonl",
            [
                #"{"type":"session_meta","payload":{"id":"root"}}"#,
                codex("2026-12-12T10:00:00Z", 120, 10, 5),
                codex("2026-12-12T11:00:00Z", 250, 20, 15),
            ])
        try home.write(
            ".codex/sessions/child.jsonl",
            [
                #"{"type":"session_meta","payload":{"id":"new","forked_from_id":"root"}}"#,
                codex("2026-12-12T12:00:00Z", 135, 14, 8),
            ])
        let result = try await home.reader.read(now: now, calendar: utc)
        #expect(result.samples.map(\.tokens.total) == [125, 140, 18])
    }

    @Test func missingForkBaselineIsDisclosedInsteadOfChargingAllInheritedTokens() async throws {
        let home = try UsageHome()
        defer { withExtendedLifetime(home) {} }
        try home.write(
            ".codex/sessions/orphan.jsonl",
            [
                #"{"type":"session_meta","payload":{"id":"orphan","forked_from_id":"missing"}}"#,
                codex("2026-12-12T14:00:00Z", 1_000_000, 900_000, 60_000),
                codex("2026-12-12T14:05:00Z", 1_000_020, 900_015, 60_005),
            ])
        let snapshot = try await home.reader.read(now: now, calendar: utc)
        #expect(snapshot.isPartial && snapshot.skippedRecords == 1)
        #expect(snapshot.samples.map(\.tokens) == [TokenCounts(input: 5, cached: 15, output: 5)])
    }

    @Test func logsWrittenBeforeTheWindowAreReadOnlyForAForkParent() async throws {
        func read(age days: Double) async throws -> UsageSnapshot {
            let home = try UsageHome()
            defer { withExtendedLifetime(home) {} }
            let parent = try home.write(
                ".codex/sessions/2026/08/01/parent.jsonl",
                [
                    #"{"type":"session_meta","payload":{"id":"parent"}}"#,
                    codex("2026-08-01T10:00:00Z", 1_000, 500, 100),
                ])
            try home.write(
                ".codex/sessions/2026/12/12/child.jsonl",
                [
                    """
                    {"type":"session_meta","payload":{"id":"child","forked_from_id":"parent",\
                    "timestamp":"2026-12-12T12:00:00Z"}}
                    """,
                    codex("2026-12-12T12:20:00Z", 1_100, 540, 130),
                ])
            let corrupt = try home.write(".codex/sessions/2026/07/01/old.jsonl", ["{not json", "{\"usage\""])
            let claude = try home.write(".claude/projects/p/old.jsonl", ["{\"usage\":"])
            let manager = FileManager.default
            for file in [parent, corrupt, claude] {
                try manager.setAttributes(
                    [.modificationDate: now.addingTimeInterval(-days * 86_400)], ofItemAtPath: file.path)
            }
            return try await home.reader.read(now: now, calendar: utc)
        }
        let stale = try await read(age: 120)
        #expect(!stale.isPartial)
        #expect(stale.samples.map(\.tokens) == [TokenCounts(input: 60, cached: 40, output: 30)])
        let recent = try await read(age: 0)
        #expect(recent.samples == stale.samples)
        #expect(recent.isPartial)
    }

    @Test func cancellationDoesNotReturnPartialTotals() async throws {
        let home = try UsageHome()
        defer { withExtendedLifetime(home) {} }
        let reader = home.reader
        let scan = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await reader.read()
        }
        await #expect(throws: CancellationError.self) { try await scan.value }
    }
}

private final class UsageHome {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let reader: UsageReader

    init() throws {
        reader = UsageReader(home: url)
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
}
