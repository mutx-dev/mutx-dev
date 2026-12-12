import Darwin
import Foundation
import Testing

@testable import MUTXCore

/// A disposable home, support folder and stand-in Trash. Nothing here touches the real Trash or user data.
final class TidyFixture: Sendable {
    let root: URL
    var home: URL { root.appending(path: "home") }
    var support: URL { root.appending(path: "support") }
    var trash: URL { root.appending(path: "Trash") }

    init() throws {
        let path = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(path) }
        root = URL(filePath: String(cString: path)).appending(path: "tidy-" + UUID().uuidString)
        for folder in [home, support, trash] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var policy: TidyPolicy {
        var policy = TidyPolicy()
        policy.home = home.path
        return policy
    }

    func folder(_ path: String) throws -> URL {
        let url = root.appending(path: path, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func file(_ path: String, _ text: String = "fixture") throws -> URL {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    func context(
        liveness: Liveness = Liveness(holders: [], programs: [], complete: true), policy: TidyPolicy? = nil
    ) -> TidyContext {
        TidyContext(
            home: home, temporary: root, now: Date(), liveness: liveness, policy: policy ?? self.policy,
            projectFolders: [])
    }

    func executor(_ rules: [any TidyRule], holders: [Liveness.Holder] = []) -> TidyExecutor {
        var executor = TidyExecutor(rules: rules, directory: support)
        executor.census = { _ in Liveness(holders: holders, programs: [], complete: true) }
        let trash = trash
        executor.trash = { url in
            let target = trash.appending(path: UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
        return executor
    }

    func finding(_ url: URL, rule: String, action: TidyAction = .trash) throws -> TidyFinding {
        TidyFinding(
            rule: rule, path: url.path, title: url.lastPathComponent, detail: "Fixture.", bytes: 4096,
            lastActivity: nil, owner: "Test", action: action, fingerprint: try Fingerprint.of(url))
    }
}

struct StubRule: TidyRule {
    let id: String
    var title = "Stub"
    var summary = "A rule for tests."
    var group = TidyGroup.temporary
    var safety = TidySafety.regenerable
    var defaultHours = 1
    var found: [TidyFinding] = []
    var delay: Duration?
    var problem: String?
    var refusal: String?

    var defaultMode: TidyMode { safety == .regenerable ? .automatic : .review }

    init(id: String, safety: TidySafety = .regenerable) {
        self.id = id
        self.safety = safety
    }

    func territory(in context: TidyContext) -> [URL] { [] }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        if let delay { try await Task.sleep(for: delay) }
        if let problem { throw Failure(problem) }
        return found
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        if let refusal { throw Failure(refusal) }
    }
}

struct TidyEngineTests {
    @Test func surveyRunsEnabledRulesAndReportsFailures() async throws {
        let fixture = try TidyFixture()
        let item = try fixture.file("home/scratch/a.txt")
        var ok = StubRule(id: "ok")
        ok.found = [try fixture.finding(item, rule: "ok"), try fixture.finding(item, rule: "someone-else")]
        var failing = StubRule(id: "failing")
        failing.problem = "Couldn’t read the folder."
        var slow = StubRule(id: "slow")
        slow.delay = .seconds(30)
        let disabled = StubRule(id: "disabled")
        var policy = fixture.policy
        policy.modes["disabled"] = .off

        let survey = await TidyEngine.survey(
            fixture.context(policy: policy), rules: [ok, failing, slow, disabled], seconds: 0.5)
        #expect(survey.outcomes.map(\.rule) == ["ok", "failing", "slow"])
        #expect(survey.outcomes[0].findings.map(\.rule) == ["ok"] && survey.outcomes[0].problem == nil)
        #expect(
            survey.outcomes[1].findings.isEmpty && survey.outcomes[1].problem == "Couldn’t read the folder.")
        #expect(survey.outcomes[2].findings.isEmpty && survey.outcomes[2].problem?.hasPrefix("Stopped") == true)
        #expect(survey.outcomes[2].seconds < 5)
    }

    @Test func overlappingFindingsAreKeptOnceOutermostFirst() throws {
        let fixture = try TidyFixture()
        let outer = try fixture.file("home/work/inner/a.txt").deletingLastPathComponent()
            .deletingLastPathComponent()
        let inner = outer.appending(path: "inner")
        let neighbour = try fixture.folder("home/workshop")
        func finding(_ url: URL, _ rule: String) throws -> TidyFinding { try fixture.finding(url, rule: rule) }
        let outcomes = [
            TidySurvey.Outcome(rule: "a", findings: [try finding(inner, "a")], problem: nil, seconds: 0),
            TidySurvey.Outcome(
                rule: "b", findings: [try finding(outer, "b"), try finding(neighbour, "b")], problem: nil,
                seconds: 0),
            TidySurvey.Outcome(rule: "c", findings: [try finding(outer, "c")], problem: nil, seconds: 0),
        ]
        let kept = TidyEngine.distinct(outcomes)
        #expect(kept.map(\.findings.count) == [0, 2, 0])
        #expect(Set(kept.flatMap(\.findings).map(\.path)) == [outer.path, neighbour.path])
    }

    @Test func applyTrashesAndRefusesAnythingThatChangedOrIsHeld() async throws {
        let fixture = try TidyFixture()
        var rule = StubRule(id: "scratch")
        let moved = try fixture.file("home/scratch/old.log")
        let changed = try fixture.file("home/scratch/changed.log")
        let live = try fixture.file("home/scratch/live/server.log")
        let kept = try fixture.file("home/scratch/kept/data.bin")
        try Data().write(to: kept.deletingLastPathComponent().appending(path: ".mutx-keep"))
        let refused = try fixture.file("home/scratch/refused.log")
        let findings = [
            try fixture.finding(moved, rule: "scratch"), try fixture.finding(changed, rule: "scratch"),
            try fixture.finding(live.deletingLastPathComponent(), rule: "scratch"),
            try fixture.finding(kept, rule: "scratch"), try fixture.finding(refused, rule: "other"),
        ]
        try Data("edited".utf8).write(to: changed)
        rule.refusal = nil
        var other = StubRule(id: "other")
        other.refusal = "No longer qualifies."
        let executor = fixture.executor(
            [rule, other], holders: [.init(pid: 9, name: "node", path: live.path)])
        let run = await executor.apply(
            TidyPlan(findings: findings, created: Date()), trigger: .manual, attended: true,
            context: fixture.context())

        #expect(run.entries.map(\.original) == [moved.path])
        #expect(run.entries.first?.state == .trashed)
        #expect(!FileManager.default.fileExists(atPath: moved.path))
        let reasons = Dictionary(uniqueKeysWithValues: run.skipped.map { ($0.finding, $0.reason) })
        #expect(reasons[findings[1].id] == "It changed after MUTX found it.")
        #expect(reasons[findings[2].id] == "In use by node (9).")
        #expect(reasons[findings[3].id] == "It’s protected.")
        #expect(reasons[findings[4].id] == "No longer qualifies.")
        for url in [changed, live, kept, refused] { #expect(FileManager.default.fileExists(atPath: url.path)) }
        #expect(run.finished != nil)
    }

    @Test func unattendedRunsNeedTheMasterSwitchAndAnAutomaticRule() async throws {
        let fixture = try TidyFixture()
        let cache = StubRule(id: "cache")
        let worktrees = StubRule(id: "worktrees", safety: .recoverable)
        var disabled = StubRule(id: "disabled")
        disabled.found = []
        let a = try fixture.file("home/a.tmp")
        let b = try fixture.file("home/b.tmp")
        let c = try fixture.file("home/c.tmp")
        let plan = TidyPlan(
            findings: [
                try fixture.finding(a, rule: "cache"), try fixture.finding(b, rule: "worktrees"),
                try fixture.finding(c, rule: "disabled"),
            ], created: Date())
        let executor = fixture.executor([cache, worktrees, disabled])
        var policy = fixture.policy
        policy.modes["disabled"] = .off

        let off = await executor.apply(
            plan, trigger: .scheduled, attended: false, context: fixture.context(policy: policy))
        #expect(off.entries.isEmpty)
        #expect(
            off.skipped.allSatisfy {
                $0.reason == "Automatic tidying is off." || $0.reason == "The rule is off."
            })

        policy.automatic = true
        let on = await executor.apply(
            plan, trigger: .scheduled, attended: false, context: fixture.context(policy: policy))
        #expect(on.entries.map(\.original) == [a.path])
        #expect(
            on.skipped.map(\.reason).sorted() == ["The rule is off.", "This rule needs a person to review it."])

        let reviewed = await executor.apply(
            plan, trigger: .manual, attended: true, context: fixture.context(policy: policy))
        #expect(reviewed.entries.map(\.original) == [b.path])
        #expect(reviewed.skipped.map(\.reason).contains("The rule is off."))
        #expect(FileManager.default.fileExists(atPath: c.path))
    }

    @Test func onlyAllowlistedCommandsRun() async throws {
        let fixture = try TidyFixture()
        let rule = StubRule(id: "vendor")
        let finding = TidyFinding(
            rule: "vendor", path: nil, title: "Remove", detail: "Fixture.", bytes: 0, lastActivity: nil,
            owner: nil,
            action: TidyAction(.command, ["/bin/rm", "-rf", fixture.home.path]), fingerprint: "")
        let run = await fixture.executor([rule]).apply(
            TidyPlan(findings: [finding], created: Date()), trigger: .manual, attended: true,
            context: fixture.context())
        #expect(
            run.entries.isEmpty && run.skipped.first?.reason == "MUTX only runs commands on its own allowlist.")
        #expect(FileManager.default.fileExists(atPath: fixture.home.path))

        let home = "/Users/me"
        let udid = UUID().uuidString
        for allowed in [
            ["/usr/bin/xcrun", "simctl", "delete", udid],
            ["/usr/bin/xcrun", "simctl", "delete", "unavailable"],
            ["/opt/homebrew/bin/docker", "builder", "prune", "--force", "--filter", "until=168h"],
            ["/usr/local/bin/docker", "image", "prune", "-a", "-f", "--filter", "until=24h"],
            ["/opt/homebrew/bin/uv", "cache", "prune"], [home + "/.local/bin/uv", "cache", "prune"],
            ["/opt/homebrew/bin/npm", "cache", "verify"],
        ] {
            #expect(TidyExecutor.allowed(allowed, home: home), "\(allowed)")
        }
        for refused in [
            ["/usr/bin/xcrun", "simctl", "erase", udid], ["/usr/bin/xcrun", "simctl", "delete", "all"],
            ["/usr/bin/xcrun", "simctl", "delete", udid, udid], ["xcrun", "simctl", "delete", udid],
            ["/opt/homebrew/bin/docker", "system", "prune", "--force", "--filter", "until=1h"],
            ["/opt/homebrew/bin/docker", "image", "prune", "--force"],
            ["/opt/homebrew/bin/docker", "volume", "prune", "--filter", "until=1h"],
            ["/opt/homebrew/bin/docker", "image", "prune", "--filter", "until=1h", "--volumes"],
            ["/opt/homebrew/bin/uv", "cache", "clean"], ["/tmp/uv", "cache", "prune"],
            ["/opt/homebrew/bin/npm", "cache", "clean", "--force"], [],
        ] {
            #expect(!TidyExecutor.allowed(refused, home: home), "\(refused)")
        }
    }

    @Test func reportsNeverAct() async throws {
        let fixture = try TidyFixture()
        let item = try fixture.file("home/report.txt")
        let finding = try fixture.finding(item, rule: "coverage", action: .report)
        let run = await fixture.executor([StubRule(id: "coverage")]).apply(
            TidyPlan(findings: [finding], created: Date()), trigger: .manual, attended: true,
            context: fixture.context())
        #expect(run.entries.isEmpty && run.skipped.count == 1)
        #expect(FileManager.default.fileExists(atPath: item.path))
    }

    @Test func theJournalSurvivesReloadAndRestoreNeverOverwrites() async throws {
        let fixture = try TidyFixture()
        let item = try fixture.file("home/scratch/result.json", "original")
        let run = await fixture.executor([StubRule(id: "scratch")]).apply(
            TidyPlan(findings: [try fixture.finding(item, rule: "scratch")], created: Date()), trigger: .manual,
            attended: true, context: fixture.context())
        #expect(run.entries.count == 1)

        let journal = TidyJournal(directory: fixture.support)
        let runs = await journal.runs()
        #expect(runs.map(\.id) == [run.id])
        #expect(runs.first?.trigger == .manual && runs.first?.finished != nil)
        let entry = try #require(runs.first?.entries.first)
        #expect(entry.state == .trashed && entry.original == item.path && entry.bytes == 4096)
        #expect(await journal.reclaimed(since: .distantPast) == 4096)

        try Data("replacement".utf8).write(to: item)
        await #expect(throws: Failure.self) { try await journal.restore(entry) }
        #expect(try String(contentsOf: item, encoding: .utf8) == "replacement")
        try FileManager.default.removeItem(at: item)

        // A torn last line from a crash is ignored and never swallows the next record.
        let file = fixture.support.appending(path: "journal.jsonl")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"change":{"id":"#.utf8))
        try handle.close()

        try await TidyJournal(directory: fixture.support).restore(entry)
        #expect(try String(contentsOf: item, encoding: .utf8) == "original")
        let reloaded = TidyJournal(directory: fixture.support)
        #expect(await reloaded.runs().first?.entries.first?.state == .restored)
        #expect(await reloaded.reclaimed(since: .distantPast) == 0)
        await #expect(throws: Failure.self) { try await reloaded.restore(entry) }
    }

    @Test func purgeRemovesOnlyMUTXsOwnExpiredUnattendedItems() async throws {
        let fixture = try TidyFixture()
        let rule = StubRule(id: "scratch")
        let executor = fixture.executor([rule])
        var policy = fixture.policy
        policy.automatic = true
        let automatic = try fixture.file("home/auto.tmp")
        let swapped = try fixture.file("home/swapped.tmp")
        let reviewed = try fixture.file("home/reviewed.tmp")
        let unattended = await executor.apply(
            TidyPlan(
                findings: [
                    try fixture.finding(automatic, rule: "scratch"),
                    try fixture.finding(swapped, rule: "scratch"),
                ],
                created: Date()), trigger: .scheduled, attended: false, context: fixture.context(policy: policy)
        )
        let attended = await executor.apply(
            TidyPlan(findings: [try fixture.finding(reviewed, rule: "scratch")], created: Date()),
            trigger: .manual,
            attended: true, context: fixture.context(policy: policy))
        #expect(unattended.entries.count == 2 && attended.entries.count == 1)
        let byOriginal = Dictionary(
            uniqueKeysWithValues: (unattended.entries + attended.entries).map { ($0.original, $0) })
        let swappedTrash = try #require(byOriginal[swapped.path]?.trashed)
        try FileManager.default.removeItem(atPath: swappedTrash)
        try Data("someone else's".utf8).write(to: URL(filePath: swappedTrash))

        let journal = TidyJournal(directory: fixture.support)
        #expect(await journal.purge(graceHours: 1, now: Date()) == 0)
        #expect(await journal.purge(graceHours: 0, now: Date().addingTimeInterval(86_400)) == 0)
        #expect(await journal.purge(graceHours: 1, now: Date().addingTimeInterval(7200)) == 4096)
        #expect(!FileManager.default.fileExists(atPath: try #require(byOriginal[automatic.path]?.trashed)))
        #expect(FileManager.default.fileExists(atPath: swappedTrash))
        #expect(FileManager.default.fileExists(atPath: try #require(byOriginal[reviewed.path]?.trashed)))
        let states = await journal.runs().flatMap(\.entries).map { ($0.original, $0.state) }
        #expect(Dictionary(uniqueKeysWithValues: states)[automatic.path] == .purged)
        #expect(Dictionary(uniqueKeysWithValues: states)[reviewed.path] == .trashed)
    }

    @Test func aHeldLockStopsAnotherRun() async throws {
        let fixture = try TidyFixture()
        let item = try fixture.file("home/scratch.tmp")
        let executor = fixture.executor([StubRule(id: "scratch")])
        let plan = TidyPlan(findings: [try fixture.finding(item, rule: "scratch")], created: Date())
        do {
            let lock = try #require(try TidyLock(in: fixture.support))
            #expect(try TidyLock(in: fixture.support) == nil)
            let blocked = await executor.apply(
                plan, trigger: .manual, attended: true, context: fixture.context())
            #expect(blocked.entries.isEmpty && blocked.skipped.map(\.reason) == ["Another tidy is running."])
            #expect(FileManager.default.fileExists(atPath: item.path))
            withExtendedLifetime(lock) {}
        }
        let run = await executor.apply(plan, trigger: .manual, attended: true, context: fixture.context())
        #expect(run.entries.count == 1)
    }

    @Test func tidyWritesStatusForBollardAndTheMenuBar() async throws {
        let fixture = try TidyFixture()
        let repository = try fixture.folder("home/Developer/app")
        _ = try fixture.folder("home/Developer/app/.git")
        let build = try fixture.file("home/Developer/app/.build/debug.o")
        let report = try fixture.file("home/Developer/app/notes.txt")
        let loose = try fixture.file("home/.cache/tool/blob")
        var cache = StubRule(id: "cache")
        cache.found = [try fixture.finding(build, rule: "cache"), try fixture.finding(loose, rule: "cache")]
        var review = StubRule(id: "review", safety: .recoverable)
        review.found = [try fixture.finding(report, rule: "review")]
        var policy = fixture.policy
        policy.automatic = true
        let executor = fixture.executor([cache, review])

        let (survey, run) = await executor.tidy(trigger: .scheduled, context: fixture.context(policy: policy))
        #expect(survey.findings.count == 3)
        #expect(Set(run.entries.map(\.original)) == [build.path, loose.path])
        #expect(FileManager.default.fileExists(atPath: report.path))

        let status = try #require(TidyStatus.read(from: fixture.support))
        #expect(status.version == 1 && status.free > 0)
        #expect(
            status.lastRun?.id == run.id && status.lastRun?.items == 2 && status.lastRun?.trigger == .scheduled)
        #expect(status.reclaimedToday == 8192 && status.reclaimedTotal == 8192)
        #expect(status.pending.automaticBytes == 0)
        #expect(status.pending.reviewBytes == 4096 && status.pending.reviewItems == 1)
        #expect(status.projects == [.init(path: repository.path, reclaimableBytes: 4096)])

        let plain = TidyExecutor.project(of: loose.path, fixture.context())
        #expect(plain == fixture.home.appending(path: ".cache").path)
    }

    @Test func worktreesAreRemovedOnlyWhenGitAgreesAndRecordHowToRestore() async throws {
        let fixture = try TidyFixture()
        let repository = try fixture.folder("home/repo")
        let git = Git(at: repository)
        _ = try await git.run(["init", "-q", "-b", "main"], timeout: 10)
        try Data("hello".utf8).write(to: repository.appending(path: "README"))
        _ = try await git.run(["add", "README"], timeout: 10)
        _ = try await git.run(["commit", "-qm", "Fixture"], timeout: 10)
        let clean = fixture.root.appending(path: "home/clean")
        let dirty = fixture.root.appending(path: "home/dirty")
        _ = try await git.run(["worktree", "add", "-q", "-b", "agent/clean", clean.path], timeout: 10)
        _ = try await git.run(["worktree", "add", "-q", "--detach", dirty.path], timeout: 10)
        try Data("work in progress".utf8).write(to: dirty.appending(path: "draft.txt"))
        let common = repository.appending(path: ".git").path

        let rule = StubRule(id: "worktrees", safety: .recoverable)
        let plan = TidyPlan(
            findings: [
                try fixture.finding(clean, rule: "worktrees", action: TidyAction(.removeWorktree, [common])),
                try fixture.finding(dirty, rule: "worktrees", action: TidyAction(.removeWorktree, [common])),
            ], created: Date())
        let run = await fixture.executor([rule]).apply(
            plan, trigger: .manual, attended: true, context: fixture.context())

        let entry = try #require(run.entries.first)
        #expect(run.entries.count == 1 && entry.original == clean.path && entry.state == .removed)
        #expect(entry.restore == "git -C \(common) worktree add \(clean.path) agent/clean")
        #expect(!FileManager.default.fileExists(atPath: clean.path))
        #expect(run.skipped.count == 1 && run.skipped.first?.finding == plan.findings[1].id)
        #expect(FileManager.default.fileExists(atPath: dirty.appending(path: "draft.txt").path))
    }
}
