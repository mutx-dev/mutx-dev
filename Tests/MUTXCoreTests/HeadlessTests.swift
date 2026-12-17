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
        private var _surveyed: [[String]] = []
        private var _prompts: [String] = []
        private var _restored: [String] = []
        private var _approved: [String] = []
        var contexts: Int { lock.withLock { _contexts } }
        var applied: [(TidyPlan, TidyTrigger)] { lock.withLock { _applied } }
        var surveyed: [[String]] { lock.withLock { _surveyed } }
        var prompts: [String] { lock.withLock { _prompts } }
        var restored: [String] { lock.withLock { _restored } }
        var approved: [String] { lock.withLock { _approved } }
        func context() { lock.withLock { _contexts += 1 } }
        func apply(_ plan: TidyPlan, _ trigger: TidyTrigger) {
            lock.withLock { _applied.append((plan, trigger)) }
        }
        func survey(_ rules: [String]) { lock.withLock { _surveyed.append(rules) } }
        func prompt(_ text: String) { lock.withLock { _prompts.append(text) } }
        func restore(_ path: String) { lock.withLock { _restored.append(path) } }
        func approve(_ plan: TidyPlan) { lock.withLock { _approved.append(plan.id) } }
    }

    private final class Fixture {
        let root = StorageLocation.physical(URL.temporaryDirectory).appending(
            path: "headless-\(UUID().uuidString)")
        var support: URL { root.appending(path: "Support") }
        var scratch: URL { root.appending(path: "scratch") }
        var policyFile: URL { support.appending(path: "policy.json") }
        let calls = Calls()
        var now = Date(timeIntervalSince1970: 2_000_000_000)
        /// Whether a person is at the terminal, and whether they approve what they are shown.
        var attended = false
        var approves = false
        var runs: [TidyRun] = []

        init(automatic: Bool = true) throws {
            try FileManager.default.createDirectory(
                at: scratch.appending(path: "project/.build"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: scratch.appending(path: "projector"), withIntermediateDirectories: true)
            var policy = TidyPolicy()
            policy.automatic = automatic
            // Rules that are automatic only by default act unattended once the person has consented.
            policy.consented = ["scratch", "elsewhere"]
            try policy.save(to: policyFile)
        }
        deinit { try? FileManager.default.removeItem(at: root) }

        var rules: [any TidyRule] {
            [
                Rule(id: "scratch", safety: .regenerable, root: scratch),
                Rule(id: "checkouts", safety: .irreplaceable, group: .worktrees, root: scratch),
                Rule(id: "elsewhere", safety: .regenerable, root: root.appending(path: "elsewhere")),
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
            let (attended, approves, runs) = (attended, approves, runs)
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
                    calls.survey(rules.map(\.id))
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
                publish: { survey, context in
                    await TidyExecutor(rules: rules, directory: support).publish(
                        survey: survey, context: context)
                },
                status: { TidyStatus.read(from: support) },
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
                runs: { runs },
                restore: { entries in
                    entries.forEach { calls.restore($0.original) }
                    return [:]
                },
                approve: { calls.approve($0) }, reclaimed: { _ in 0 },
                free: { 1 << 30 },
                schedule: { "off" }, attended: { attended },
                confirm: {
                    calls.prompt($0)
                    return approves
                })
        }

        var tidier: Tidier {
            var environment = environment
            environment.saved = { nil }
            return Tidier(environment: environment)
        }
    }

    private func object(_ report: HeadlessReport) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(report.json.utf8)) as? [String: Any])
    }

    // MARK: Arguments

    @Test func onlyAPersonAtATerminalRunsAttended() {
        #expect(Headless.priority(["--plan"], attended: true) == .attended)
        #expect(Headless.priority(["--tidy"], attended: true) == .attended)
        #expect(Headless.priority(["--undo", "run-1"], attended: true) == .attended)
        #expect(Headless.priority(["--resident", "--enable"], attended: true) == .attended)
        #expect(Headless.priority(["--plan"], attended: false) == .unattended)
        #expect(Headless.priority(["--mcp"], attended: false) == .unattended)
        #expect(Headless.priority(["--tidy", "--trigger", "scheduled"], attended: true) == .unattended)
        #expect(Headless.priority(["--tidy", "--trigger", "hook"], attended: true) == .unattended)
        #expect(Headless.priority(["--resident"], attended: true) == .unattended)
        #expect(Headless.priority(["--sample"], attended: true) == .unattended)
    }

    @Test func argumentsParseStrictlyAndLeaveAppLaunchesAlone() throws {
        #expect(!Headless.requestsCommand(["-appearance", "light"]))
        #expect(Headless.requestsCommand(["--sample"]))
        #expect(throws: Failure.self) { try Headless.parse(["--sample"]) }
        #expect(Headless.requestsCommand(["--sample", "--tidy"]))
        #expect(Headless.requestsCommand(["--status"]))
        #expect(try Headless.parse([]) == nil)
        #expect(try Headless.parse(["-NSDocumentRevisionsDebugMode", "YES"]) == nil)
        #expect(try Headless.parse(["-h"]) == .help)
        #expect(try Headless.parse(["--status", "--fresh", "--json"]) == .status(json: true, fresh: true))
        #expect(
            try Headless.parse(["--plan", "--rule", "a", "--rule", "b", "--scope", "/x"])
                == .plan(json: false, rules: ["a", "b"], scope: "/x"))
        #expect(
            try Headless.parse(["--plan", "--cached", "--json"])
                == .plan(json: true, rules: [], scope: nil, cached: true))
        #expect(
            try Headless.parse(["--apply", "0123456789abcdef", "--json"])
                == .apply("0123456789abcdef", json: true))
        #expect(try Headless.parse(["--tidy"]) == .tidy(.cli, scope: nil, json: false))
        #expect(try Headless.parse(["--recovery"]) == .recovery(nil, json: false))
        #expect(try Headless.parse(["--recovery", "--json"]) == .recovery(nil, json: true))
        #expect(try Headless.parse(["--recovery", "run-1", "--json"]) == .recovery("run-1", json: true))
        #expect(try Headless.parse(["--undo", "run-1"]) == .undo("run-1", json: false))
        #expect(
            try Headless.parse(["--undo", "run-1", "--json", "--entry", "abc"])
                == .undo("run-1", entry: "abc", json: true))
        #expect(
            try Headless.parse(["--tidy", "--trigger", "hook", "--scope", "/p"])
                == .tidy(.hook, scope: "/p", json: false))
        #expect(try Headless.parse(["--hook-snippet", "codex"]) == .hookSnippet(.codex))
        #expect(try Headless.parse(["--explain", "relative/path"]) == .explain("relative/path", json: false))
        #expect(try Headless.parse(["--coverage", "--json"]) == .coverage(json: true))
        #expect(try Headless.parse(["--index"]) == .index(json: false, verify: false))
        #expect(try Headless.parse(["--index", "--verify", "--json"]) == .index(json: true, verify: true))
        #expect(
            try Headless.parse(["--index", "--scope", "/tmp/x"])
                == .index(json: false, verify: false, scope: "/tmp/x"))
        #expect(try Headless.parse(["--index", "--bench"]) == .index(json: false, verify: false, bench: true))
        #expect(try Headless.parse(["--size", "/p"]) == .size("/p", since: nil, json: false))
        #expect(
            try Headless.parse(["--size", "/p", "--since", "7", "--json"]) == .size("/p", since: 7, json: true))
        #expect(try Headless.parse(["--resident"]) == .resident(seconds: nil, enable: nil, json: false))
        #expect(
            try Headless.parse(["--resident", "--seconds", "30"])
                == .resident(seconds: 30, enable: nil, json: false))
        #expect(
            try Headless.parse(["--resident", "--enable"]) == .resident(seconds: nil, enable: true, json: false)
        )
        #expect(
            try Headless.parse(["--resident", "--disable", "--json"])
                == .resident(seconds: nil, enable: false, json: true))
        #expect(try Headless.parse(["--purge-page-cache"]) == .purgePageCache)
        #expect(try Headless.parse(["--forget-corrections"]) == .forgetCorrections(nil, json: false))
        #expect(try Headless.parse(["--forget-corrections", "--json"]) == .forgetCorrections(nil, json: true))
        #expect(
            try Headless.parse(["--forget-corrections", "scratch", "--json"])
                == .forgetCorrections("scratch", json: true))
        for invalid in [
            ["--recovery", "one", "two"], ["--recovery", "--entry", "one"],
            ["--undo", "run-1", "--entry"], ["--undo", "run-1", "--entry", "a", "--entry", "b"],
            ["--tidy", "--trigger", "mcp"], ["--tidy", "--trigger", "manual"], ["--apply"],
            ["--apply", "--json"],
            ["--status", "--rule", "x"], ["--plan", "--scope", "/a", "--scope", "/b"], ["--frobnicate"],
            ["--rules", "extra"], ["--coverage", "--rule", "x"], ["--index", "--fresh"],
            ["--hook-snippet", "cursor"],
            ["open", "--status"], ["--plan", "--rule"], ["--forget-corrections", "a", "b"],
            ["--size"], ["--size", "/p", "--since", "x"], ["--resident", "--enable", "--disable"],
            ["--resident", "--seconds", "0"], ["--status", "--bench"],
            ["--purge-page-cache", "--json"],
        ] {
            #expect(throws: (any Error).self, "\(invalid)") { try Headless.parse(invalid) }
        }
    }

    @Test func folderSizesComeFromTheResidentSnapshot() async throws {
        let fixture = try Fixture()
        let project = fixture.scratch.appending(path: "project")
        try Data(repeating: 1, count: 40_000).write(to: project.appending(path: ".build/object"))
        let scope = DiskIndexScope(
            home: fixture.root, temporary: fixture.root.appending(path: "T"),
            shared: fixture.root.appending(path: "shared"), fullDiskAccess: true, system: [])
        let index = try DiskIndex.build(scope, volume: "", cursor: 0, created: Date())
        let folder = fixture.support.appending(path: "index")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let writer = SharedIndexWriter(directory: folder, scope: scope)
        defer { writer.retire() }
        _ = try writer.publish(index, touched: nil, cursor: 0, uncertain: false)
        var environment = fixture.environment
        environment.sharedIndex = { SharedIndex.open(in: folder) }
        let tidier = Tidier(environment: environment)

        let report = try object(await tidier.size(project.path, since: 0))
        #expect(report["bytes"] as? Int64 == index.subtree(project.path)?.bytes)
        #expect(report["generation"] as? Int == 1)
        #expect(
            (report["children"] as? [[String: Any]])?.compactMap { $0["path"] as? String } == [
                project.appending(path: ".build").path
            ])
        #expect((report["changes"] as? [[String: Any]])?.isEmpty == false)
        #expect(
            await tidier.size(fixture.root.appending(path: "absent").path, since: nil).code
                == HeadlessReport.nothing)

        // Without a resident there are no generations to compare.
        environment.sharedIndex = { nil }
        #expect(
            await Tidier(environment: environment).size(project.path, since: 3).code == HeadlessReport.error)
    }

    @Test func coverageReportsRulesAndProjectWorkApart() async throws {
        let fixture = try Fixture()
        var environment = fixture.environment
        environment.coverage = { context, rules in
            #expect(rules.map(\.id) == ["scratch", "checkouts", "elsewhere"])
            return CoverageReport(
                date: context.now, used: 900, free: 100, measured: 400, explained: 100, project: 200,
                areas: [], unexplained: [.init(path: "/x", bytes: 300, explained: 0, project: 200, rules: [])],
                unreadable: ["/locked"])
        }
        let report = await Tidier(environment: environment).coverage()
        #expect(report.code == HeadlessReport.done)
        let object = try object(report)
        #expect(object["ratio"] as? Double == 0.25)
        #expect(object["projectRatio"] as? Double == 0.5)
        let first = try #require((object["unexplained"] as? [[String: Any]])?.first)
        #expect(first["unexplained"] as? Int == 100)
        #expect(report.text.contains("Known project work\t50%"))
    }

    @Test func coverageShowsHowEveryByteAddsUpToWhatMacOSReports() async throws {
        let fixture = try Fixture()
        var environment = fixture.environment
        environment.coverage = { context, _ in
            let usage = APFSUsage(
                container: "disk3", capacity: 10_000, free: 3_000,
                volumes: [
                    .init(name: "Data", roles: ["Data"], device: "disk3s5", used: 6_000),
                    .init(name: "VM", roles: ["VM"], device: "disk3s6", used: 900),
                ], data: "disk3s5", others: [])
            let reconciliation = Reconciliation(
                usage: usage, used: 7_000, purgeable: 40, drift: 0,
                measured: .init(
                    explained: 1_000, project: 1_000, personal: 2_000, system: 1_000, unexplained: 500),
                privileged: nil, unreadable: 2)
            return CoverageReport(
                date: context.now, used: 7_000, free: 3_000, measured: 5_500, explained: 1_000, project: 1_000,
                personal: 2_000, system: 1_000, areas: [], unreadable: ["/private/var/db"],
                rootOnly: ["/private/var/db"], reconciliation: reconciliation)
        }
        let report = await Tidier(environment: environment).coverage()
        let object = try object(report)
        #expect(object["unexplainedBytes"] as? Int == 500)
        let reconciliation = try #require(object["reconciliation"] as? [String: Any])
        #expect(reconciliation["total"] as? Int == 7_000 && reconciliation["balanced"] as? Bool == true)
        let lines = try #require(reconciliation["lines"] as? [[String: Any]])
        #expect(lines.first { $0["id"] as? String == "unattributed" }?["bytes"] as? Int == 500)
        #expect(object["rootOnly"] as? [String] == ["/private/var/db"])
        #expect(report.text.contains("Your files\t36%"))
        #expect(report.text.contains("Not measured"))
        #expect(report.text.contains("VM (VM) (reported by macOS)"))
        #expect(report.text.contains("within"))
    }

    @Test func plansShowWhatTheyFreeBesideTheirSize() async throws {
        let fixture = try Fixture()
        var environment = fixture.environment
        environment.freeable = { findings in
            findings.map { finding in
                var measured = finding
                measured.freeable = .unmeasured(finding.bytes)
                return measured
            }
        }
        let report = await Tidier(environment: environment).plan(
            rules: ["scratch"], scope: fixture.scratch.appending(path: "project").path, creator: .cli)
        #expect(report.text.contains("4 KB, frees 4 KB: MUTX couldn’t measure what it frees in time"))
        #expect(try object(report)["freeable"] as? Int == 4096)
        #expect(report.text.contains("when Trash is emptied"))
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

    @Test func reportsStayInListingsAndOutOfFreshAndCachedPlans() async throws {
        let fixture = try Fixture()
        var environment = fixture.environment
        let context = await environment.context()
        let kept = TidyFinding(
            rule: "checkouts", path: fixture.scratch.path, title: "Work",
            detail: "Local edits", bytes: 50_000, lastActivity: nil, owner: "Dot",
            action: .report, fingerprint: "fixture")
        let survey = TidySurvey(
            date: context.now,
            outcomes: [
                .init(rule: "checkouts", findings: [kept], problem: nil, seconds: 0)
            ], liveness: context.liveness.summary)
        environment.saved = { survey }
        environment.survey = { _, _ in survey }
        let tidier = Tidier(environment: environment)
        #expect(await tidier.worktrees().text.contains(fixture.scratch.path))
        for cached in [false, true] {
            let report = await tidier.plan(rules: [], scope: nil, creator: .cli, cached: cached)
            let result = try object(report)
            #expect(report.code == HeadlessReport.nothing)
            #expect(result["plan"] is NSNull)
            #expect(result["bytes"] as? Int == 0)
            #expect(result["freeable"] as? Int == 0)
        }
    }

    @Test func plansRoundTripExpireAndRejectTampering() throws {
        let fixture = try Fixture()
        let plan = TidyPlan(findings: fixture.findings, created: fixture.now)
        try PlanStore.save(plan, creator: .mcp, in: fixture.support)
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

    @Test func aCachedPlanReadsTheLastSurveyWithoutSurveying() async throws {
        let fixture = try Fixture()
        var environment = fixture.environment
        environment.saved = { nil }
        let none = await Tidier(environment: environment).plan(
            rules: [], scope: nil, creator: .cli, cached: true)
        #expect(none.code == HeadlessReport.error)

        let date = fixture.now.addingTimeInterval(-2 * 3600)
        let findings = fixture.findings
        environment.saved = {
            TidySurvey(
                date: date,
                outcomes: ["scratch", "checkouts", "retired"].map { rule in
                    .init(rule: rule, findings: findings.filter { $0.rule == rule }, problem: nil, seconds: 0)
                }, liveness: Liveness(holders: [], programs: [], complete: true).summary)
        }
        let report = await Tidier(environment: environment).plan(
            rules: ["scratch"], scope: nil, creator: .cli, cached: true)
        #expect(fixture.calls.surveyed.isEmpty)
        let json = try object(report)
        #expect(json["cached"] as? Bool == true)
        let groups = try #require(json["rules"] as? [[String: Any]])
        #expect(groups.map { $0["id"] as? String } == ["scratch"])
        // A plan is as old as the survey it came from, so an old one can't be applied.
        #expect(json["created"] as? String == json["surveyed"] as? String)
        #expect(report.text.contains("can’t be applied"))
    }

    @Test func planGroupsByRuleAndHasOneShape() async throws {
        let fixture = try Fixture()
        let scoped = await fixture.tidier.plan(
            rules: ["scratch"], scope: fixture.scratch.appending(path: "project").path, creator: .cli)
        #expect(scoped.code == HeadlessReport.done)
        let json = try object(scoped)
        let keys: Set<String> = [
            "plan", "created", "expires", "creator", "bytes", "freeable", "census", "rules", "problems",
            "surveyed", "cached",
        ]
        #expect(Set(json.keys) == keys)
        let groups = try #require(json["rules"] as? [[String: Any]])
        #expect(groups.map { $0["id"] as? String } == ["scratch"])
        #expect(Set(groups[0].keys) == ["id", "title", "safety", "mode", "bytes", "findings"])
        let items = try #require(groups[0]["findings"] as? [[String: Any]])
        #expect(items.count == 1)
        #expect(
            Set(items[0].keys) == [
                "rule", "path", "title", "detail", "bytes", "lastActivity", "owner", "action", "arguments",
                "asksFirst", "freeable", "freeableNote",
            ])
        #expect(items[0]["asksFirst"] is NSNull)
        // A filtered survey says nothing about the whole disk, so it must not overwrite status.
        #expect(TidyStatus.read(from: fixture.support) == nil)
        // Rules whose territory can't reach the scope aren't surveyed at all.
        #expect(fixture.calls.surveyed.last == ["scratch"])

        let empty = await fixture.tidier.plan(
            rules: [], scope: fixture.root.appending(path: "elsewhere").path, creator: .cli)
        #expect(empty.code == HeadlessReport.nothing)
        let emptyJSON = try object(empty)
        #expect(Set(emptyJSON.keys) == keys)
        #expect(emptyJSON["plan"] is NSNull)
        #expect((emptyJSON["rules"] as? [Any])?.isEmpty == true)
        #expect(fixture.calls.surveyed.last == ["elsewhere"])

        let whole = await fixture.tidier.plan(rules: [], scope: nil, creator: .script)
        #expect(try object(whole)["creator"] as? String == "script")
        #expect(TidyStatus.read(from: fixture.support)?.pending.items == 3)
    }

    @Test func confirmationListsEveryItemWhenAutomaticIsOff() async throws {
        let fixture = try Fixture(automatic: false)
        let report = await fixture.tidier.plan(rules: [], scope: nil, creator: .cli)
        let id = try #require(try object(report)["plan"] as? String)
        #expect(await fixture.tidier.apply(id, by: .commandLine).code == HeadlessReport.refused)
        fixture.attended = true
        #expect(await fixture.tidier.apply(id, by: .commandLine).code == HeadlessReport.refused)
        let prompt = try #require(fixture.calls.prompts.last)
        #expect(prompt.contains("checkouts") && prompt.contains(".build"))
        #expect(fixture.calls.applied.isEmpty)
        #expect(fixture.calls.approved.isEmpty)
    }

    @Test func onlyPeopleApproveReviewFindings() async throws {
        let fixture = try Fixture()
        func plan(_ rules: [String], _ creator: SavedPlan.Creator) async throws -> String {
            try #require(
                try object(await fixture.tidier.plan(rules: rules, scope: nil, creator: creator))["plan"]
                    as? String)
        }

        // An agent may apply a person's plan, but never one an agent or a script made.
        let personal = try await plan(["scratch"], .cli)
        #expect(await fixture.tidier.apply(personal, by: .agent).code == HeadlessReport.done)
        #expect(fixture.calls.applied.last?.1 == .cli)
        for creator in [SavedPlan.Creator.mcp, .script] {
            let id = try await plan([], creator)
            let refused = await fixture.tidier.apply(id, by: .agent)
            #expect(refused.code == HeadlessReport.refused)
            #expect(!refused.text.contains("mutx") && !refused.text.contains("--apply"))
        }
        #expect(fixture.calls.applied.count == 1)

        // Review findings from the command line need a person at the terminal who confirms them.
        let mixed = try await plan([], .mcp)
        #expect(await fixture.tidier.apply(mixed, by: .commandLine).code == HeadlessReport.refused)
        #expect(fixture.calls.prompts.isEmpty)
        fixture.attended = true
        #expect(await fixture.tidier.apply(mixed, by: .commandLine).code == HeadlessReport.refused)
        let prompt = try #require(fixture.calls.prompts.last)
        #expect(prompt.contains("checkouts") && !prompt.contains(".build"))
        #expect(fixture.calls.applied.count == 1)
        #expect(fixture.calls.approved.isEmpty)
        fixture.approves = true
        #expect(await fixture.tidier.apply(mixed, by: .commandLine).code == HeadlessReport.done)
        #expect(fixture.calls.applied.last?.0.findings.count == 3)
        #expect(fixture.calls.approved == [mixed])

        // Automatic findings need no one, as with --tidy.
        fixture.attended = false
        let automatic = try await plan(["scratch"], .script)
        let prompts = fixture.calls.prompts.count
        #expect(await fixture.tidier.apply(automatic, by: .commandLine).code == HeadlessReport.done)
        #expect(fixture.calls.prompts.count == prompts)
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
        #expect(
            Set(json.keys) == [
                "run", "trigger", "started", "finished", "bytes", "promised", "inTrash", "deleted", "retained",
                "space",
                "purge", "entries",
                "skipped",
            ])
    }

    @Test func runsNeverOverlap() async throws {
        let fixture = try Fixture()
        let lock = try #require(try FileLock.attempt(FileLock.runs(in: fixture.support)))
        defer { FileLock.release(lock) }
        let scope = fixture.scratch.appending(path: "project").path
        #expect(await fixture.tidier.tidy(trigger: .hook, scope: scope).code == HeadlessReport.nothing)
        #expect(await fixture.tidier.tidy(trigger: .scheduled, scope: nil).code == HeadlessReport.nothing)
        #expect(await fixture.tidier.tidy(trigger: .mcp, scope: nil).code == HeadlessReport.refused)
        #expect(fixture.calls.contexts == 0)
    }

    /// The engine takes `tidy.lock` itself while it acts; a second descriptor in this process would be refused.
    @Test func headlessRunsLeaveTheLockToTheEngine() async throws {
        let fixture = try Fixture()
        var environment = fixture.environment
        let support = fixture.support
        let free = Calls()
        environment.apply = { plan, trigger, context in
            if let descriptor = try? FileLock.attempt(FileLock.runs(in: support)) {
                FileLock.release(descriptor)
                free.apply(plan, trigger)
            }
            return TidyRun(id: "run-1", trigger: trigger, started: context.now)
        }
        let tidier = Tidier(environment: environment)
        _ = await tidier.tidy(trigger: .hook, scope: fixture.scratch.appending(path: "project").path)
        let id = try #require(
            try object(await tidier.plan(rules: ["scratch"], scope: nil, creator: .cli))["plan"] as? String)
        _ = await tidier.apply(id, by: .commandLine)
        #expect(free.applied.count == 2)
    }

    @Test func aRunThatFindsTheEngineBusyYields() async throws {
        let fixture = try Fixture()
        var environment = fixture.environment
        environment.apply = { _, trigger, context in
            var run = TidyRun(id: "run-1", trigger: trigger, started: context.now)
            run.skipped = [.busy]
            return run
        }
        let report = await Tidier(environment: environment).tidy(
            trigger: .hook, scope: fixture.scratch.appending(path: "project").path)
        #expect(report.code == HeadlessReport.nothing)
    }

    @Test func undoRestoresOneUnambiguousRun() async throws {
        let fixture = try Fixture()
        func run(_ id: String, _ paths: [String]) -> TidyRun {
            var run = TidyRun(id: id, trigger: .cli, started: fixture.now)
            run.entries = paths.map {
                TidyEntry(
                    id: $0, run: id, rule: "scratch", original: $0, trashed: "/Trash" + $0, bytes: 1,
                    date: fixture.now, state: $0.hasSuffix("gone") ? .purged : .trashed, restore: nil)
            }
            return run
        }
        fixture.runs = [run("a", ["/x/one", "/x/gone"]), run("b", ["/y"]), run("b", ["/z"])]
        let undone = await fixture.tidier.undo("a")
        #expect(undone.code == HeadlessReport.done)
        #expect(fixture.calls.restored == ["/x/one"])
        #expect(await fixture.tidier.undo("b").code == HeadlessReport.refused)
        #expect(await fixture.tidier.undo("c").code == HeadlessReport.error)
        #expect(fixture.calls.restored == ["/x/one"])
    }

    @Test func recoveryOnlyReadsReceiptsAndMCPCanRestoreOneExactEntry() async throws {
        let fixture = try Fixture()
        #expect(await fixture.tidier.recovery().code == HeadlessReport.nothing)
        var run = TidyRun(id: "run-a", trigger: .manual, started: fixture.now)
        let revision = String(repeating: "a", count: 40)
        let tree = TidyEntry.Worktree(common: "/workspace/app/.git", head: revision, branch: nil)
        run.entries = [
            TidyEntry(
                id: "one", run: run.id, rule: "idle-dependencies", original: "/project/node_modules",
                trashed: "/Trash/one", bytes: 42, date: fixture.now, state: .trashed, restore: "never-echo"),
            TidyEntry(
                id: "two", run: run.id, rule: "scratch", original: "/scratch", trashed: "/Trash/two",
                bytes: 4, date: fixture.now, state: .trashed, restore: nil),
            TidyEntry(
                id: "three", run: run.id, rule: "landed-agent-worktrees", original: "/workspace/old",
                trashed: "/Trash/gone", bytes: 17, date: fixture.now, state: .purged,
                restore: "never-echo", worktree: tree),
            TidyEntry(
                id: "four", run: run.id, rule: "toolchain", original: "/bin/tool never-echo",
                trashed: nil, bytes: 1, date: fixture.now, state: .removed, restore: nil),
        ]
        let history = TidyRun(id: "old", trigger: .hook, started: fixture.now)
        fixture.runs = [run, history]
        var environment = fixture.environment
        environment.undoable = { _ in ["one", "two"] }
        let tidier = Tidier(environment: environment)
        let report = await tidier.recovery()
        let runs = try #require(try object(report)["runs"] as? [[String: Any]])
        #expect(runs.count == 1 && runs.first?["run"] as? String == run.id)
        let entries = try #require(runs.first?["entries"] as? [[String: Any]])
        #expect(entries.count == 4)
        #expect(entries[0]["undoable"] as? Bool == true)
        #expect(entries[0]["undo"] as? [String] == ["mutx", "--undo", run.id, "--entry", "one"])
        #expect(entries[2]["undoable"] as? Bool == false && entries[2]["undo"] is NSNull)
        let saved = try #require(entries[2]["worktree"] as? [String: Any])
        #expect(saved["head"] as? String == revision && saved["branch"] is NSNull)
        #expect(saved["common"] as? String == tree.common && entries[3]["path"] is NSNull)
        #expect(!report.json.contains("never-echo") && !report.text.contains("never-echo"))
        #expect(await tidier.recovery("no-such-run").code == HeadlessReport.error)
        #expect(await tidier.recovery(history.id).code == HeadlessReport.nothing)
        let response = await MCPServer.call("recovery", ["run_id": run.id], tidier)
        let text = try #require((response["content"] as? [[String: Any]])?.first?["text"] as? String)
        #expect(text == report.json && response["isError"] as? Bool == false)
        #expect(fixture.calls.contexts == 0 && fixture.calls.surveyed.isEmpty && fixture.calls.restored.isEmpty)
        let invalid = await MCPServer.call("recovery", ["run_id": false], tidier)
        #expect(invalid["isError"] as? Bool == true)
        let blanket = await MCPServer.call("tidy_undo", ["run_id": run.id], tidier)
        #expect(blanket["isError"] as? Bool == true)
        let missing = await MCPServer.call("tidy_undo", ["run_id": run.id, "entry_id": "unknown"], tidier)
        #expect(missing["isError"] as? Bool == true)
        #expect(await tidier.undo(run.id, entry: "three").code == HeadlessReport.nothing)
        #expect(fixture.calls.restored.isEmpty)
        let selected = await MCPServer.call("tidy_undo", ["run_id": run.id, "entry_id": "two"], tidier)
        #expect(selected["isError"] as? Bool == false && fixture.calls.restored == ["/scratch"])
        #expect(await tidier.undo(run.id, entry: "one").code == HeadlessReport.done)
        #expect(fixture.calls.restored == ["/scratch", "/project/node_modules"])
    }

    @Test func recoveryGivesDeveloperRebuildStepsWithoutReadingProjectsOrReceiptCommands() async throws {
        let fixture = try Fixture()
        var run = TidyRun(id: "dev", trigger: .manual, started: fixture.now)
        func receipt(_ rule: String, _ path: String, tree: TidyEntry.Worktree? = nil) -> TidyEntry {
            TidyEntry(
                id: path, run: "dev", rule: rule, original: path, trashed: "/Trash/absent", bytes: 42,
                date: fixture.now, state: .trashed, restore: "do-not-run", worktree: tree)
        }
        let tree = TidyEntry.Worktree(
            common: "/code/main/.git", head: String(repeating: "a", count: 40), branch: "experiment")
        run.entries = [
            receipt("developer-outputs", "/code/app/src/__pycache__"),
            receipt("developer-caches", "/home/user/.npm/_cacache"),
            receipt("developer-caches", "/home/user/Library/Caches/Chromium/Default/Cache"),
            receipt("developer-caches", "/home/user/Library/Caches/new-tool"),
            receipt("developer-worktrees", "/code/test", tree: tree),
        ]
        fixture.runs = [run]
        let report = await fixture.tidier.recovery()
        let runs = try #require(try object(report)["runs"] as? [[String: Any]])
        let entries = try #require(runs.first?["entries"] as? [[String: Any]])
        let steps = entries.compactMap { $0["recreate"] as? [String: Any] }
        #expect(
            steps.compactMap { $0["kind"] as? String } == [
                "developer-output", "cache", "cache", "cache", "linked-worktree",
            ])
        #expect(steps.allSatisfy { ($0["steps"] as? [String])?.isEmpty == false })
        #expect(report.text.contains("Python") && report.text.contains("npm"))
        #expect(report.text.contains("web assets") && report.text.contains("owning tool"))
        #expect(report.text.contains("branch") && report.text.contains("recorded commit"))
        #expect(!report.text.contains("do-not-run") && !report.json.contains("do-not-run"))
        #expect(fixture.calls.contexts == 0 && fixture.calls.surveyed.isEmpty && fixture.calls.restored.isEmpty)
    }

    @Test func recoveryChecksTheTrashIdentityAndKeepsTheVerifiedRevisionAfterRemoval() async throws {
        let fixture = try TidyFixture()
        let project = try fixture.folder("home/project")
        _ = try fixture.file("home/project/README")
        let rule = StubRule(id: "verified-github-checkouts", safety: .irreplaceable)
        let revision = String(repeating: "b", count: 40)
        let finding = try fixture.finding(
            project, rule: rule.id, action: TidyAction(.trash, ["octo", "project", "main", revision]))
        let executor = fixture.executor([rule])
        let run = await executor.apply(
            TidyPlan(findings: [finding], created: Date()), trigger: .manual, context: fixture.context())
        let entry = try #require(run.entries.first)
        let target = URL(filePath: try #require(entry.trashed))
        let receipt = TidyEntry.Repository(owner: "octo", name: "project", branch: "main", head: revision)
        #expect(entry.repository == receipt)
        let journal = TidyJournal(directory: fixture.support)
        #expect(await journal.runs().first?.entries.first?.repository == receipt)
        #expect(await journal.undoable([entry]) == [entry.id])
        let support = fixture.support.appending(path: "journal.jsonl")
        let contents = try Data(contentsOf: support)
        let manager = FileManager.default
        try manager.createDirectory(at: project, withIntermediateDirectories: false)
        #expect(await journal.undoable([entry]).isEmpty)
        try manager.removeItem(at: project)
        let moved = fixture.trash.appending(path: "different")
        try manager.moveItem(at: target, to: moved)
        try manager.createDirectory(at: target, withIntermediateDirectories: false)
        #expect(await journal.undoable([entry]).isEmpty)
        var environment = HeadlessEnvironment.live
        environment.runs = { await journal.runs() }
        environment.undoable = { await journal.undoable($0) }
        let report = await Tidier(environment: environment).recovery(run.id)
        let rows = try #require(try object(report)["runs"] as? [[String: Any]])
        let row = try #require((rows.first?["entries"] as? [[String: Any]])?.first)
        #expect(row["undoable"] as? Bool == false && row["undo"] is NSNull)
        #expect(
            row["repository"] as? [String: String] == [
                "owner": "octo", "name": "project", "branch": "main", "head": revision,
            ])
        #expect(!report.json.contains("https://") && report.text.contains(revision))
        #expect(try Data(contentsOf: support) == contents)
        #expect(!manager.fileExists(atPath: project.path))
        try manager.removeItem(at: target)
        try manager.moveItem(at: moved, to: target)
        #expect(await executor.restore([entry]).isEmpty)
        #expect(await journal.undoable([entry]).isEmpty)
        #expect(await journal.redoable([entry.id]) == false)
        let redo = await executor.redo([entry], context: fixture.context())
        #expect(redo.entries.isEmpty && redo.skipped.first?.reason.contains("GitHub") == true)
        #expect(manager.fileExists(atPath: project.path))
    }

    @Test func oldCleanupReceiptsStillDecodeWithoutGitMetadata() throws {
        let old = Data(
            #"{"id":"x","run":"r","rule":"scratch","original":"/local/path","date":0,"state":"trashed","bytes":2}"#
                .utf8)
        let entry = try JSONDecoder().decode(TidyEntry.self, from: old)
        #expect(entry.worktree == nil && entry.repository == nil && entry.original == "/local/path")
        let encoded = try JSONEncoder().encode(entry)
        #expect(try JSONDecoder().decode(TidyEntry.self, from: encoded) == entry)
    }

    @Test func explainChecksTheGivenPathAndWorktreesListTheirGroup() async throws {
        let fixture = try Fixture()
        let link = fixture.root.appending(path: "link")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: fixture.scratch.appending(path: "project"))
        let explained = try object(await fixture.tidier.explain(link.path))
        #expect(
            Set(explained.keys) == [
                "path", "physical", "protected", "blocker", "holder", "rules", "findings", "corrections",
                "demoted",
            ])
        #expect(explained["path"] as? String == link.path)
        #expect(explained["physical"] as? String == fixture.scratch.appending(path: "project").path)
        #expect((explained["blocker"] as? String)?.contains("symbolic link") == true)
        #expect(explained["rules"] as? [String] == ["scratch", "checkouts"])
        #expect((explained["findings"] as? [Any])?.count == 2)

        let direct = try object(await fixture.tidier.explain(fixture.scratch.appending(path: "projector").path))
        #expect(direct["blocker"] is NSNull)

        let worktrees = try #require(
            JSONSerialization.jsonObject(with: Data(await fixture.tidier.worktrees().json.utf8))
                as? [[String: Any]])
        #expect(worktrees.map { $0["id"] as? String } == ["checkouts"])
    }

    @Test func partialWorktreeListingsKeepTheArrayAndNameMissingEvidence() async throws {
        let fixture = try Fixture()
        var environment = fixture.environment
        environment.survey = { context, _ in
            TidySurvey(
                date: context.now,
                outcomes: [
                    .init(rule: "checkouts", findings: [], problem: "Inspection timed out.", seconds: 1)
                ], liveness: Liveness(holders: [], programs: [], complete: false).summary)
        }
        let report = await Tidier(environment: environment).worktrees()
        let groups = try #require(
            JSONSerialization.jsonObject(with: Data(report.json.utf8)) as? [[String: Any]])
        #expect(report.code == HeadlessReport.refused && groups.count == 1)
        #expect(groups.first?["problem"] as? String == "Inspection timed out.")
        #expect(groups.first?["census"] as? Bool == false && report.text.contains(Tidier.censusNote))
        #expect(!report.text.contains("No worktree findings"))
        environment.survey = { context, _ in
            TidySurvey(date: context.now, outcomes: [], liveness: context.liveness.summary)
        }
        let cancelled = await Tidier(environment: environment).worktrees()
        #expect(
            cancelled.code == HeadlessReport.refused && cancelled.json.contains("Inspection didn’t finish."))
        #expect(!cancelled.text.contains("No worktree findings"))
        let held = TidyFinding(
            rule: "checkouts", path: fixture.scratch.path, title: "Work",
            detail: "Held because of ignored proof.", bytes: 700, lastActivity: nil, owner: "Dot",
            action: .report, fingerprint: "fixture")
        environment.survey = { context, _ in
            TidySurvey(
                date: context.now,
                outcomes: [
                    .init(rule: "checkouts", findings: [held], problem: nil, seconds: 1)
                ], liveness: context.liveness.summary)
        }
        let complete = await Tidier(environment: environment).worktrees()
        #expect(complete.code == HeadlessReport.done && complete.text.contains(held.detail))
    }

    @Test func protectKeepsAHandEditedPolicyAndRefusesAnUnreadableOne() throws {
        let fixture = try Fixture()
        let edited = Data(#"{"automatic":true,"protected":["/kept"],"note":"by hand"}"#.utf8)
        try edited.write(to: fixture.policyFile)
        let report = fixture.tidier.protect("/added")
        // Missing keys take their defaults, so the hand-edited file stays readable.
        #expect(report.code == HeadlessReport.done)
        #expect(try object(report)["policyReadable"] as? Bool == true)
        let saved = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: fixture.policyFile)) as? [String: Any])
        #expect(saved["protected"] as? [String] == ["/kept", "/added"])
        #expect(saved["note"] as? String == "by hand" && saved["automatic"] as? Bool == true)

        let broken = Data("{ not json".utf8)
        try broken.write(to: fixture.policyFile)
        #expect(fixture.tidier.protect("/other").code == HeadlessReport.error)
        #expect(try Data(contentsOf: fixture.policyFile) == broken)
    }

    @Test func statusRulesAndProtectReportStableKeys() async throws {
        let fixture = try Fixture()
        let status = try object(await fixture.tidier.status(fresh: true))
        #expect(
            Set(status.keys) == [
                "free", "reclaimedToday", "automatic", "schedule", "lastRun", "pending", "demotedScopes",
                "indexer",
            ])
        #expect(status["demotedScopes"] as? Int == 0)
        // No resident indexer in the fixture.
        #expect(status["indexer"] is NSNull)
        let pending = try #require(status["pending"] as? [String: Any])
        #expect(pending["automatic"] as? Int == 4096 + 8192)
        #expect(pending["review"] as? Int == 1 << 20)
        #expect(status["lastRun"] is NSNull)

        let rules = try #require(
            JSONSerialization.jsonObject(with: Data(fixture.tidier.rules().json.utf8)) as? [[String: Any]])
        #expect(rules.map { $0["mode"] as? String } == ["automatic", "review", "automatic"])
        #expect(Set(rules[0].keys) == ["id", "title", "summary", "group", "safety", "mode", "hours"])

        let target = fixture.scratch.appending(path: "project").path
        #expect(fixture.tidier.protect(target).code == HeadlessReport.done)
        #expect(fixture.tidier.protect(target).code == HeadlessReport.nothing)
        #expect(TidyPolicy.load(from: fixture.policyFile).protects(URL(filePath: target + "/.build")))
    }

    // MARK: Corrections

    @Test func explainAndStatusShowWhatThePersonCorrected() async throws {
        let fixture = try Fixture()
        let projector = fixture.scratch.appending(path: "projector").path
        try TidyPolicy.update(at: fixture.policyFile) { policy in
            policy.correct(
                "scratch", .restored, path: projector, scope: fixture.scratch.path, date: fixture.now)
            policy.correct(
                "scratch", .protected, path: fixture.scratch.appending(path: "notes").path,
                scope: fixture.scratch.path, date: fixture.now)
        }

        let report = await fixture.tidier.explain(projector)
        let explained = try object(report)
        let corrections = try #require(explained["corrections"] as? [[String: Any]])
        #expect(corrections.map { $0["kind"] as? String } == ["protected", "restored"])
        #expect(corrections.last?["path"] as? String == projector)
        #expect(corrections.last?["date"] as? String == Tidier.stamp(fixture.now))
        let demoted = try #require(explained["demoted"] as? [[String: Any]])
        #expect(demoted.first?["scope"] as? String == fixture.scratch.path)
        #expect(demoted.first?["corrections"] as? Int == 2)
        let findings = try #require(explained["findings"] as? [[String: Any]])
        #expect((findings.first?["asksFirst"] as? String)?.hasPrefix("You restored this on ") == true)
        #expect(report.text.contains("You restored \(projector) on "))
        #expect(report.text.contains("Asks first in "))

        let status = await fixture.tidier.status(fresh: true)
        #expect(try object(status)["demotedScopes"] as? Int == 1)
        #expect(status.text.contains("Asks first\t1 place"))
        // Unattended runs leave the corrected scope to a person; the plan says why.
        let plan = await fixture.tidier.plan(rules: ["scratch"], scope: nil, creator: .cli)
        #expect(plan.text.contains("asks first: You restored this on "))
        _ = await fixture.tidier.tidy(trigger: .hook, scope: fixture.scratch.path)
        #expect(
            fixture.calls.applied.map { $0.0.findings.map(\.path) }
                == [[fixture.scratch.appending(path: "project/.build").path]])
    }

    @Test func protectingAFindingRecordsACorrection() throws {
        let fixture = try Fixture()
        let findings = fixture.findings
        let now = fixture.now
        var environment = fixture.environment
        environment.saved = {
            TidySurvey(
                date: now, outcomes: [.init(rule: "scratch", findings: findings, problem: nil, seconds: 0)],
                liveness: Liveness.Summary(processes: 0, paths: 0, complete: true, bollard: false))
        }
        let tidier = Tidier(environment: environment)

        let report = tidier.protect(fixture.scratch.appending(path: "project").path)
        #expect(try object(report)["corrected"] as? [String] == ["checkouts", "scratch"])
        let policy = TidyPolicy.load(from: fixture.policyFile)
        #expect(
            policy.corrections["scratch"]?.map(\.path) == [
                fixture.scratch.appending(path: "project/.build").path
            ])
        #expect(policy.corrections["checkouts"]?.first?.kind == .protected)
        // Protecting it again changes nothing, and protecting what nothing found corrects no rule.
        #expect(
            try object(tidier.protect(fixture.scratch.appending(path: "project").path))["corrected"]
                as? [String] == [])
        #expect(
            try object(tidier.protect(fixture.root.appending(path: "elsewhere").path))["corrected"] as? [String]
                == [])
    }

    @Test func forgettingCorrectionsClearsOneRuleOrAll() throws {
        let fixture = try Fixture()
        try TidyPolicy.update(at: fixture.policyFile) { policy in
            for rule in ["scratch", "retired"] {
                policy.correct(rule, .restored, path: "/w/x", scope: "/w", date: fixture.now)
            }
        }
        #expect(fixture.tidier.forgetCorrections(rule: "nonexistent").code == HeadlessReport.error)
        // A rule an update removed can still have its corrections forgotten.
        let retired = fixture.tidier.forgetCorrections(rule: "retired")
        #expect(retired.code == HeadlessReport.done && retired.text == "Forgot 1 correction of retired.")
        #expect(TidyPolicy.load(from: fixture.policyFile).corrections.keys.sorted() == ["scratch"])
        #expect(try object(fixture.tidier.forgetCorrections(rule: nil))["forgotten"] as? Int == 1)
        #expect(fixture.tidier.forgetCorrections(rule: nil).code == HeadlessReport.nothing)
        #expect(TidyPolicy.load(from: fixture.policyFile).automatic)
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
                "worktrees", "usage_summary", "folder_usage", "disk_coverage", "recovery", "tidy_undo",
            ])
        for tool in tools {
            #expect((tool["inputSchema"] as? [String: Any])?["additionalProperties"] as? Bool == false)
        }
        let apply = try #require(tools.first { $0["name"] as? String == "tidy_apply" })
        #expect((apply["annotations"] as? [String: Any])?["destructiveHint"] as? Bool == true)
        let recovery = try #require(tools.first { $0["name"] as? String == "recovery" })
        #expect((recovery["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool == true)

        let (planText, planError) = try await call(3, "tidy_plan", ["rules": ["checkouts"]])
        #expect(!planError)
        let plan = try #require(
            (try JSONSerialization.jsonObject(with: Data(planText.utf8)) as? [String: Any])?["plan"] as? String)
        #expect(planText.contains("\"creator\" : \"mcp\""))

        let (refusal, refused) = try await call(4, "tidy_apply", ["plan_id": plan])
        #expect(refused && refusal.contains("wasn’t made by a person"))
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
        try output.fileHandleForWriting.close()
    }

    @Test func mcpTidyWithoutAPlanStopsWhenAutomaticIsOff() async throws {
        let fixture = try Fixture(automatic: false)
        let result = await MCPServer.call("tidy_apply", [:], fixture.tidier)
        #expect(result["isError"] as? Bool == false)
        let text = try #require((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        #expect(text.contains("\"automatic\" : false"))
        #expect(fixture.calls.contexts == 0 && fixture.calls.applied.isEmpty)
    }

    @Test func appLaunchesFallThroughToTheApp() async throws {
        #expect(await Headless.run([]) == nil)
        #expect(await Headless.run(["-NSDocumentRevisionsDebugMode", "YES"]) == nil)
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

    @Test func residentAgentMatchesTheRenderedPlist() throws {
        let resource = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Resources/LaunchAgents/\(ResidentAgent.plistName)")
        let shipped = try #require(
            PropertyListSerialization.propertyList(from: Data(contentsOf: resource), format: nil)
                as? NSDictionary)
        let rendered = try #require(
            PropertyListSerialization.propertyList(from: ResidentAgent.render(), format: nil) as? NSDictionary)
        #expect(shipped == rendered)
        #expect(rendered["ProgramArguments"] as? [String] == ["MUTX", "--resident"])
        // The XPC client connects to the service named after the bundle, so the plist has to name the same one.
        #expect((rendered["MachServices"] as? [String: Bool])?.keys.first == "dev.mutx.desktop.resident")
    }

    @Test func hookSnippetsDetachAndQuoteTheExecutable() throws {
        let claude = Headless.hookSnippet(.claude, executable: "/Apps/It's MUTX.app/Contents/MacOS/MUTX")
        let object = try #require(JSONSerialization.jsonObject(with: Data(claude.json.utf8)) as? [String: Any])
        let groups = try #require((object["hooks"] as? [String: Any])?["SessionEnd"] as? [[String: Any]])
        let hook = try #require((groups.first?["hooks"] as? [[String: Any]])?.first)
        #expect(hook["type"] as? String == "command")
        #expect(
            hook["command"] as? String
                == "'/Apps/It'\\''s MUTX.app/Contents/MacOS/MUTX' --tidy --trigger hook "
                + "--scope \"$CLAUDE_PROJECT_DIR\" >/dev/null 2>&1")

        let codex = try #require(
            JSONSerialization.jsonObject(with: Data(Headless.hookSnippet(.codex, executable: "/m").json.utf8))
                as? [String: Any])
        let codexGroups = try #require((codex["hooks"] as? [String: Any])?["SessionEnd"] as? [[String: Any]])
        let codexHook = try #require((codexGroups.first?["hooks"] as? [[String: Any]])?.first)
        #expect(codexHook["type"] as? String == "command")
        #expect(
            codexHook["command"] as? String == "'/m' --tidy --trigger hook --scope \"$PWD\" >/dev/null 2>&1")
    }

    // MARK: Usage

    @Test func usageParsesItsRangeAndRejectsOthers() throws {
        #expect(try Headless.parse(["--usage"]) == .usage(json: false, range: .week))
        #expect(
            try Headless.parse(["--usage", "--range", "24h", "--json"]) == .usage(json: true, range: .hours))
        #expect(try Headless.parse(["--usage", "--range", "90d"]) == .usage(json: false, range: .quarter))
        #expect(throws: (any Error).self) { try Headless.parse(["--usage", "--range", "1y"]) }
        #expect(throws: (any Error).self) {
            try Headless.parse(["--usage", "--range", "7d", "--range", "30d"])
        }
        #expect(throws: (any Error).self) { try Headless.parse(["--usage", "--fresh"]) }
    }

    @Test func usageIsRefusedWhileReadingIsOff() async throws {
        let fixture = try Fixture()
        var environment = fixture.environment
        environment.usage = { nil }
        let report = await Tidier(environment: environment).usage(range: .week)
        #expect(report.code == HeadlessReport.refused)
    }

    @Test func usageSummarizesCountsPricesAndLimits() async throws {
        let fixture = try Fixture()
        let now = fixture.now
        let hour = try #require(Calendar.current.dateInterval(of: .hour, for: now)?.start)
        let snapshot = UsageSnapshot(
            samples: [
                UsageSample(
                    provider: .codex, model: "gpt-5.5", hour: hour, session: "a",
                    tokens: TokenCounts(input: 1_000_000, cached: 2_000_000, output: 100_000), source: .codexApp
                ),
                UsageSample(
                    provider: .claude, model: "private-model", hour: hour.addingTimeInterval(-3_600),
                    session: "b",
                    tokens: TokenCounts(input: 10, output: 5), source: .claudeCode),
                UsageSample(
                    provider: .codex, model: "gpt-5.5", hour: hour.addingTimeInterval(-40 * 86_400),
                    session: "c",
                    tokens: TokenCounts(input: 99), source: .codexCLI),
            ],
            scannedAt: now, providers: [.codex, .claude],
            codexLimits: [
                CodexLimit(
                    windowMinutes: 300, usedPercent: 10, resetsAt: now.addingTimeInterval(600), observedAt: now),
                CodexLimit(
                    windowMinutes: 10_080, usedPercent: 100, resetsAt: now.addingTimeInterval(9_000),
                    observedAt: now),
            ],
            claudeLimits: [
                ClaudeLimitHit(
                    name: "weekly", hitAt: now.addingTimeInterval(-60), resetsAt: now.addingTimeInterval(60))
            ])
        var environment = fixture.environment
        environment.usage = { HeadlessUsage(snapshot: snapshot) }
        let report = await Tidier(environment: environment).usage(range: .week)
        #expect(report.code == HeadlessReport.done)
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(report.json.utf8)) as? [String: Any])
        #expect(object["range"] as? String == "7d")
        #expect((object["tokens"] as? [String: Any])?["total"] as? Int == 3_100_015)
        #expect(object["sessions"] as? Int == 2)
        #expect(object["unpricedTokens"] as? Int == 15)
        // gpt-5.5: 1M input at $5, 2M cached at $0.50 and 100k output at $30.
        #expect(object["estimateUSD"] as? Double == 9)
        let models = try #require(object["models"] as? [[String: Any]])
        #expect(models.first?["model"] as? String == "gpt-5.5")
        let limits = try #require(object["limits"] as? [String: Any])
        let codex = try #require(limits["codex"] as? [[String: Any]])
        #expect(codex.first?["blocked"] as? Bool == true)
        #expect(codex.first?["usedPercent"] as? Double == 100)
        #expect((limits["claude"] as? [[String: Any]])?.first?["name"] as? String == "weekly")
        #expect(report.text.contains("not a bill"))

        let empty = await Tidier(environment: environment).usage(range: .hours)
        #expect(empty.code == HeadlessReport.done || empty.code == HeadlessReport.nothing)
        let mcp = await MCPServer.call("usage_summary", ["range": "30d"], Tidier(environment: environment))
        #expect(mcp["isError"] as? Bool == false)
        let refused = await MCPServer.call("usage_summary", ["range": "1y"], Tidier(environment: environment))
        #expect(refused["isError"] as? Bool == true)
    }
}
