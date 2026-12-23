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

    /// Idle checks run two hours ahead, so fixtures made a moment ago count as idle for rules that need one hour.
    /// Without `purge` items that rebuild themselves go to the stand-in Trash too, as they do when the purge folder
    /// can't be made, so tests of Trash, Undo and grace act on any rule.
    func executor(
        _ rules: [any TidyRule], holders: [Liveness.Holder] = [], complete: Bool = true, purge: Bool = false
    )
        -> TidyExecutor
    {
        var executor = TidyExecutor(rules: rules, directory: support)
        if !purge { executor.purge = nil }
        executor.census = { _ in Liveness(holders: holders, programs: [], complete: complete) }
        executor.clock = { Date().addingTimeInterval(7200) }
        let trash = trash
        executor.trash = { url in
            let target = trash.appending(path: UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
        executor.trashFolder = { _ in trash }
        return executor
    }

    func finding(_ url: URL, rule: String, action: TidyAction = .trash) throws -> TidyFinding {
        TidyFinding(
            rule: rule, path: url.path, title: url.lastPathComponent, detail: "Fixture.", bytes: 4096,
            lastActivity: nil, owner: "Test", action: action, fingerprint: try Fingerprint.of(url))
    }
}

struct StubRule: TidyRule, TidyActionKinds {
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
    var ignoresCancellation = false
    var actions: Set<TidyAction.Kind> = [.trash, .command]
    var territory: [String]?
    var graceHours: Int?

    var defaultMode: TidyMode { safety == .regenerable ? .automatic : .review }

    init(id: String, safety: TidySafety = .regenerable) {
        self.id = id
        self.safety = safety
    }

    func territory(in context: TidyContext) -> [URL] {
        territory.map { $0.map { URL(filePath: $0) } } ?? [context.temporary]
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        if let delay { try await Task.sleep(for: delay) }
        if ignoresCancellation { usleep(3_000_000) }
        if let problem { throw Failure(problem) }
        return found
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        if let refusal { throw Failure(refusal) }
    }
}

@Suite(.attended) struct TidyEngineTests {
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
        // Sorts between a folder and its contents when paths are compared as plain text.
        let hyphenated = try fixture.folder("home/work-old")
        func finding(_ url: URL, _ rule: String) throws -> TidyFinding { try fixture.finding(url, rule: rule) }
        let outcomes = [
            TidySurvey.Outcome(rule: "a", findings: [try finding(inner, "a")], problem: nil, seconds: 0),
            TidySurvey.Outcome(
                rule: "b",
                findings: [
                    try finding(outer, "b"), try finding(neighbour, "b"), try finding(hyphenated, "b"),
                ], problem: nil, seconds: 0),
            TidySurvey.Outcome(rule: "c", findings: [try finding(outer, "c")], problem: nil, seconds: 0),
        ]
        let kept = TidyEngine.distinct(outcomes)
        #expect(kept.map(\.findings.count) == [0, 3, 0])
        #expect(
            Set(kept.flatMap(\.findings).map(\.path)) == [outer.path, neighbour.path, hyphenated.path])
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
            TidyPlan(findings: findings, created: Date()), trigger: .manual,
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
            plan, trigger: .scheduled, context: fixture.context(policy: policy))
        #expect(off.entries.isEmpty)
        #expect(
            off.skipped.allSatisfy {
                $0.reason == "Automatic tidying is off." || $0.reason == "The rule is off."
            })

        policy.automatic = true
        // Automatic only by default: unattended runs wait for the person's consent.
        let unconsented = await executor.apply(
            plan, trigger: .scheduled, context: fixture.context(policy: policy))
        #expect(unconsented.entries.isEmpty)
        #expect(unconsented.skipped.filter { $0.reason == "This rule needs a person to review it." }.count == 2)

        policy.consented = ["cache"]
        let on = await executor.apply(
            plan, trigger: .scheduled, context: fixture.context(policy: policy))
        #expect(on.entries.map(\.original) == [a.path])
        #expect(
            on.skipped.map(\.reason).sorted() == ["The rule is off.", "This rule needs a person to review it."])

        let reviewed = await executor.apply(
            plan, trigger: .manual, context: fixture.context(policy: policy))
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
            TidyPlan(findings: [finding], created: Date()), trigger: .manual,
            context: fixture.context())
        #expect(
            run.entries.isEmpty && run.skipped.first?.reason == "MUTX only runs commands on its own allowlist.")
        #expect(FileManager.default.fileExists(atPath: fixture.home.path))

        let home = "/Users/me"
        let udid = UUID().uuidString
        for allowed in [
            ["/usr/bin/xcrun", "simctl", "delete", udid],
            ["/usr/bin/xcrun", "simctl", "delete", "unavailable"],
            ["/usr/bin/xcrun", "simctl", "runtime", "delete", udid],
            ["/opt/homebrew/bin/docker", "builder", "prune", "--force", "--filter", "until=168h"],
            ["/usr/local/bin/docker", "image", "prune", "-a", "-f", "--filter", "until=24h"],
            ["/opt/homebrew/bin/uv", "cache", "prune"], [home + "/.local/bin/uv", "cache", "prune"],
            ["/opt/homebrew/bin/npm", "cache", "verify"],
            ["/opt/homebrew/bin/pip3", "--cache-dir", home + "/Library/Caches/pip", "cache", "purge"],
            ["/opt/homebrew/bin/yarn", "cache", "clean", "--cache-folder", home + "/Library/Caches/Yarn"],
            [
                "/usr/bin/swift", "package", "--cache-path", home + "/Library/Caches/org.swift.swiftpm",
                "purge-cache",
            ],
            ["/opt/homebrew/bin/go", "clean", "-cache"], ["/usr/local/go/bin/go", "clean", "-cache"],
        ] {
            #expect(TidyExecutor.allowed(allowed, home: home), "\(allowed)")
        }
        for refused in [
            ["/usr/bin/xcrun", "simctl", "erase", udid], ["/usr/bin/xcrun", "simctl", "delete", "all"],
            ["/usr/bin/xcrun", "simctl", "delete", udid, udid], ["xcrun", "simctl", "delete", udid],
            ["/usr/bin/xcrun", "simctl", "runtime", "delete", "all"],
            ["/usr/bin/xcrun", "simctl", "runtime", "delete", udid, udid],
            ["/opt/homebrew/bin/docker", "system", "prune", "--force", "--filter", "until=1h"],
            ["/opt/homebrew/bin/docker", "image", "prune", "--force"],
            ["/opt/homebrew/bin/docker", "volume", "prune", "--filter", "until=1h"],
            ["/opt/homebrew/bin/docker", "image", "prune", "--filter", "until=1h", "--volumes"],
            ["/opt/homebrew/bin/uv", "cache", "clean"], ["/tmp/uv", "cache", "prune"],
            ["/opt/homebrew/bin/npm", "cache", "clean", "--force"], [],
            ["/opt/homebrew/bin/pip3", "cache", "purge"],
            ["/opt/homebrew/bin/pip3", "--cache-dir", "/", "cache", "purge"],
            ["/usr/bin/swift", "package", "purge-cache"], ["/opt/homebrew/bin/go", "clean", "-modcache"],
            ["/opt/homebrew/bin/yarn", "cache", "clean"], ["/tmp/go", "clean", "-cache"],
            ["/opt/homebrew/bin/docker", "builder", "prune", "--filter", "until=0s"],
            ["/opt/homebrew/bin/docker", "builder", "prune", "--filter", "until=23h"],
            ["/opt/homebrew/bin/docker", "builder", "prune", "--filter", "until=2024-01-01"],
        ] {
            #expect(!TidyExecutor.allowed(refused, home: home), "\(refused)")
        }
    }

    @Test func reportsNeverAct() async throws {
        let fixture = try TidyFixture()
        let item = try fixture.file("home/report.txt")
        let finding = try fixture.finding(item, rule: "coverage", action: .report)
        let run = await fixture.executor([StubRule(id: "coverage")]).apply(
            TidyPlan(findings: [finding], created: Date()), trigger: .manual,
            context: fixture.context())
        #expect(run.entries.isEmpty && run.skipped.count == 1)
        #expect(FileManager.default.fileExists(atPath: item.path))
    }

    @Test func theJournalSurvivesReloadAndRestoreNeverOverwrites() async throws {
        let fixture = try TidyFixture()
        let item = try fixture.file("home/scratch/result.json", "original")
        let run = await fixture.executor([StubRule(id: "scratch")]).apply(
            TidyPlan(findings: [try fixture.finding(item, rule: "scratch")], created: Date()), trigger: .manual,
            context: fixture.context())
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

    /// Without Full Disk Access macOS refuses to list `~/.Trash` but lets its owner search it. A folder that can be
    /// searched and written but not read stands in for that here.
    @Test func aTrashFolderMUTXCantListStillRecordsTheMoveAndPutsItBack() async throws {
        let fixture = try TidyFixture()
        let item = try fixture.file("home/scratch/result.json", "original")
        #expect(chmod(fixture.trash.path, 0o300) == 0)
        defer { chmod(fixture.trash.path, 0o700) }
        #expect(throws: (any Error).self) { try openRoot(fixture.trash) }
        let executor = fixture.executor([StubRule(id: "scratch")])
        let run = await executor.apply(
            TidyPlan(findings: [try fixture.finding(item, rule: "scratch")], created: Date()), trigger: .manual,
            context: fixture.context())
        #expect(run.entries.map(\.state) == [.trashed], "\(run.skipped)")
        #expect(await executor.journal.failures(of: run.id).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: item.path))
        #expect(await executor.restore(run.entries).isEmpty)
        #expect(try String(contentsOf: item, encoding: .utf8) == "original")
    }

    @Test func purgeRemovesOnlyMUTXsOwnExpiredUnattendedItems() async throws {
        let fixture = try TidyFixture()
        let rule = StubRule(id: "scratch")
        let executor = fixture.executor([rule])
        var policy = fixture.policy
        policy.automatic = true
        policy.consented = ["scratch"]
        let automatic = try fixture.file("home/auto.tmp")
        let swapped = try fixture.file("home/swapped.tmp")
        let reviewed = try fixture.file("home/reviewed.tmp")
        let unattended = await executor.apply(
            TidyPlan(
                findings: [
                    try fixture.finding(automatic, rule: "scratch"),
                    try fixture.finding(swapped, rule: "scratch"),
                ],
                created: Date()), trigger: .scheduled, context: fixture.context(policy: policy)
        )
        let attended = await executor.apply(
            TidyPlan(findings: [try fixture.finding(reviewed, rule: "scratch")], created: Date()),
            trigger: .manual, context: fixture.context(policy: policy))
        #expect(unattended.entries.count == 2 && attended.entries.count == 1)
        let byOriginal = Dictionary(
            uniqueKeysWithValues: (unattended.entries + attended.entries).map { ($0.original, $0) })
        let swappedTrash = try #require(byOriginal[swapped.path]?.trashed)
        try FileManager.default.removeItem(atPath: swappedTrash)
        try Data("someone else's".utf8).write(to: URL(filePath: swappedTrash))

        let journal = TidyJournal(directory: fixture.support)
        #expect(await journal.purge(graceHours: 1, now: Date()) == (0, 0))
        #expect(await journal.purge(graceHours: 0, now: Date().addingTimeInterval(86_400)) == (0, 0))
        // A rule's shorter grace applies to its own items only, and a policy grace of 0 still leaves Trash alone.
        #expect(await journal.purge(graceHours: 72, now: Date(), shorter: ["other": 0]) == (0, 0))
        #expect(await journal.purge(graceHours: 0, now: Date(), shorter: ["scratch": 0]) == (0, 0))
        #expect(
            await journal.purge(graceHours: 72, now: Date().addingTimeInterval(7200), shorter: ["scratch": 1])
                == (1, 4096))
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
                plan, trigger: .manual, context: fixture.context())
            #expect(blocked.entries.isEmpty && blocked.skipped.map(\.reason) == ["Another tidy is running."])
            #expect(FileManager.default.fileExists(atPath: item.path))
            withExtendedLifetime(lock) {}
        }
        let run = await executor.apply(plan, trigger: .manual, context: fixture.context())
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
        policy.consented = ["cache"]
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

    @Test func cleanWorktreesGoToTrashWithTheirGitFolderAndRecordHowToRestore() async throws {
        let fixture = try TidyFixture()
        let repository = try fixture.folder("home/repo")
        let git = Git(at: repository)
        _ = try await git.run(["init", "-q", "-b", "main"], timeout: 10)
        try Data("hello".utf8).write(to: repository.appending(path: "README"))
        try Data("node_modules/\nsecret.env\nmanual.export\n".utf8).write(
            to: repository.appending(path: ".gitignore"))
        _ = try fixture.file("home/repo/package.json", "{}")
        _ = try fixture.file("home/repo/package-lock.json", "{}")
        _ = try await git.run(
            ["add", "README", ".gitignore", "package.json", "package-lock.json"], timeout: 10)
        _ = try await git.run(["commit", "-qm", "Fixture"], timeout: 10)
        func worktree(_ name: String, _ options: [String]) async throws -> URL {
            let url = fixture.root.appending(path: "home/" + name)
            _ = try await git.run(["worktree", "add", "-q"] + options + [url.path], timeout: 10)
            return url
        }
        let clean = try await worktree("clean", ["-b", "agent/clean"])
        let dirty = try await worktree("dirty", ["--detach"])
        try Data("work in progress".utf8).write(to: dirty.appending(path: "draft.txt"))
        let secret = try await worktree("secret", ["-b", "agent/secret"])
        try Data("TOKEN=1".utf8).write(to: secret.appending(path: "secret.env"))
        let ignored = try await worktree("ignored", ["-b", "agent/ignored"])
        try Data("draft export".utf8).write(to: ignored.appending(path: "manual.export"))
        let detached = try await worktree("detached", ["--detach"])
        _ = try fixture.file("home/detached/node_modules/a/index.js")
        _ = try fixture.file("home/detached/node_modules/a/package.json", "{}")
        _ = try fixture.file("home/detached/node_modules/.package-lock.json", "{}")
        let detachedGit = Git(at: detached)
        try Data("agent work".utf8).write(to: detached.appending(path: "agent.txt"))
        _ = try await detachedGit.run(["add", "agent.txt"], timeout: 10)
        _ = try await detachedGit.run(["commit", "-qm", "Detached work"], timeout: 10)
        let orphan = String(
            decoding: try await detachedGit.run(["rev-parse", "HEAD"], timeout: 10).out, as: UTF8.self
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let common = repository.appending(path: ".git").path

        var rule = StubRule(id: "worktrees", safety: .recoverable)
        rule.actions = [.removeWorktree]
        func finding(_ url: URL, _ common: String) async throws -> TidyFinding {
            await WorktreeState.attached(
                try fixture.finding(url, rule: "worktrees", action: TidyAction(.removeWorktree, [common])))
        }
        let findings = [
            try await finding(clean, common), try await finding(dirty, common),
            try await finding(ignored, common), try await finding(secret, common),
            try await finding(detached, common),
        ]
        let run = await fixture.executor([rule]).apply(
            TidyPlan(findings: findings, created: Date()), trigger: .manual, context: fixture.context())

        let removed = Dictionary(uniqueKeysWithValues: run.entries.map { ($0.original, $0) })
        #expect(Set(removed.keys) == [clean.path, ignored.path, detached.path])
        #expect(removed.values.allSatisfy { $0.state == .trashed && $0.trashed != nil })
        // Git's record went to Trash with the folder, so the worktree isn't listed and nothing is left to prune.
        let listed = String(
            decoding: try await git.run(["worktree", "list", "--porcelain"], timeout: 10).out, as: UTF8.self)
        #expect(!listed.contains(clean.path) && !listed.contains(detached.path) && listed.contains(dirty.path))
        #expect(!FileManager.default.fileExists(atPath: common + "/worktrees/clean"))
        let prunable = try await git.run(["worktree", "prune", "--dry-run", "--verbose"], timeout: 10)
        #expect(prunable.out.isEmpty && prunable.err.isEmpty)
        #expect(removed[clean.path]?.restore == "git -C \(common) worktree add \(clean.path) agent/clean")
        #expect(removed[detached.path]?.restore == "git -C \(common) worktree add \(detached.path) \(orphan)")
        // The detached commit stays reachable, so the restore line keeps working after garbage collection.
        let pinned = try #require(removed[detached.path].map { "refs/mutx/" + $0.id })
        let ref = try await git.run(["rev-parse", pinned], timeout: 10)
        #expect(String(decoding: ref.out, as: UTF8.self).hasPrefix(orphan))
        #expect(!FileManager.default.fileExists(atPath: clean.path))
        let reasons = Dictionary(uniqueKeysWithValues: run.skipped.map { ($0.finding, $0.reason) })
        #expect(reasons[findings[1].id] == "The worktree has changes or untracked files.")
        #expect(reasons[findings[3].id]?.hasPrefix("The worktree has ignored files") == true)
        // Ignored scratch goes to the Trash with its worktree.
        #expect(!FileManager.default.fileExists(atPath: ignored.appending(path: "manual.export").path))
        #expect(FileManager.default.fileExists(atPath: dirty.appending(path: "draft.txt").path))
        #expect(FileManager.default.fileExists(atPath: secret.appending(path: "secret.env").path))
    }

    /// A clean linked worktree on branch `name`, made from a fresh repository with one commit of `files`.
    private func repositoryWithWorktree(
        _ fixture: TidyFixture, _ name: String, files: [String: String] = ["README": "hello"]
    ) async throws -> (Git, URL, String) {
        let repository = try fixture.folder("home/repo")
        let git = Git(at: repository)
        _ = try await git.run(["init", "-q", "-b", "main"], timeout: 10)
        for (path, text) in files { try Data(text.utf8).write(to: repository.appending(path: path)) }
        _ = try await git.run(["add"] + files.keys.sorted(), timeout: 10)
        _ = try await git.run(["commit", "-qm", "Fixture"], timeout: 10)
        let url = fixture.root.appending(path: "home/" + name)
        _ = try await git.run(["worktree", "add", "-q", "-b", "agent/" + name, url.path], timeout: 10)
        return (git, url, repository.appending(path: ".git").path)
    }

    private func worktreeRule() -> StubRule {
        var rule = StubRule(id: "worktrees", safety: .recoverable)
        rule.actions = [.removeWorktree]
        return rule
    }

    private func listed(_ git: Git) async throws -> String {
        String(
            decoding: try await git.run(["worktree", "list", "--porcelain"], timeout: 10).out, as: UTF8.self)
    }

    @Test func aHeadChangeBetweenPlanAndActKeepsTheWorktree() async throws {
        let fixture = try TidyFixture()
        let (git, url, common) = try await repositoryWithWorktree(fixture, "moved")
        let finding = await WorktreeState.attached(
            try fixture.finding(url, rule: "worktrees", action: TidyAction(.removeWorktree, [common])))
        #expect(WorktreeState.planned(finding) != nil)
        _ = try await Git(at: url).run(["commit", "-q", "--allow-empty", "-m", "Later"], timeout: 10)

        let run = await fixture.executor([worktreeRule()]).apply(
            TidyPlan(findings: [finding], created: Date()), trigger: .manual, context: fixture.context())

        #expect(run.entries.isEmpty)
        #expect(run.skipped.map(\.reason) == ["Changed since review."])
        #expect(FileManager.default.fileExists(atPath: url.appending(path: "README").path))
        #expect(try await listed(git).contains(url.path))
        // A removal planned without Git state is refused too.
        let bare = try fixture.finding(url, rule: "worktrees", action: TidyAction(.removeWorktree, [common]))
        let unplanned = await fixture.executor([worktreeRule()]).apply(
            TidyPlan(findings: [bare], created: Date()), trigger: .manual, context: fixture.context())
        #expect(
            unplanned.skipped.first?.reason.hasPrefix("MUTX didn’t record this worktree’s Git state") == true)
    }

    @Test func aWorktreeHoldingOnlyRebuildableIgnoredFilesGoesToTrash() async throws {
        let fixture = try TidyFixture()
        let (git, url, common) = try await repositoryWithWorktree(
            fixture, "built",
            files: [
                "README": "hello", "project.yml": "name: App\n", "Package.swift": "package",
                "module.py": "pass",
                ".gitignore":
                    ".astro/\n*.egg-info/\nout/\nnode_modules\n*.xcodeproj/\n.DS_Store\n.build/\n__pycache__/\n",
            ])
        for path in [
            ".astro/content.json", "tool.egg-info/PKG-INFO", "out/index.html", "App.xcodeproj/project.pbxproj",
            ".build/build.db", ".build/debug.yaml", ".build/debug/main.o", "__pycache__/module.cpython-313.pyc",
            ".DS_Store",
        ] {
            _ = try fixture.file("home/built/" + path)
        }
        _ = try fixture.file("home/repo/node_modules/a/index.js")
        try FileManager.default.createSymbolicLink(
            at: url.appending(path: "node_modules"),
            withDestinationURL: fixture.root.appending(path: "home/repo/node_modules"))
        let finding = await WorktreeState.attached(
            try fixture.finding(url, rule: "worktrees", action: TidyAction(.removeWorktree, [common])))

        let run = await fixture.executor([worktreeRule()]).apply(
            TidyPlan(findings: [finding], created: Date()), trigger: .manual, context: fixture.context())

        #expect(run.skipped.map(\.reason) == [])
        #expect(run.entries.map(\.original) == [url.path])
        #expect(!(try await listed(git).contains(url.path)))
        // Only the link went to Trash; the main checkout's dependencies stay.
        #expect(
            FileManager.default.fileExists(
                atPath: fixture.root.appending(path: "home/repo/node_modules/a").path))
    }

    @Test func aFailedMoveToTrashLeavesGitsRecordIntact() async throws {
        let fixture = try TidyFixture()
        let (git, url, common) = try await repositoryWithWorktree(fixture, "stuck")
        let finding = await WorktreeState.attached(
            try fixture.finding(url, rule: "worktrees", action: TidyAction(.removeWorktree, [common])))
        var executor = fixture.executor([worktreeRule()])
        executor.trash = { _ in throw CocoaError(.fileWriteNoPermission) }

        let run = await executor.apply(
            TidyPlan(findings: [finding], created: Date()), trigger: .manual, context: fixture.context())

        #expect(run.entries.isEmpty && run.skipped.count == 1)
        #expect(FileManager.default.fileExists(atPath: common + "/worktrees/stuck/HEAD"))
        #expect(try await listed(git).contains(url.path))
        let status = try await Git(at: url).run(["status", "--porcelain"], timeout: 10)
        #expect(status.out.isEmpty)
        // It got as far as acting, so the report lists it as failed rather than kept.
        #expect(await TidyJournal(directory: fixture.support).failures(of: run.id) == [finding.id])
    }

    @Test func undoReturnsTheWorktreeToGitAndRedoMovesItAgain() async throws {
        let fixture = try TidyFixture()
        let (git, url, common) = try await repositoryWithWorktree(fixture, "undone")
        let finding = await WorktreeState.attached(
            try fixture.finding(url, rule: "worktrees", action: TidyAction(.removeWorktree, [common])))
        let executor = fixture.executor([worktreeRule()])
        let run = await executor.apply(
            TidyPlan(findings: [finding], created: Date()), trigger: .manual, context: fixture.context())
        let entry = try #require(run.entries.first)
        #expect(!(try await listed(git).contains(url.path)))

        #expect(await executor.restore([entry]).isEmpty)
        #expect(try await listed(git).contains(url.path))
        let status = try await Git(at: url).run(["status", "--porcelain", "--branch"], timeout: 10)
        #expect(String(decoding: status.out, as: UTF8.self) == "## agent/undone\n")
        let journal = TidyJournal(directory: fixture.support)
        #expect(await journal.runs().first?.entries.first?.state == .restored)
        #expect(await journal.redoable([entry.id]))

        let again = await executor.redo([entry], context: fixture.context())
        #expect(again.entries.count == 1 && again.skipped.isEmpty)
        #expect(!(try await listed(git).contains(url.path)))
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(await executor.restore(again.entries).isEmpty)
        #expect(try await listed(git).contains(url.path))
    }

    @Test func undoNeverReplacesAWorktreeMadeSince() async throws {
        let fixture = try TidyFixture()
        let (git, url, common) = try await repositoryWithWorktree(fixture, "reused")
        let finding = await WorktreeState.attached(
            try fixture.finding(url, rule: "worktrees", action: TidyAction(.removeWorktree, [common])))
        let executor = fixture.executor([worktreeRule()])
        let run = await executor.apply(
            TidyPlan(findings: [finding], created: Date()), trigger: .manual, context: fixture.context())
        let entry = try #require(run.entries.first)
        _ = try await git.run(["worktree", "add", "-q", "--detach", url.path], timeout: 10)

        let failures = await executor.restore([entry])
        #expect(failures[entry.id] != nil)
        let head = try await Git(at: url).run(["status", "--porcelain", "--branch"], timeout: 10)
        #expect(String(decoding: head.out, as: UTF8.self).hasPrefix("## HEAD (no branch)"))
        #expect(FileManager.default.fileExists(atPath: try #require(entry.trashed)))
    }

    @Test func freshWorktreeFoldersAreNeitherReportedNorTouched() async throws {
        let fixture = try TidyFixture()
        let folder = try fixture.folder("home/fresh-worktree")
        var rule = StubRule(id: "orphans")
        rule.group = .worktrees
        rule.found = [try fixture.finding(folder, rule: "orphans")]
        var survey = await TidyEngine.survey(fixture.context(), rules: [rule], seconds: 5)
        #expect(survey.findings.isEmpty)

        var executor = fixture.executor([rule])
        executor.clock = { Date() }
        let run = await executor.apply(
            TidyPlan(findings: rule.found, created: Date()), trigger: .manual, context: fixture.context())
        #expect(run.skipped.map(\.reason) == ["It was created less than an hour ago."])
        #expect(FileManager.default.fileExists(atPath: folder.path))

        rule.group = .temporary
        survey = await TidyEngine.survey(fixture.context(), rules: [rule], seconds: 5)
        #expect(survey.findings.count == 1)
    }

    @Test func aCrashBetweenActingAndRecordingIsReconciledByIdentity() async throws {
        let fixture = try TidyFixture()
        let journal = TidyJournal(directory: fixture.support)
        var run = TidyRun(id: "crashed", trigger: .scheduled, started: Date())
        try await journal.begin(run)
        let moved = try fixture.file("home/scratch/moved.log", "moved")
        let untouched = try fixture.file("home/scratch/untouched.log")
        let vanished = try fixture.file("home/scratch/vanished.log")
        for (id, url) in [("a", moved), ("b", untouched), ("c", vanished)] {
            try await journal.intend(
                TidyJournal.Intent(
                    id: id, run: run.id, finding: "scratch\u{1F}" + url.path, rule: "scratch", bytes: 7,
                    unattended: true, target: TidyJournal.Spot(url)))
        }
        try await journal.intend(
            TidyJournal.Intent(id: "d", run: run.id, finding: "vendor\u{1F}uv cache prune"))
        // The process died after these moves, before recording them.
        let trashed = fixture.trash.appending(path: "moved.log")
        try FileManager.default.moveItem(at: moved, to: trashed)
        try FileManager.default.removeItem(at: vanished)

        #expect(await journal.reconcile(trash: { _ in fixture.trash }) == 4)
        #expect(await journal.reconcile(trash: { _ in fixture.trash }) == 0)

        run = try #require(await TidyJournal(directory: fixture.support).runs().first)
        let entry = try #require(run.entries.first)
        #expect(run.entries.count == 1 && entry.original == moved.path && entry.trashed == trashed.path)
        #expect(entry.state == .trashed && entry.bytes == 7)
        let reasons = Dictionary(uniqueKeysWithValues: run.skipped.map { ($0.finding, $0.reason) })
        #expect(reasons["scratch\u{1F}" + untouched.path] == "MUTX stopped before acting on this item.")
        #expect(reasons["scratch\u{1F}" + vanished.path]?.hasSuffix("isn’t in Trash.") == true)
        #expect(
            await journal.failures(of: "crashed")
                == ["scratch\u{1F}" + vanished.path, "vendor\u{1F}uv cache prune"])

        try await journal.restore(entry)
        #expect(try String(contentsOf: moved, encoding: .utf8) == "moved")
    }

    @Test func worktreeActionsMustMatchTheRuleAndTheRepository() async throws {
        let fixture = try TidyFixture()
        let repository = try fixture.folder("home/repo")
        let other = try fixture.folder("home/other")
        for folder in [repository, other] {
            _ = try await Git(at: folder).run(["init", "-q", "-b", "main"], timeout: 10)
            _ = try await Git(at: folder).run(["commit", "-q", "--allow-empty", "-m", "Fixture"], timeout: 10)
        }
        let tree = fixture.root.appending(path: "home/tree")
        let second = fixture.root.appending(path: "home/second")
        for url in [tree, second] {
            _ = try await Git(at: repository).run(["worktree", "add", "-q", "--detach", url.path], timeout: 10)
        }
        var worktrees = StubRule(id: "worktrees", safety: .recoverable)
        worktrees.actions = [.removeWorktree]
        let trashOnly = StubRule(id: "trash-only")
        let wrongRepository = try fixture.finding(
            tree, rule: "worktrees", action: TidyAction(.removeWorktree, [other.appending(path: ".git").path]))
        let wrongKind = try fixture.finding(
            second, rule: "trash-only",
            action: TidyAction(.removeWorktree, [repository.appending(path: ".git").path]))
        let run = await fixture.executor([worktrees, trashOnly]).apply(
            TidyPlan(findings: [wrongRepository, wrongKind], created: Date()), trigger: .manual,
            context: fixture.context())
        #expect(run.entries.isEmpty)
        let reasons = Dictionary(uniqueKeysWithValues: run.skipped.map { ($0.finding, $0.reason) })
        #expect(
            reasons[wrongRepository.id] == "The worktree belongs to a different repository than the plan says.")
        #expect(reasons[wrongKind.id] == "The rule trash-only doesn’t propose this kind of action.")
        #expect(
            FileManager.default.fileExists(atPath: tree.path)
                && FileManager.default.fileExists(atPath: second.path))
    }

    @Test func aRuleThatIgnoresCancellationStillStopsAtItsDeadline() async throws {
        let fixture = try TidyFixture()
        var stubborn = StubRule(id: "stubborn")
        stubborn.ignoresCancellation = true
        let survey = await TidyEngine.survey(fixture.context(), rules: [stubborn], seconds: 0.3)
        #expect(survey.outcomes.first?.problem == "Stopped after 0 seconds.")
        #expect(try #require(survey.outcomes.first?.seconds) < 2)
    }

    @Test func protectedThingsBelowTheTargetStopIt() async throws {
        let fixture = try TidyFixture()
        let marked = try fixture.file("home/scratch/marked/research/.mutx-keep", "")
        let holdout = try fixture.file("home/scratch/holdout/UNREAD-papers/a.pdf")
        let plain = try fixture.file("home/scratch/plain/a.txt")
        func target(_ url: URL, levels: Int) -> URL {
            (0..<levels).reduce(url) { url, _ in url.deletingLastPathComponent() }
        }
        let findings = try [target(marked, levels: 2), target(holdout, levels: 2), target(plain, levels: 1)].map
        {
            try fixture.finding($0, rule: "scratch")
        }
        #expect(TreeStats.measure(target(marked, levels: 2)).kept)
        #expect(!TreeStats.measure(target(plain, levels: 1)).kept)
        let run = await fixture.executor([StubRule(id: "scratch")]).apply(
            TidyPlan(findings: findings, created: Date()), trigger: .manual, context: fixture.context())
        #expect(run.entries.map(\.original) == [findings[2].path])
        #expect(run.skipped.map(\.reason) == Array(repeating: "Something inside it is protected.", count: 2))
        #expect(
            FileManager.default.fileExists(atPath: marked.path)
                && FileManager.default.fileExists(atPath: holdout.path))
    }

    @Test func actingMeasuresTheDiskEvenWithAStaleIndexBound() async throws {
        let fixture = try TidyFixture()
        let file = try fixture.file("home/scratch/busy/a.txt")
        let folder = file.deletingLastPathComponent()
        let scope = DiskIndexScope(
            home: fixture.home, temporary: fixture.root.appending(path: "T"),
            shared: fixture.root.appending(path: "shared"), fullDiskAccess: true, system: [])
        // Built before the change below and never brought up to date.
        let stale = try #require(try DiskIndex.openBlocking(scope, in: nil, rebuild: true)).0
        let finding = try fixture.finding(folder, rule: "scratch")
        let planned = Date()
        try await Task.sleep(for: .milliseconds(20))
        // Writing inside an existing file leaves the folder's own fingerprint as it was.
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data("changed".utf8))
        try handle.close()
        try Fingerprint.verify(folder, finding.fingerprint)

        // Finding reads the index while it is bound, so a survey would see the old state.
        let indexed = DiskIndex.$current.withValue(stale) { TreeStats.measure(folder) }
        let disk = TreeStats.measure(folder)
        #expect(try #require(indexed.newest) < planned)
        #expect(try #require(disk.newest) > planned)

        // The executor unbinds the index itself, whoever calls it.
        let run = await DiskIndex.$current.withValue(stale) {
            await fixture.executor([StubRule(id: "scratch")]).apply(
                TidyPlan(findings: [finding], created: planned), trigger: .manual, context: fixture.context())
        }
        #expect(run.entries.isEmpty)
        #expect(run.skipped.first?.reason == "Something inside it changed in the last hour.")
        #expect(FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func backdatedCopiesStaleAndForeignPlansAndUnknownTerritoryAreRefused() async throws {
        let fixture = try TidyFixture()
        let copied = try fixture.file("home/scratch/copied/a.txt")
        let old = Date(timeIntervalSince1970: 500_000_000)
        for url in [copied, copied.deletingLastPathComponent()] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }
        let finding = try fixture.finding(copied.deletingLastPathComponent(), rule: "scratch")
        var executor = fixture.executor([StubRule(id: "scratch")])
        executor.clock = { Date() }
        let fresh = await executor.apply(
            TidyPlan(findings: [finding], created: Date()), trigger: .manual, context: fixture.context())
        #expect(
            fresh.entries.isEmpty
                && fresh.skipped.first?.reason == "Something inside it changed in the last hour.")

        executor.clock = { Date().addingTimeInterval(5 * 3600) }
        let stale = await executor.apply(
            TidyPlan(findings: [finding], created: Date()), trigger: .manual, context: fixture.context())
        #expect(
            stale.skipped.first?.reason == "The plan is more than four hours old. Survey again before acting.")

        var elsewhere = StubRule(id: "scratch")
        elsewhere.territory = [fixture.root.appending(path: "home/Library/Caches").path]
        let outside = await fixture.executor([elsewhere]).apply(
            TidyPlan(findings: [finding], created: Date()), trigger: .manual, context: fixture.context())
        #expect(outside.skipped.first?.reason == "It’s outside the folders the rule scratch looks after.")
        #expect(FileManager.default.fileExists(atPath: copied.path))
    }

    @Test func anIncompleteCensusStopsCommandsToo() async throws {
        let fixture = try TidyFixture()
        let finding = TidyFinding(
            rule: "vendor", path: nil, title: "Prune", detail: "Fixture.", bytes: 0, lastActivity: nil,
            owner: nil,
            action: TidyAction(.command, ["/opt/homebrew/bin/uv", "cache", "prune"]), fingerprint: "")
        let run = await fixture.executor([StubRule(id: "vendor")], complete: false).apply(
            TidyPlan(findings: [finding], created: Date()), trigger: .manual, context: fixture.context())
        #expect(run.entries.isEmpty)
        #expect(run.skipped.map(\.reason) == ["MUTX couldn’t check every process, so it changed nothing."])
    }

    @Test func cliAndMCPPlansNeedTheAppsApprovalForReviewFindings() async throws {
        let fixture = try TidyFixture()
        let rule = StubRule(id: "history", safety: .irreplaceable)
        let first = try fixture.file("home/scratch/first.log")
        let second = try fixture.file("home/scratch/second.log")
        let executor = fixture.executor([rule])
        let plan = TidyPlan(findings: [try fixture.finding(first, rule: "history")], created: Date())
        let unapproved = await executor.apply(plan, trigger: .mcp, context: fixture.context())
        #expect(unapproved.entries.isEmpty && unapproved.skipped.first?.reason == "Automatic tidying is off.")

        try executor.approve(plan, until: Date().addingTimeInterval(600))
        let approved = await executor.apply(plan, trigger: .cli, context: fixture.context())
        #expect(approved.entries.map(\.original) == [first.path])

        // An approval covers one plan once.
        let other = TidyPlan(findings: [try fixture.finding(second, rule: "history")], created: Date())
        try executor.approve(other, until: Date().addingTimeInterval(-1))
        #expect(await executor.apply(other, trigger: .cli, context: fixture.context()).entries.isEmpty)
        #expect(await executor.apply(plan, trigger: .cli, context: fixture.context()).entries.isEmpty)
    }

    @Test func statusSubtractsWhatALaterApplyActedOn() async throws {
        let fixture = try TidyFixture()
        let first = try fixture.file("home/scratch/a/first.log")
        let second = try fixture.file("home/scratch/b/second.log")
        let rule = StubRule(id: "review", safety: .recoverable)
        let findings = [
            try fixture.finding(first, rule: "review"), try fixture.finding(second, rule: "review"),
        ]
        let executor = fixture.executor([rule])
        let survey = TidySurvey(
            date: Date(), outcomes: [.init(rule: "review", findings: findings, problem: nil, seconds: 0)],
            liveness: Liveness(holders: [], programs: [], complete: true).summary)
        await executor.publish(survey: survey, context: fixture.context())
        #expect(TidyStatus.read(from: fixture.support)?.pending.reviewItems == 2)

        let run = await executor.apply(
            TidyPlan(findings: [findings[0]], created: Date()), trigger: .manual, context: fixture.context())
        #expect(run.entries.count == 1)
        let status = try #require(TidyStatus.read(from: fixture.support))
        #expect(status.pending.reviewItems == 1 && status.pending.reviewBytes == 4096)
        #expect(status.projects.map(\.path) == [fixture.home.appending(path: "scratch").path])
    }

    @Test func purgeWaitsForTheMasterSwitch() async throws {
        let fixture = try TidyFixture()
        var policy = fixture.policy
        policy.automatic = true
        policy.consented = ["scratch"]
        let item = try fixture.file("home/auto.tmp")
        var rule = StubRule(id: "scratch")
        rule.found = [try fixture.finding(item, rule: "scratch")]
        let executor = fixture.executor([rule])
        let (_, run) = await executor.tidy(trigger: .scheduled, context: fixture.context(policy: policy))
        let trashed = try #require(run.entries.first?.trashed)
        // The fixture's clock runs two hours ahead, so a one-hour grace period has passed.
        policy.graceHours = 1
        policy.automatic = false
        _ = await executor.tidy(trigger: .scheduled, context: fixture.context(policy: policy))
        #expect(FileManager.default.fileExists(atPath: trashed))
        policy.automatic = true
        _ = await executor.tidy(trigger: .scheduled, context: fixture.context(policy: policy))
        #expect(!FileManager.default.fileExists(atPath: trashed))
    }

    @Test func aRuleWithNoGraceIsEmptiedAtTheNextUnattendedRun() async throws {
        let fixture = try TidyFixture()
        var policy = fixture.policy
        policy.automatic = true
        policy.consented = ["build", "scratch"]
        let build = try fixture.file("home/build.o")
        let scratch = try fixture.file("home/scratch.tmp")
        var quick = StubRule(id: "build")
        quick.graceHours = 0
        quick.found = [try fixture.finding(build, rule: "build")]
        var kept = StubRule(id: "scratch")
        kept.found = [try fixture.finding(scratch, rule: "scratch")]
        let (_, run) = await fixture.executor([quick, kept]).tidy(
            trigger: .scheduled, context: fixture.context(policy: policy))
        let trashed = Dictionary(uniqueKeysWithValues: run.entries.map { ($0.rule, $0.trashed) })
        let (buildTrash, scratchTrash) = (
            try #require(trashed["build"] ?? nil), try #require(trashed["scratch"] ?? nil)
        )
        #expect(FileManager.default.fileExists(atPath: buildTrash))
        quick.found = []
        kept.found = []
        _ = await fixture.executor([quick, kept]).tidy(
            trigger: .scheduled, context: fixture.context(policy: policy))
        #expect(!FileManager.default.fileExists(atPath: buildTrash))
        #expect(FileManager.default.fileExists(atPath: scratchTrash))
    }
}
