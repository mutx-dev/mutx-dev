import Foundation
import Testing

@testable import MUTX
@testable import MUTXCore

struct HeadlessTests {
    private struct Rule: TidyRule {
        let id: String
        let safety: TidySafety
        var group = TidyGroup.temporary
        let root: URL
        var title: String { "Rule \(id)" }
        var summary: String { "A fixture rule." }
        var defaultHours: Int { 24 }
        func territory(in context: TidyContext) -> [URL] { [root] }
        func findings(in context: TidyContext) async throws -> [TidyFinding] { [] }
        func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {}
    }

    /// Records what the stand-in engine was asked to do.
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _contexts = 0
        private var _applied: [(TidyPlan, TidyTrigger)] = []
        var contexts: Int { lock.withLock { _contexts } }
        var applied: [(TidyPlan, TidyTrigger)] { lock.withLock { _applied } }
        func context() { lock.withLock { _contexts += 1 } }
        func apply(_ plan: TidyPlan, _ trigger: TidyTrigger) {
            lock.withLock { _applied.append((plan, trigger)) }
        }
    }

    private final class Fixture {
        let root = StorageLocation.physical(URL.temporaryDirectory).appending(
            path: "headless-\(UUID().uuidString)")
        var support: URL { root.appending(path: "Support") }
        var scratch: URL { root.appending(path: "scratch") }
        var policyFile: URL { support.appending(path: "policy.json") }
        let calls = Calls()
        var now = Date(timeIntervalSince1970: 2_000_000_000)

        init(automatic: Bool = true) throws {
            try FileManager.default.createDirectory(
                at: scratch.appending(path: "project/.build"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: scratch.appending(path: "projector"), withIntermediateDirectories: true)
            var policy = TidyPolicy()
            policy.automatic = automatic
            try policy.save(to: policyFile)
        }
        deinit { try? FileManager.default.removeItem(at: root) }

        var rules: [any TidyRule] {
            [
                Rule(id: "scratch", safety: .regenerable, root: scratch),
                Rule(id: "checkouts", safety: .irreplaceable, group: .worktrees, root: scratch),
            ]
        }

        func finding(_ rule: String, _ relative: String, bytes: Int64 = 4096) -> TidyFinding {
            TidyFinding(
                rule: rule, path: scratch.appending(path: relative).path, title: relative,
                detail: "Idle fixture.",
                bytes: bytes, lastActivity: now, owner: "Test", action: .trash, fingerprint: "1:2:3:4")
        }

        var findings: [TidyFinding] {
            [
                finding("scratch", "project/.build"), finding("scratch", "projector", bytes: 8192),
                finding("checkouts", "project", bytes: 1 << 20),
            ]
        }

        var environment: HeadlessEnvironment {
            let (support, policyFile, calls, now, rules, findings, home, scratch) = (
                support, policyFile, calls, now, rules, findings, root, scratch
            )
            return HeadlessEnvironment(
                support: support, policyFile: policyFile, now: { now }, rules: { rules },
                context: {
                    calls.context()
                    return TidyContext(
                        home: home, temporary: scratch, now: now,
                        liveness: Liveness(holders: [], programs: [], complete: true),
                        policy: TidyPolicy.load(from: policyFile), projectFolders: [])
                },
                survey: { context, rules in
                    let ids = Set(rules.map(\.id))
                    let kept = findings.filter { ids.contains($0.rule) }
                    return TidySurvey(
                        date: context.now,
                        outcomes: rules.map { rule in
                            .init(
                                rule: rule.id, findings: kept.filter { $0.rule == rule.id }, problem: nil,
                                seconds: 0)
                        }, liveness: context.liveness.summary)
                },
                apply: { plan, trigger, context in
                    calls.apply(plan, trigger)
                    var run = TidyRun(id: "run-1", trigger: trigger, started: context.now)
                    run.entries = plan.findings.map {
                        TidyEntry(
                            id: $0.id, run: run.id, rule: $0.rule, original: $0.path ?? "", trashed: "/Trash/x",
                            bytes: $0.bytes, date: context.now, state: .trashed, restore: nil)
                    }
                    run.finished = context.now
                    return run
                },
                tidy: { trigger, context in
                    let survey = TidySurvey(date: context.now, outcomes: [], liveness: context.liveness.summary)
                    return (survey, TidyRun(id: "run-0", trigger: trigger, started: context.now))
                },
                runs: { [] }, restore: { _ in }, reclaimed: { _ in 0 }, free: { 1 << 30 }, schedule: { "off" })
        }

        var tidier: Tidier { Tidier(environment: environment) }
    }

    private func object(_ report: HeadlessReport) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(report.json.utf8)) as? [String: Any])
    }

    // MARK: Arguments

    @Test func argumentsParseStrictlyAndLeaveAppLaunchesAlone() throws {
        #expect(try Headless.parse([]) == nil)
        #expect(try Headless.parse(["-NSDocumentRevisionsDebugMode", "YES"]) == nil)
        #expect(try Headless.parse(["-h"]) == .help)
        #expect(try Headless.parse(["--status", "--fresh", "--json"]) == .status(json: true, fresh: true))
        #expect(
            try Headless.parse(["--plan", "--rule", "a", "--rule", "b", "--scope", "/x"])
                == .plan(json: false, rules: ["a", "b"], scope: "/x"))
        #expect(
            try Headless.parse(["--apply", "0123456789abcdef", "--json"])
                == .apply("0123456789abcdef", json: true))
        #expect(try Headless.parse(["--tidy"]) == .tidy(.cli, scope: nil, json: false))
        #expect(
            try Headless.parse(["--tidy", "--trigger", "hook", "--scope", "/p"])
                == .tidy(.hook, scope: "/p", json: false))
        #expect(try Headless.parse(["--hook-snippet", "codex"]) == .hookSnippet(.codex))
        #expect(try Headless.parse(["--explain", "relative/path"]) == .explain("relative/path", json: false))
        for invalid in [
            ["--tidy", "--trigger", "mcp"], ["--tidy", "--trigger", "manual"], ["--apply"],
            ["--apply", "--json"],
            ["--status", "--rule", "x"], ["--plan", "--scope", "/a", "--scope", "/b"], ["--frobnicate"],
            ["--rules", "extra"], ["--hook-snippet", "cursor"], ["open", "--status"], ["--plan", "--rule"],
        ] {
            #expect(throws: (any Error).self, "\(invalid)") { try Headless.parse(invalid) }
        }
    }

    @Test func scopesAreBoundedByWholePathComponents() throws {
        #expect(Tidier.within("/a/project/.build", "/a/project"))
        #expect(Tidier.within("/a/project", "/a/project"))
        #expect(!Tidier.within("/a/projector", "/a/project"))
        #expect(Tidier.within("/anything", "/"))
        #expect(Tidier.absolute("/a/b/../c/") == "/a/c")
        #expect(Tidier.physical("/tmp") == "/private/tmp")
        #expect(Tidier.physical("") == nil)

        let fixture = try Fixture()
        let finding = fixture.finding("scratch", "projector")
        #expect(!Tidier.inside(finding, fixture.scratch.appending(path: "project").path))
        #expect(Tidier.inside(finding, nil))
    }

    // MARK: Plans

    @Test func plansRoundTripExpireAndRejectTampering() throws {
        let fixture = try Fixture()
        let plan = TidyPlan(findings: fixture.findings, created: fixture.now)
        try PlanStore.save(plan, creator: .mcp, in: fixture.support, now: fixture.now)
        let saved = try PlanStore.load(
            plan.id, from: fixture.support, now: fixture.now.addingTimeInterval(3599))
        #expect(saved.creator == .mcp && !saved.creator.isPerson)
        #expect(saved.plan.findings == plan.findings)
        #expect(throws: (any Error).self) {
            try PlanStore.load(plan.id, from: fixture.support, now: fixture.now.addingTimeInterval(3601))
        }
        #expect(throws: (any Error).self) {
            try PlanStore.load("../../policy", from: fixture.support, now: fixture.now)
        }
        #expect(throws: (any Error).self) {
            try PlanStore.load("ffffffffffffffff", from: fixture.support, now: fixture.now)
        }

        // Swapping in other findings under the same id must not pass for the approved plan.
        let file = PlanStore.directory(in: fixture.support).appending(path: plan.id + ".json")
        let forged = TidyPlan(findings: Array(fixture.findings.prefix(1)), created: fixture.now)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var text = String(decoding: try encoder.encode(SavedPlan(plan: forged, creator: .cli)), as: UTF8.self)
        text = text.replacingOccurrences(of: forged.id, with: plan.id)
        try Data(text.utf8).write(to: file)
        #expect(throws: (any Error).self) {
            try PlanStore.load(plan.id, from: fixture.support, now: fixture.now)
        }
    }

    @Test func planGroupsByRuleAndApplyHonoursCreator() async throws {
        let fixture = try Fixture()
        let scoped = await fixture.tidier.plan(
            rules: ["scratch"], scope: fixture.scratch.appending(path: "project").path, creator: .cli)
        #expect(scoped.code == HeadlessReport.done)
        let json = try object(scoped)
        #expect(
            Set(json.keys) == ["plan", "created", "expires", "creator", "bytes", "census", "rules", "problems"])
        let groups = try #require(json["rules"] as? [[String: Any]])
        #expect(groups.map { $0["id"] as? String } == ["scratch"])
        #expect(Set(groups[0].keys) == ["id", "title", "safety", "mode", "bytes", "findings"])
        let items = try #require(groups[0]["findings"] as? [[String: Any]])
        #expect(items.count == 1)
        #expect(
            Set(items[0].keys) == [
                "rule", "path", "title", "detail", "bytes", "lastActivity", "owner", "action", "arguments",
            ])
        // A filtered survey says nothing about the whole disk, so it must not overwrite status.
        #expect(TidyStatusFile.load(from: fixture.support) == nil)

        let cliPlan = try #require(json["plan"] as? String)
        let applied = await fixture.tidier.apply(cliPlan, agent: true)
        #expect(applied.code == HeadlessReport.done)
        #expect(fixture.calls.applied.last?.1 == .cli)
        #expect(fixture.calls.applied.last?.0.findings.count == 1)

        let agentPlan = await fixture.tidier.plan(rules: [], scope: nil, creator: .mcp)
        let agentID = try #require(try object(agentPlan)["plan"] as? String)
        #expect(TidyStatusFile.load(from: fixture.support)?.findings == 3)
        let refused = await fixture.tidier.apply(agentID, agent: true)
        #expect(refused.code == HeadlessReport.refused)
        #expect(fixture.calls.applied.count == 1)
        // A person running the CLI may apply what an agent proposed.
        #expect(await fixture.tidier.apply(agentID, agent: false).code == HeadlessReport.done)
        #expect(fixture.calls.applied.last?.0.findings.count == 3)
    }

    // MARK: Tidying

    @Test func tidyStopsBeforeSurveyingWhenAutomaticIsOff() async throws {
        let fixture = try Fixture(automatic: false)
        let report = await fixture.tidier.tidy(trigger: .scheduled, scope: nil)
        #expect(report.code == HeadlessReport.nothing)
        #expect(fixture.calls.contexts == 0)
    }

    @Test func scopedTidyActsOnlyOnAutomaticFindingsUnderTheScope() async throws {
        let fixture = try Fixture()
        let report = await fixture.tidier.tidy(
            trigger: .hook, scope: fixture.scratch.appending(path: "project").path)
        #expect(report.code == HeadlessReport.done)
        let (plan, trigger) = try #require(fixture.calls.applied.first)
        #expect(trigger == .hook)
        #expect(plan.findings.map(\.path) == [fixture.scratch.appending(path: "project/.build").path])
        let json = try object(report)
        #expect(Set(json.keys) == ["run", "trigger", "started", "finished", "bytes", "entries", "skipped"])
    }

    @Test func statusRulesAndProtectReportStableKeys() async throws {
        let fixture = try Fixture()
        let status = try object(await fixture.tidier.status(fresh: true))
        #expect(Set(status.keys) == ["free", "reclaimedToday", "automatic", "schedule", "lastRun", "pending"])
        let pending = try #require(status["pending"] as? [String: Any])
        #expect(pending["automatic"] as? Int == 4096 + 8192)
        #expect(pending["review"] as? Int == 1 << 20)
        #expect(status["lastRun"] is NSNull)

        let rules = try #require(
            JSONSerialization.jsonObject(with: Data(fixture.tidier.rules().json.utf8)) as? [[String: Any]])
        #expect(rules.map { $0["mode"] as? String } == ["automatic", "review"])
        #expect(Set(rules[0].keys) == ["id", "title", "summary", "group", "safety", "mode", "hours"])

        let target = fixture.scratch.appending(path: "project").path
        #expect(fixture.tidier.protect(target).code == HeadlessReport.done)
        #expect(fixture.tidier.protect(target).code == HeadlessReport.nothing)
        #expect(TidyPolicy.load(from: fixture.policyFile).protects(URL(filePath: target + "/.build")))
    }

    // MARK: MCP

    @Test func mcpRoundTripRefusesAgentPlans() async throws {
        let fixture = try Fixture()
        let input = Pipe()
        let output = Pipe()
        let (environment, reading, writing) = (
            fixture.environment, input.fileHandleForReading, output.fileHandleForWriting
        )
        let server = Task { await MCPServer.serve(environment: environment, input: reading, output: writing) }
        var lines = MCPServer.lines(output.fileHandleForReading).makeAsyncIterator()
        func send(_ message: [String: Any]) throws {
            input.fileHandleForWriting.write(
                try JSONSerialization.data(withJSONObject: message) + Data("\n".utf8))
        }
        func receive() async throws -> [String: Any] {
            let line = try #require(await lines.next())
            return try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
        func call(_ id: Int, _ name: String, _ arguments: [String: Any] = [:]) async throws -> (String, Bool) {
            try send([
                "jsonrpc": "2.0", "id": id, "method": "tools/call",
                "params": ["name": name, "arguments": arguments],
            ])
            let response = try await receive()
            #expect(response["id"] as? Int == id)
            let result = try #require(response["result"] as? [String: Any])
            let content = try #require(result["content"] as? [[String: Any]])
            return (try #require(content.first?["text"] as? String), result["isError"] as? Bool ?? true)
        }

        try send([
            "jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"],
        ])
        let initialized = try #require(try await receive()["result"] as? [String: Any])
        #expect(initialized["protocolVersion"] as? String == "2025-06-18")
        try send(["jsonrpc": "2.0", "method": "notifications/initialized"])

        try send(["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        let tools = try #require(
            (try await receive()["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        #expect(
            Set(tools.compactMap { $0["name"] as? String }) == [
                "tidy_status", "tidy_plan", "tidy_apply", "explain_path", "protect_path", "list_rules",
                "worktrees",
            ])
        for tool in tools {
            #expect((tool["inputSchema"] as? [String: Any])?["additionalProperties"] as? Bool == false)
        }
        let apply = try #require(tools.first { $0["name"] as? String == "tidy_apply" })
        #expect((apply["annotations"] as? [String: Any])?["destructiveHint"] as? Bool == true)

        let (planText, planError) = try await call(3, "tidy_plan", ["rules": ["checkouts"]])
        #expect(!planError)
        let plan = try #require(
            (try JSONSerialization.jsonObject(with: Data(planText.utf8)) as? [String: Any])?["plan"] as? String)
        #expect(planText.contains("\"creator\" : \"mcp\""))

        let (refusal, refused) = try await call(4, "tidy_apply", ["plan_id": plan])
        #expect(refused && refusal.contains("made by an agent"))
        #expect(fixture.calls.applied.isEmpty)

        let (_, extraError) = try await call(5, "explain_path", ["path": "/tmp", "force": true])
        #expect(extraError)
        let (_, relativeError) = try await call(6, "protect_path", ["path": "relative"])
        #expect(relativeError)
        let (explained, explainError) = try await call(7, "explain_path", ["path": fixture.scratch.path])
        #expect(!explainError && explained.contains("\"rules\""))

        try send(["jsonrpc": "2.0", "id": 8, "method": "nope"])
        #expect((try await receive()["error"] as? [String: Any])?["code"] as? Int == -32601)

        try input.fileHandleForWriting.close()
        await server.value
    }

    // MARK: Schedule and hooks

    @Test func launchAgentMatchesTheRenderedPlist() throws {
        let resource = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Resources/LaunchAgents/\(TidySchedule.plistName)")
        let shipped = try #require(
            PropertyListSerialization.propertyList(from: Data(contentsOf: resource), format: nil)
                as? NSDictionary)
        let rendered = try #require(
            PropertyListSerialization.propertyList(from: TidySchedule.render(), format: nil) as? NSDictionary)
        #expect(shipped == rendered)
        #expect(rendered["KeepAlive"] == nil)
        #expect(rendered["ProgramArguments"] as? [String] == ["MUTX", "--tidy", "--trigger", "scheduled"])
    }

    @Test func hookSnippetsDetachAndQuoteTheExecutable() throws {
        let claude = Headless.hookSnippet(.claude, executable: "/Apps/It's MUTX.app/Contents/MacOS/MUTX")
        let object = try #require(JSONSerialization.jsonObject(with: Data(claude.json.utf8)) as? [String: Any])
        let groups = try #require((object["hooks"] as? [String: Any])?["SessionEnd"] as? [[String: Any]])
        let hook = try #require((groups.first?["hooks"] as? [[String: Any]])?.first)
        #expect(hook["type"] as? String == "command")
        #expect(
            hook["command"] as? String
                == "/usr/bin/nohup '/Apps/It'\\''s MUTX.app/Contents/MacOS/MUTX' --tidy --trigger hook "
                + "--scope \"$CLAUDE_PROJECT_DIR\" >/dev/null 2>&1 &")
        #expect(Headless.hookSnippet(.codex, executable: "/m").json.contains("--scope \\\"$PWD\\\""))
    }
}
