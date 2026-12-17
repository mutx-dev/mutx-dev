import Foundation
import Observation
import Testing
import os
@testable import MUTX
@testable import MUTXCore

private struct FakeRule: TidyRule {
    let id: String
    var title: String { id }
    var summary: String { "Fake rule." }
    var group = TidyGroup.temporary
    var safety = TidySafety.regenerable
    var defaultHours: Int { 24 }
    func territory(in context: TidyContext) -> [URL] { [] }
    func findings(in context: TidyContext) async throws -> [TidyFinding] { [] }
    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {}
}

private func finding(_ rule: String, _ name: String, _ bytes: Int64) -> TidyFinding {
    TidyFinding(
        rule: rule, path: "/private/tmp/\(name)", title: name, detail: "Old.", bytes: bytes, lastActivity: nil,
        owner: nil, action: .trash, fingerprint: "1:2:3:4")
}

private func folder() throws -> URL {
    let url = StorageLocation.physical(URL.temporaryDirectory).appending(path: "mutx-app-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

struct PermissionProbeTests {
    @Test func firstExistingProbeDecidesAndMissingOnesAreSkipped() throws {
        let root = try folder()
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o644], ofItemAtPath: root.appending(path: "locked").path)
            try? FileManager.default.removeItem(at: root)
        }
        let readable = root.appending(path: "readable")
        let locked = root.appending(path: "locked")
        let missing = root.appending(path: "missing").path
        try Data().write(to: readable)
        try Data().write(to: locked)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)

        #expect(FullDiskAccess.check([missing]) == .unknown)
        #expect(FullDiskAccess.check([missing, readable.path]) == .granted)
        #expect(FullDiskAccess.check([missing, locked.path, readable.path]) == .denied)
    }

    @Test func aSymbolicLinkProbeIsNeverFollowed() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "target")
        try Data().write(to: target)
        let link = root.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(FullDiskAccess.check([link.path]) != .granted)
    }
}

struct DiscoveryTests {
    @Test func findsHarnessesAndOutermostProjectFoldersWithoutFollowingLinks() throws {
        let home = try folder()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = FileManager.default
        for path in [
            ".codex", ".t3", "Developer/Code/Repos/app/.git", "Projects/notes", "src/tool/.git",
            "dev/a/b/c/d/.git",
        ] {
            try manager.createDirectory(at: home.appending(path: path), withIntermediateDirectories: true)
        }
        try manager.createSymbolicLink(
            at: home.appending(path: "GitHub"), withDestinationURL: home.appending(path: "src"))
        try manager.createSymbolicLink(
            at: home.appending(path: ".claude"), withDestinationURL: home.appending(path: ".codex"))
        let bollard = home.appending(path: "Bollard.app")

        let found = Discovery.scan(home: home, bollard: bollard)

        #expect(found.projectFolders.map(\.lastPathComponent) == ["Developer", "src"])
        #expect(found.harnesses.filter(\.found).map(\.name) == ["Codex", "T3 Code"])
        #expect(!found.bollard)
        try manager.createDirectory(at: bollard, withIntermediateDirectories: true)
        #expect(Discovery.scan(home: home, bollard: bollard).bollard)
    }

    @Test func repositorySearchStopsAtItsDepthAndBudget() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appending(path: "a/b/c/.git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: root.appending(path: "node_modules/x/.git"), withIntermediateDirectories: true)
        #expect(Discovery.containsRepository(root, depth: 3))
        #expect(!Discovery.containsRepository(root, depth: 2))
        #expect(!Discovery.containsRepository(root, depth: 3, budget: 1))
        #expect(!Discovery.containsRepository(root.appending(path: "node_modules"), depth: 0))
    }

    @Test func aHugeFirstFolderCantHideARepositoryBesideIt() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default
        for index in 0..<30 {
            try manager.createDirectory(
                at: root.appending(path: "a-huge/\(index)"), withIntermediateDirectories: true)
        }
        try manager.createDirectory(at: root.appending(path: "z-repo/.git"), withIntermediateDirectories: true)
        #expect(Discovery.containsRepository(root, depth: 3, budget: 10))
    }

    @Test func foldersMatchByIdentityNotSpelling() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let developer = root.appending(path: "Developer")
        try FileManager.default.createDirectory(at: developer, withIntermediateDirectories: true)
        let respelled = root.appending(path: "developer/")
        let insensitive =
            try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames == false
        #expect(Discovery.contains([developer], respelled) == insensitive)
        #expect(Discovery.contains([developer], root.appending(path: "Developer/")))
        #expect(!Discovery.contains([developer], root))
    }
}

struct PolicyUpdateTests {
    @Test func anUpdateKeepsEditsMadeElsewhereSinceTheLastRead() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "MUTX/policy.json")
        try TidyPolicy.update(at: file) { $0.hours["scratch"] = 12 }
        // Another process, such as `mutx --protect`, saves without the app knowing.
        var outside = TidyPolicy.load(from: file)
        outside.protected.append("/private/tmp/keep")
        outside.automatic = true
        try outside.save(to: file)

        let saved = try TidyPolicy.update(at: file) { $0.hours["scratch"] = 48 }

        #expect(saved.protected == ["/private/tmp/keep"])
        #expect(saved.automatic)
        #expect(TidyPolicy.load(from: file).hours == ["scratch": 48])
    }

    @Test func anUnreadablePolicyIsNeverReplacedWithDefaults() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "policy.json")
        let broken = Data(#"{"protected": ["/private/tmp/keep"],"#.utf8)
        try broken.write(to: file)

        #expect(throws: Failure.self) { try TidyPolicy.update(at: file) { $0.automatic = true } }
        #expect(try Data(contentsOf: file) == broken)
    }
}

@MainActor
struct TidyModelTests {
    /// A model whose engine acts on the fixture, with a stand-in Trash and journal, and defaults of its own.
    private func model(_ fixture: TidyFixture, rules: [any TidyRule], defaults: UserDefaults) -> TidyModel {
        let executor = fixture.executor(rules)
        let journal = TidyJournal(directory: fixture.support)
        let actions = TidyActions(
            context: { _, _ in fixture.context() },
            survey: { context, _, _ in
                TidySurvey(date: context.now, outcomes: [], liveness: context.liveness.summary)
            },
            apply: { await executor.apply($0, trigger: .manual, context: $1) },
            restore: { await executor.restore($0) }, redo: { await executor.redo($0, context: $1) },
            reconcile: { await executor.reconcile() }, journal: journal)
        return TidyModel(
            defaults: defaults, policyFile: fixture.support.appending(path: "policy.json"), actions: actions)
    }

    @Test func consentMovesFromTheAppsDefaultsIntoThePolicyOnce() throws {
        let fixture = try TidyFixture()
        let file = fixture.support.appending(path: "policy.json")
        try TidyPolicy.update(at: file) { $0.consented = ["kept"] }
        let suite = "mutx-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["scratch", "pytest"], forKey: "tidy.consented")

        let model = self.model(fixture, rules: [], defaults: defaults)
        defer { model.stop() }

        #expect(model.policy.consented == ["kept", "pytest", "scratch"])
        #expect(TidyPolicy.load(from: file).consented == ["kept", "pytest", "scratch"])
        #expect(defaults.object(forKey: "tidy.consented") == nil)
    }

    @Test func anUnreadablePolicyIsShownAndKeptUntilReset() throws {
        let fixture = try TidyFixture()
        let file = fixture.support.appending(path: "policy.json")
        try Data(#"{"protected": "/Users/me"}"#.utf8).write(to: file)
        let suite = "mutx-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["scratch"], forKey: "tidy.consented")

        let model = self.model(fixture, rules: [], defaults: defaults)
        defer { model.stop() }
        #expect(model.policyProblem != nil)
        #expect(!model.update { $0.automatic = true })
        #expect(defaults.stringArray(forKey: "tidy.consented") == ["scratch"])
        #expect(try String(contentsOf: file, encoding: .utf8) == #"{"protected": "/Users/me"}"#)

        model.resetPolicy()
        #expect(model.policyProblem == nil)
        #expect(model.update { $0.automatic = true })
        #expect(TidyPolicy.load(from: file).automatic)
    }

    @Test func surveysAreDueOncePerSessionThenEachInterval() {
        let now = Date()
        #expect(Schedule.due(since: nil, minutes: 0, now: now))
        #expect(!Schedule.due(since: now.addingTimeInterval(-86_400), minutes: 0, now: now))
        #expect(!Schedule.due(since: now.addingTimeInterval(-29 * 60), minutes: 30, now: now))
        #expect(Schedule.due(since: now.addingTimeInterval(-30 * 60), minutes: 30, now: now))
        #expect(!Schedule.due(since: now.addingTimeInterval(-4 * 60), minutes: 1, now: now))
        #expect(Schedule.due(since: now.addingTimeInterval(-5 * 60), minutes: 1, now: now))
    }

    @Test func scheduledSurveysWaitForSomeoneToLook() async throws {
        let fixture = try TidyFixture()
        let suite = "mutx-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let surveys = SurveyCount()
        let actions = TidyActions(
            context: { _, _ in fixture.context() },
            survey: { context, _, _ in
                await surveys.add(Task.currentPriority)
                return TidySurvey(date: context.now, outcomes: [], liveness: context.liveness.summary)
            },
            apply: { _, _ in fatalError("Nothing is applied.") }, restore: { _ in [:] },
            redo: { _, _ in fatalError("Nothing is redone.") }, reconcile: {},
            journal: TidyJournal(directory: fixture.support))
        let model = TidyModel(
            defaults: defaults, policyFile: fixture.support.appending(path: "policy.json"), actions: actions)
        defer { model.stop() }
        model.minutes = { 30 }
        func settle() async throws {
            for _ in 0..<200 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
            #expect(!model.busy)
        }

        await model.tick()
        #expect(await surveys.count == 0)
        #expect(model.surveyed == nil)

        model.attend(true)
        try await settle()
        let first = try #require(model.surveyed)
        #expect(await surveys.count == 1)
        await model.tick(now: first.addingTimeInterval(29 * 60))
        #expect(!model.busy && model.surveyed == first)
        await model.tick(now: first.addingTimeInterval(30 * 60))
        try await settle()
        #expect(await surveys.count == 2)

        model.attend(false)
        let later = try #require(model.surveyed).addingTimeInterval(90 * 60)
        await model.tick(now: later)
        #expect(!model.busy)
        #expect(await surveys.count == 2)
        // The menu bar panel can open without bringing MUTX forward; opening it still brings fresh figures.
        model.surveyIfDue(now: later)
        try await settle()
        #expect(await surveys.count == 3)
        // Only the first survey has nobody's figures on screen; checking shown figures again stays out of the way.
        #expect(await surveys.priorities == [.attended, .unattended, .unattended])
        model.refresh()
        try await settle()
        #expect(await surveys.priorities.last == .attended)
    }

    @Test func levelsNestAndSweepCoversAgentWorktrees() {
        let ids = TidyEngine.rules.map(\.id)
        let sweep = Set(ids.filter { NukeLevel.sweep.includes($0) })
        let deep = Set(ids.filter { NukeLevel.deep.includes($0) })
        let moab = Set(ids.filter { NukeLevel.moab.includes($0) })
        #expect(sweep.isStrictSubset(of: deep) && deep.isStrictSubset(of: moab))
        #expect(sweep.isSuperset(of: ["landed-agent-worktrees", "abandoned-agent-worktrees", "dot-worktrees"]))
        #expect(
            deep.isSuperset(of: ["simulators", "docker-build-cache", "idle-dependencies", "idle-build-outputs"])
        )
        #expect(moab.isSuperset(of: ["local-models", "ios-backups"]))
        #expect(["personal-media", "personal-apps"].allSatisfy(NukeLevel.moab.includes))
        #expect(!NukeLevel.moab.includes("personal-copies"))
        #expect(
            !["personal-media", "personal-apps", "personal-copies"].contains(where: NukeLevel.deep.includes))
        #expect(!moab.contains("worktree-report") && !moab.contains("system-areas"))
        let worktrees = SurveyScope.worktrees.rules
        #expect(worktrees.contains { $0.id == "worktree-report" })
        #expect(worktrees.allSatisfy { $0.group == .worktrees })
        #expect(SurveyScope.all.rules.map(\.id) == ids)
        #expect(
            SurveyScope.everyday.rules.allSatisfy { $0.safety == .regenerable && NukeLevel.everyday($0.id) })
        #expect(SurveyScope.all.covers(.worktrees) && !SurveyScope.worktrees.covers(.all))
        #expect(!SurveyScope.everyday.covers(.worktrees))
    }

    @Test func onlyTheVisibleViewRequestsMoreRulesAndBroaderResultsAreReusable() async throws {
        let fixture = try TidyFixture()
        let suite = "mutx-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = model(fixture, rules: [], defaults: defaults)
        defer { model.stop() }
        let requested = OSAllocatedUnfairLock(initialState: [SurveyScope]())
        model.actions.survey = { context, scope, _ in
            requested.withLock { $0.append(scope) }
            return TidySurvey(date: context.now, outcomes: [], liveness: context.liveness.summary)
        }
        model.minutes = { 0 }
        model.attend(true)
        await model.settled()
        #expect(model.surveyScope == .everyday && model.canReviewSurvey)
        // The cleanup panel scans projects itself at every level; the overview only keeps everyday figures.
        for level in NukeLevel.allCases {
            model.intensity = level
            model.scopeChanged()
            #expect(model.requestedScope == .everyday && !model.busy)
        }
        model.refreshTab()
        #expect(model.cleanupRefresh == 1 && !model.busy)
        for tab in [TidyTab.activity, .coverage] {
            model.tab = tab
            model.scopeChanged()
            await model.tick(now: .now.addingTimeInterval(3600))
            #expect(model.requestedScope == nil && !model.busy)
        }
        model.tab = .worktrees
        model.scopeChanged()
        await model.settled()
        #expect(model.surveyScope == .worktrees)
        model.tab = .rules
        model.scopeChanged()
        await model.settled()
        #expect(model.surveyScope == .all && model.canReviewSurvey)
        model.tab = .worktrees
        model.scopeChanged()
        #expect(!model.busy && model.canReviewSurvey)
        model.inCleanup = { false }
        model.scopeChanged()
        #expect(!model.canReviewSurvey && model.requestedScope == nil)
        model.projectFolders = { [fixture.root] }
        model.inCleanup = { true }
        model.scopeChanged()
        #expect(model.survey == nil)
        await model.settled()
        #expect(requested.withLock { $0 } == [.everyday, .worktrees, .all, .worktrees])
    }

    @Test func changingViewsDiscardsALateSurvey() async throws {
        let fixture = try TidyFixture()
        let suite = "mutx-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = model(fixture, rules: [], defaults: defaults)
        defer { model.stop() }
        let (events, signal) = AsyncStream<String>.makeStream()
        var received = events.makeAsyncIterator()
        model.actions.survey = { context, scope, _ in
            if scope == .all {
                signal.yield("running")
                do { try await Task.sleep(for: .seconds(60)) } catch { signal.yield("stopped") }
            }
            return TidySurvey(date: context.now, outcomes: [], liveness: context.liveness.summary)
        }
        model.tab = .rules
        model.attend(true)
        #expect(await received.next() == "running")
        model.tab = .overview
        model.scopeChanged()
        #expect(await received.next() == "stopped")
        await model.settled()
        #expect(model.surveyScope == .everyday && !model.busy)
        signal.finish()
    }

    @Test func freeSpaceIsSavedOnceAnHour() throws {
        let fixture = try TidyFixture()
        let suite = "mutx-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = TidyModel(defaults: defaults, policyFile: fixture.support.appending(path: "policy.json"))

        model.sampleSpace()
        #expect(model.space.count == 1 && model.free != nil)
        #expect(defaults.data(forKey: "tidy.space") != nil)
        defaults.removeObject(forKey: "tidy.space")
        let redraws = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = model.free
        } onChange: {
            redraws.withLock { $0 += 1 }
        }
        model.sampleSpace()
        #expect(model.space.count == 1)
        #expect(defaults.data(forKey: "tidy.space") == nil)
        // A few bytes either way doesn't change what the readouts show, so nothing redraws.
        #expect(redraws.withLock { $0 } == 0)
    }

    @Test func undoAndRedoGoThroughTheWindowsUndoManager() async throws {
        let fixture = try TidyFixture()
        let suite = "mutx-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = model(fixture, rules: [StubRule(id: "scratch")], defaults: defaults)
        defer { model.stop() }
        let first = try fixture.file("home/scratch/first.log", "first")
        let second = try fixture.file("home/scratch/second.log", "second")
        let manager = UndoManager()
        manager.groupsByEvent = false
        model.undoManager = manager

        manager.beginUndoGrouping()
        let run = try #require(
            await model.apply(
                [try fixture.finding(first, rule: "scratch"), try fixture.finding(second, rule: "scratch")],
                report: true))
        manager.endUndoGrouping()
        #expect(run.entries.count == 2)
        #expect(model.banner?.text == "Moved 2 items to Trash")
        #expect(model.report?.removed.count == 2 && model.report?.failures.isEmpty == true)
        #expect(manager.canUndo && manager.undoActionName == "Move 2 Items to Trash")
        #expect(!FileManager.default.fileExists(atPath: first.path))

        manager.undo()
        await model.settled()
        #expect(try String(contentsOf: first, encoding: .utf8) == "first")
        #expect(try String(contentsOf: second, encoding: .utf8) == "second")
        #expect(manager.canRedo && manager.redoActionName == "Move 2 Items to Trash")

        manager.redo()
        await model.settled()
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(manager.canUndo)

        // Undo follows what redo moved, then redo goes away once an item is no longer the one put back.
        manager.undo()
        await model.settled()
        #expect(FileManager.default.fileExists(atPath: first.path) && manager.canRedo)
        try FileManager.default.removeItem(at: second)
        try Data("someone else's".utf8).write(to: second)
        await model.reloadJournal()
        #expect(!manager.canRedo)
        #expect(try String(contentsOf: second, encoding: .utf8) == "someone else's")
    }

    @Test func aTidyShowsAtOnceWithoutWaitingForTheNextCheck() async throws {
        let fixture = try TidyFixture()
        let suite = "mutx-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let item = try fixture.file("home/scratch/a.log", "a")
        let kept = try fixture.file("home/scratch/b.log", "b")
        let findings = [try fixture.finding(item, rule: "scratch"), try fixture.finding(kept, rule: "scratch")]
        let executor = fixture.executor([StubRule(id: "scratch")])
        let actions = TidyActions(
            context: { _, _ in fixture.context() },
            survey: { context, _, _ in
                let present = findings.filter { FileManager.default.fileExists(atPath: $0.path ?? "") }
                return TidySurvey(
                    date: context.now,
                    outcomes: [.init(rule: "scratch", findings: present, problem: nil, seconds: 0)],
                    liveness: context.liveness.summary)
            },
            apply: { await executor.apply($0, trigger: .manual, context: $1) },
            restore: { await executor.restore($0) }, redo: { await executor.redo($0, context: $1) },
            reconcile: { await executor.reconcile() }, journal: TidyJournal(directory: fixture.support))
        let model = TidyModel(
            defaults: defaults, policyFile: fixture.support.appending(path: "policy.json"), actions: actions)
        defer { model.stop() }
        model.refresh(projectFolders: [])
        for _ in 0..<200 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.survey?.findings.count == 2)

        let run = try #require(await model.apply([findings[0]], report: true))
        // Before the check that follows has had a chance to run.
        #expect(model.survey?.findings.map(\.path) == [kept.path])
        #expect(model.lastRun?.id == run.id && model.report?.id == run.id)
    }

    @Test func theBannersUndoPutsEverythingBack() async throws {
        let fixture = try TidyFixture()
        let suite = "mutx-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = model(fixture, rules: [StubRule(id: "scratch")], defaults: defaults)
        defer { model.stop() }
        let item = try fixture.file("home/scratch/a.log", "a")
        await model.apply([try fixture.finding(item, rule: "scratch")], report: false)
        #expect(model.report == nil && model.banner != nil)

        model.undoBanner()
        await model.settled()
        #expect(model.banner == nil)
        #expect(try String(contentsOf: item, encoding: .utf8) == "a")
    }

    @Test func puttingTwoItemsBackSaysWhereTheRuleNowAsksFirst() async throws {
        let fixture = try TidyFixture()
        let suite = "mutx-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = model(fixture, rules: [StubRule(id: "scratch")], defaults: defaults)
        defer { model.stop() }
        let first = try fixture.file("home/scratch/first.log")
        let second = try fixture.file("home/scratch/second.log")
        let run = try #require(
            await model.apply(
                [try fixture.finding(first, rule: "scratch"), try fixture.finding(second, rule: "scratch")],
                report: false))

        await model.restore(run.entries)

        #expect(model.policy.corrections["scratch"]?.count == 2)
        #expect(model.notice?.hasPrefix("Put back 2 items. scratch now asks before acting in ") == true)
        #expect(model.notice?.hasSuffix(": you corrected it 2 times there.") == true)
        model.forgetCorrections(of: "scratch")
        #expect(model.policy.corrections.isEmpty)
    }

    @Test func aCheckInProgressLeavesTidyAvailableAndTheTidyStopsIt() async throws {
        let fixture = try TidyFixture()
        let suite = "mutx-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let moved = try fixture.file("home/scratch/a.log", "a")
        let changed = try fixture.file("home/scratch/b.log", "b")
        let findings = [
            try fixture.finding(moved, rule: "scratch"), try fixture.finding(changed, rule: "scratch"),
        ]
        let model = model(fixture, rules: [StubRule(id: "scratch")], defaults: defaults)
        defer { model.stop() }
        let (events, signal) = AsyncStream<String>.makeStream()
        var received = events.makeAsyncIterator()
        let checks = OSAllocatedUnfairLock(initialState: 0)
        model.actions.survey = { context, _, _ in
            let number = checks.withLock { count in
                count += 1
                return count
            }
            if number == 2 {
                signal.yield("checking")
                do { try await Task.sleep(for: .seconds(60)) } catch { signal.yield("stopped") }
                // Had this landed, the moved item would still show and the changed one would be gone.
                let stale = TidySurvey.Outcome(
                    rule: "scratch", findings: [findings[0]], problem: nil, seconds: 0)
                return TidySurvey(date: context.now, outcomes: [stale], liveness: context.liveness.summary)
            }
            let present = findings.filter { FileManager.default.fileExists(atPath: $0.path ?? "") }
            let outcome = TidySurvey.Outcome(rule: "scratch", findings: present, problem: nil, seconds: 0)
            return TidySurvey(date: context.now, outcomes: [outcome], liveness: context.liveness.summary)
        }
        typealias State = (applying: Bool, reviewable: Bool, phase: String?)
        let during = OSAllocatedUnfairLock<State?>(initialState: nil)
        let apply = model.actions.apply
        model.actions.apply = { plan, context in
            let state = await MainActor.run {
                (applying: model.applying, reviewable: model.canReviewSurvey, phase: model.phase)
            }
            during.withLock { $0 = state }
            return await apply(plan, context)
        }
        model.refresh()
        await model.settled()
        #expect(model.canReviewSurvey && model.survey?.findings.count == 2)

        // The half-hourly re-check starts. Tidy Now, the menu bar's Tidy and Review's Tidy follow `applying`
        // and `canReviewSurvey`, so they stay enabled while it runs.
        model.refresh()
        #expect(await received.next() == "checking")
        #expect(model.busy && model.phase != nil)
        #expect(!model.applying && model.canReviewSurvey)

        // One item changes after it was found. The tidy re-checks it and leaves it in place.
        try Data("written since".utf8).write(to: changed)
        let run = try #require(await model.apply(findings, report: false))
        #expect(await received.next() == "stopped")
        let state = try #require(during.withLock { $0 })
        #expect(state.applying && !state.reviewable && state.phase == nil)
        #expect(run.entries.map(\.original) == [moved.path])
        #expect(run.skipped.map(\.finding) == [findings[1].id])
        #expect(!FileManager.default.fileExists(atPath: moved.path))
        #expect(try String(contentsOf: changed, encoding: .utf8) == "written since")

        // The stopped check's result never lands; the check that follows the tidy does.
        await model.settled()
        #expect(!model.busy && model.canReviewSurvey)
        #expect(model.survey?.findings.map(\.path) == [changed.path])
        #expect(checks.withLock { $0 } == 3)
        signal.finish()
    }

    @Test func puttingBackDuringACheckStopsTheCheckFirst() async throws {
        let fixture = try TidyFixture()
        let suite = "mutx-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let item = try fixture.file("home/scratch/a.log", "a")
        let model = model(fixture, rules: [StubRule(id: "scratch")], defaults: defaults)
        defer { model.stop() }
        let run = try #require(await model.apply([try fixture.finding(item, rule: "scratch")], report: false))
        await model.settled()

        let (events, signal) = AsyncStream<String>.makeStream()
        var received = events.makeAsyncIterator()
        let blocked = OSAllocatedUnfairLock(initialState: false)
        model.actions.survey = { context, _, _ in
            let first = blocked.withLock { started in
                defer { started = true }
                return !started
            }
            if first {
                signal.yield("checking")
                do { try await Task.sleep(for: .seconds(60)) } catch { signal.yield("stopped") }
            }
            return TidySurvey(date: context.now, outcomes: [], liveness: context.liveness.summary)
        }
        let during = OSAllocatedUnfairLock<(applying: Bool, phase: String?)?>(initialState: nil)
        let restore = model.actions.restore
        model.actions.restore = { entries in
            let state = await MainActor.run { (applying: model.applying, phase: model.phase) }
            during.withLock { $0 = state }
            return await restore(entries)
        }
        model.refresh()
        #expect(await received.next() == "checking")
        #expect(model.busy && !model.applying)

        await model.restore(run.entries)
        // The check was stopped before anything moved, so it couldn't land figures from before the put back.
        let state = try #require(during.withLock { $0 })
        #expect(state.applying && state.phase == nil)
        #expect(await received.next() == "stopped")
        #expect(try String(contentsOf: item, encoding: .utf8) == "a")
        await model.settled()
        #expect(!model.busy && !model.applying)
        signal.finish()
    }
}

struct TidyOverviewTests {
    @Test func reportsExplainWhatIsKeptWithoutInflatingEitherAction() {
        let rules: [any TidyRule] = [
            FakeRule(id: "scratch"),
            FakeRule(id: "worktrees", group: .worktrees, safety: .irreplaceable),
        ]
        let held = TidyFinding(
            rule: "worktrees", path: "/kept", title: "Keep", detail: "Local edits",
            bytes: 42_000_000_000, lastActivity: nil, owner: "Dot", action: .report, fingerprint: "kept")
        let empty = finding("scratch", "empty", 0)
        let survey = TidySurvey(
            date: .now,
            outcomes: [
                .init(rule: "scratch", findings: [empty], problem: nil, seconds: 0),
                .init(rule: "worktrees", findings: [held], problem: nil, seconds: 0),
            ], liveness: Liveness.Summary(processes: 1, paths: 1, complete: true, bollard: false))
        let overview = TidyOverview(rules: rules, policy: TidyPolicy(), survey: survey)
        #expect(overview.total == 0)
        #expect(overview.automaticFindings == [empty])
        #expect(overview.reviewFindings.isEmpty)
        #expect(overview.reports == [held])
        #expect(overview.findings == survey.candidates)
        #expect(ReviewRequest(title: "Review", findings: [held, empty]).findings == [empty])
    }

    @Test func splitsAutomaticAndReviewAndIgnoresRulesThatAreOff() {
        let rules: [any TidyRule] = [
            FakeRule(id: "scratch"),
            FakeRule(id: "deps", group: .dependencies, safety: .recoverable),
            FakeRule(id: "logs", group: .agents, safety: .irreplaceable),
            FakeRule(id: "quiet"),
        ]
        var policy = TidyPolicy()
        policy.modes = ["logs": .automatic, "quiet": .off]
        let survey = TidySurvey(
            date: .now,
            outcomes: [
                .init(
                    rule: "scratch", findings: [finding("scratch", "a", 10), finding("scratch", "b", 30)],
                    problem: nil, seconds: 0),
                .init(rule: "deps", findings: [finding("deps", "c", 100)], problem: nil, seconds: 0),
                .init(rule: "logs", findings: [finding("logs", "d", 1000)], problem: nil, seconds: 0),
                .init(rule: "quiet", findings: [finding("quiet", "e", 5)], problem: nil, seconds: 0),
            ],
            liveness: Liveness.Summary(processes: 0, paths: 0, complete: true, bollard: false))

        let overview = TidyOverview(rules: rules, policy: policy, survey: survey)

        #expect(overview.automatic == 40)
        #expect(overview.review == 1100)
        #expect(overview.rules.map(\.mode) == [.automatic, .review, .review, .off])
        #expect(overview.rules[0].findings.map(\.title) == ["b", "a"])
        #expect(overview.automaticFindings.count == 2)
        #expect(overview.group(.temporary).map(\.id) == ["scratch", "quiet"])
        #expect(TidyOverview(rules: rules, policy: policy, survey: nil).total == 0)

        // An item the person put back waits for them even though its rule is automatic.
        policy.correct("scratch", .restored, path: "/tmp/b", scope: "/tmp", date: .now)
        let corrected = TidyOverview(rules: rules, policy: policy, survey: survey)
        #expect(corrected.automatic == 10 && corrected.review == 1130)
        #expect(corrected.automaticFindings.map(\.title) == ["a"])
        #expect(corrected.reviewFindings.map(\.title) == ["b", "c", "d"])
        #expect(corrected.held.values.first?.hasPrefix("You restored this on ") == true)
    }

    @Test func reclaimedBinsSeparateRunsAndDropRestoredItems() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let dates = TimeRange.week.bins(ending: now, calendar: calendar)
        func run(_ trigger: TidyTrigger, _ started: Date, _ entries: [(Int64, TidyEntry.State)]) -> TidyRun {
            var run = TidyRun(id: UUID().uuidString, trigger: trigger, started: started)
            run.entries = entries.map { bytes, state in
                TidyEntry(
                    id: UUID().uuidString, run: run.id, rule: "r", original: "/x", trashed: nil, bytes: bytes,
                    date: started, state: state, restore: nil)
            }
            return run
        }
        let runs = [
            run(.scheduled, now, [(100, .trashed), (50, .restored)]),
            run(.manual, now, [(7, .purged)]),
            run(.hook, now.addingTimeInterval(-86_400), [(3, .removed)]),
            run(.scheduled, now.addingTimeInterval(-30 * 86_400), [(999, .trashed)]),
        ]

        let bins = TidyOverview.reclaimed(runs, dates: dates, range: .week, calendar: calendar)

        #expect(bins.unattended.suffix(2) == [3, 100])
        #expect(bins.manual.last == 7)
        #expect(bins.unattended.compactMap(\.self).reduce(0, +) == 103)
    }

    @Test func onlyUnseenDefaultAutomaticRulesAreHeldForReview() {
        let rules: [any TidyRule] = [
            FakeRule(id: "seen"), FakeRule(id: "new"), FakeRule(id: "chosen"),
            FakeRule(id: "deps", safety: .recoverable),
        ]
        var policy = TidyPolicy()
        policy.modes = ["chosen": .automatic]
        policy.consented = ["seen"]

        let held = TidyOverview.unannounced(rules, policy: policy)

        #expect(held.map(\.id) == ["new"])
    }

    @Test func newRegenerableRulesJoinAutomaticTidyingOnlyWhenItIsOn() {
        let rules: [any TidyRule] = [FakeRule(id: "cache"), FakeRule(id: "deps", safety: .recoverable)]
        var policy = TidyPolicy()
        policy.automatic = false
        #expect(TidyOverview.admit(rules, policy: policy).joining.isEmpty)
        #expect(TidyOverview.admit(rules, policy: policy).held.map(\.id) == ["cache", "deps"])
        policy.automatic = true
        let (joining, held) = TidyOverview.admit(rules, policy: policy)
        #expect(joining.map(\.id) == ["cache"])
        #expect(held.map(\.id) == ["deps"])
    }

    @Test func announcesOnlyUnattendedRunsFinishedSinceTheLastNotice() {
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        func run(_ trigger: TidyTrigger, finished: Date?, bytes: Int64) -> TidyRun {
            var run = TidyRun(id: UUID().uuidString, trigger: trigger, started: since.addingTimeInterval(-60))
            run.finished = finished
            run.entries = [
                TidyEntry(
                    id: UUID().uuidString, run: run.id, rule: "r", original: "/x", trashed: nil, bytes: bytes,
                    date: since, state: .trashed, restore: nil)
            ]
            return run
        }
        let later = since.addingTimeInterval(600)
        let runs = [
            run(.scheduled, finished: since.addingTimeInterval(60), bytes: 100),
            run(.hook, finished: later, bytes: 20),
            run(.manual, finished: later, bytes: 5000),
            run(.scheduled, finished: since, bytes: 7),
            run(.scheduled, finished: nil, bytes: 9),
        ]

        let news = TidyOverview.announcement(runs, after: since)

        #expect(news?.bytes == 120)
        #expect(news?.items == 2)
        #expect(news?.latest == later)
        #expect(TidyOverview.announcement(runs, after: later) == nil)
    }

    @Test func freeSpaceKeepsTheLatestSamplePerHourAndBin() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let hour = Date(
            timeIntervalSince1970: 1_800_000_000 - 1_800_000_000.truncatingRemainder(dividingBy: 3600))
        var samples = [SpaceSample]()
        samples = SpaceSample.record(
            SpaceSample(date: hour.addingTimeInterval(-100 * 86_400), free: 1), in: samples, calendar: calendar)
        samples = SpaceSample.record(
            SpaceSample(date: hour.addingTimeInterval(60), free: 10), in: samples, calendar: calendar)
        samples = SpaceSample.record(
            SpaceSample(date: hour.addingTimeInterval(120), free: 20), in: samples, calendar: calendar)
        samples = SpaceSample.record(
            SpaceSample(date: hour.addingTimeInterval(3700), free: 30), in: samples, calendar: calendar)

        #expect(samples.map(\.free) == [20, 30])
        let dates = TimeRange.hours.bins(ending: hour.addingTimeInterval(3700), calendar: calendar)
        let values = TidyOverview.free(samples, dates: dates, range: .hours, calendar: calendar)
        #expect(values.suffix(2) == [20, 30])
        #expect(values.dropLast(2).allSatisfy { $0 == nil })
    }
}

private actor SurveyCount {
    private(set) var priorities: [TaskPriority] = []
    var count: Int { priorities.count }
    func add(_ priority: TaskPriority) { priorities.append(priority) }
}

@MainActor
struct MonitorScheduleTests {
    private func monitor(alerts: Bool) throws -> (Monitor, Scratch, UserDefaults, String) {
        let scratch = try Scratch()
        let suite = "mutx-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        var options = MonitorOptions()
        options.groups = [.temporary]
        options.menuBar = false
        options.alerts = alerts
        defaults.set(try JSONEncoder().encode(options), forKey: "monitor.options")
        let monitor = Monitor(
            defaults: defaults, home: scratch.url, historyFile: scratch.url.appending(path: "Storage.plist"),
            temporary: scratch.url, shared: scratch.url)
        return (monitor, scratch, defaults, suite)
    }

    @Test func storageWaitsForSomeoneUnlessAlertsNeedIt() throws {
        let (quiet, quietScratch, quietDefaults, quietSuite) = try monitor(alerts: false)
        defer {
            quiet.stop()
            quietDefaults.removePersistentDomain(forName: quietSuite)
            withExtendedLifetime(quietScratch) {}
        }
        quiet.start()
        #expect(quiet.scanned == nil && !quiet.active)
        quiet.attend(true)
        #expect(quiet.scanned != nil && quiet.active)

        let (alerting, alertScratch, alertDefaults, alertSuite) = try monitor(alerts: true)
        defer {
            alerting.stop()
            alertDefaults.removePersistentDomain(forName: alertSuite)
            withExtendedLifetime(alertScratch) {}
        }
        alerting.start()
        #expect(alerting.scanned != nil)
    }
}
