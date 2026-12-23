import Foundation
import Testing
import os

@testable import MUTXCore

@Suite(.attended) struct ExecutorProtectionTests {
    /// Simulates activity beginning while the checkout's online verification is in flight.
    private actor Activity {
        private(set) var checked = false
        private(set) var requests = [Bool]()

        func verified() { checked = true }

        func capture(_ bollard: Bool, after: Liveness) -> Liveness {
            requests.append(bollard)
            return checked ? after : Liveness(holders: [], programs: [], complete: true, bollard: bollard)
        }

        func changeDuringRecheck(_ bollard: Bool, _ change: @Sendable () throws -> Void) -> Liveness {
            requests.append(bollard)
            if requests.count == 2 {
                do { try change() } catch { Issue.record(error) }
            }
            return Liveness(holders: [], programs: [], complete: true, bollard: bollard)
        }
    }

    @Test func checkoutRechecksProcessesAndRequestedBollardAfterVerification() async throws {
        let fixture = try await AuditFixture()
        let files = fixture.files
        let now = Date().addingTimeInterval(7200)
        let context = TidyContext(
            home: files.home, temporary: files.root, now: now,
            liveness: Liveness(holders: [], programs: [], complete: true, bollard: true),
            policy: files.policy, projectFolders: [files.root])
        let verified = try await VerifiedCheckout.inspect(fixture.root, in: context, remote: { _ in })
        let plan = TidyPlan(findings: [verified.finding], created: now)
        let editor = Liveness.Holder(
            pid: 21, name: "Editor", path: fixture.root.appending(path: "nested/kept.txt").path)
        let cases: [(Liveness, String)] = [
            (Liveness(holders: [editor], programs: [], complete: true, bollard: true), "Editor"),
            (Liveness(holders: [], programs: [], complete: false, bollard: true), "every process"),
            (Liveness(holders: [], programs: [], complete: true), "Bollard"),
            (Liveness(holders: [], programs: [], complete: true, bollardProblem: "Unavailable"), "Bollard"),
        ]
        for (latest, reason) in cases {
            let activity = Activity()
            let rule = CheckoutRule(allowed: [fixture.root], remote: { _ in await activity.verified() })
            var executor = files.executor([rule])
            executor.clock = { now }
            executor.census = { await activity.capture($0, after: latest) }
            let run = await executor.apply(plan, trigger: .manual, context: context)
            #expect(await activity.checked)
            #expect(await activity.requests == [true, true])
            #expect(run.entries.isEmpty && run.skipped.first?.reason.contains(reason) == true)
            #expect(await executor.journal.failures(of: run.id).isEmpty)
            #expect(FileManager.default.fileExists(atPath: fixture.root.path))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.trash.path).isEmpty)
    }

    @Test func noScheduledOrApprovedHeadlessPlanCanVerifyOrMoveACheckout() async throws {
        let files = try TidyFixture()
        let folder = try files.folder("home/project")
        #expect(TidyEngine.rule(VerifiedCheckout.ruleID) == nil)
        let rule = CheckoutRule(
            allowed: [folder],
            remote: { _ in
                Issue.record("Only an explicit, in-app verification may contact GitHub.")
            })
        let executor = files.executor([rule])
        let context = TidyContext(
            home: files.home, temporary: files.root, now: executor.clock(),
            liveness: Liveness(holders: [], programs: [], complete: true), policy: files.policy,
            projectFolders: [files.home])
        #expect(try await rule.findings(in: context).isEmpty)
        let finding = try files.finding(
            folder, rule: rule.id,
            action: .init(.trash, ["octo", "project", "main", String(repeating: "b", count: 40)]))
        let plan = TidyPlan(findings: [finding], created: context.now)
        for trigger in [TidyTrigger.cli, .mcp, .scheduled, .hook] {
            try executor.approve(plan, until: Date().addingTimeInterval(60))
            let run = await executor.apply(plan, trigger: trigger, context: context)
            #expect(run.entries.isEmpty && run.skipped.first?.reason.contains("in the app") == true)
        }
        #expect(FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func redoFindsANewKeepMarkerInsideTheRestoredFolder() async throws {
        let files = try TidyFixture()
        let folder = try files.folder("home/scratch")
        _ = try files.file("home/scratch/nested/file")
        let rule = StubRule(id: "scratch")
        let executor = files.executor([rule])
        let finding = try files.finding(folder, rule: rule.id)
        let run = await executor.apply(
            TidyPlan(findings: [finding], created: Date()), trigger: .manual, context: files.context())
        let entry = try #require(run.entries.first)
        #expect(await executor.restore([entry]).isEmpty)
        let marker = try files.file("home/scratch/nested/.mutx-keep")
        let redo = await executor.redo([entry], context: files.context())
        #expect(redo.entries.isEmpty && redo.skipped.first?.reason.contains("protected") == true)
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func personalFilesAreHeldIfTheyBecomeBusyAfterPreview() async throws {
        let files = try TidyFixture()
        let target = try files.file("home/Movies/Original.mov")
        var rule = StubRule(id: "personal-media", safety: .irreplaceable)
        rule.defaultHours = 0
        let finding = try files.finding(target, rule: rule.id)
        let plan = TidyPlan(findings: [finding], created: Date())
        let activity = Activity()
        let busy = Liveness(
            holders: [.init(pid: 7, name: "Video editor", path: target.path)],
            programs: [], complete: true)
        var executor = files.executor([rule])
        executor.census = { requested in
            let snapshot = await activity.capture(requested, after: busy)
            await activity.verified()
            return snapshot
        }
        let run = await executor.apply(plan, trigger: .manual, context: files.context())
        #expect(await activity.requests == [false, false])
        #expect(run.entries.isEmpty && run.skipped.first?.reason.contains("Video editor") == true)
        #expect(try Data(contentsOf: target) == Data("fixture".utf8))
    }

    @Test(arguments: ["personal-media", VerifiedCheckout.ruleID])
    func nestedChangesDuringTheLastCensusAreProtected(_ ruleID: String) async throws {
        let files = try TidyFixture()
        let folder = try files.folder("home/collection")
        _ = try files.file("home/collection/nested/existing")
        let rule = StubRule(id: ruleID, safety: .irreplaceable)
        let action: TidyAction =
            ruleID == VerifiedCheckout.ruleID
            ? .init(.trash, ["octo", "project", "main", String(repeating: "a", count: 40)]) : .trash
        let finding = try files.finding(folder, rule: rule.id, action: action)
        let activity = Activity()
        var executor = files.executor([rule])
        executor.census = { requested in
            await activity.changeDuringRecheck(requested) {
                _ = try files.file("home/collection/nested/.env.local")
            }
        }
        let run = await executor.apply(
            TidyPlan(findings: [finding], created: Date()), trigger: .manual, context: files.context())
        #expect(await activity.requests == [false, false])
        #expect(run.entries.isEmpty && run.skipped.first?.reason.contains("protected") == true)
        try Fingerprint.verify(folder, finding.fingerprint)
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "nested/.env.local").path))
        #expect(await executor.journal.failures(of: run.id).isEmpty)
    }

    @Test func mixedTrackRechecksItsCollectionAfterTheLastCensus() async throws {
        let files = try TidyFixture()
        _ = try files.file("home/Library/Safari/Bookmarks.plist", "")
        let collection = try files.folder("home/Music/DJ Music")
        let track = try files.file("home/Music/DJ Music/Loose/track.flac")
        _ = try files.file("home/Music/DJ Music/Loose/set.m3u8")
        let context = files.context()
        let review = await SpaceReview.scan(context, minimumBytes: 1)
        let finding = try #require(review.findings.first { $0.url?.path == track.path })
        let rule = PersonalMediaRule(minimumBytes: 1)
        #expect(rule.activityTargets(for: track, in: context).map(\.path) == [track.path, collection.path])
        let activity = Activity()
        var executor = files.executor([rule])
        executor.census = { requested in
            await activity.changeDuringRecheck(requested) {
                _ = try files.file("home/Music/DJ Music/Loose/Package.swift")
            }
        }
        let run = await review.apply([finding.id], created: context.now, in: context, executor: executor)
        #expect(await activity.requests == [false, false])
        #expect(run.entries.isEmpty && run.skipped.count == 1)
        try Fingerprint.verify(track, finding.fingerprint)
        #expect(await executor.journal.failures(of: run.id).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.trash.path).isEmpty)
    }

    @Test func replacementFolderDuringTheLastCensusLeavesBothItemsInPlace() async throws {
        let files = try TidyFixture()
        let movies = try files.folder("home/Movies")
        let replacement = try files.folder("home/Spare")
        let original = try files.file("home/Movies/Selected.mov")
        _ = try files.file("home/Spare/Selected.mov", "unreviewed")
        let backup = files.home.appending(path: "Previous")
        let rule = StubRule(id: "personal-media", safety: .irreplaceable)
        let finding = try files.finding(original, rule: rule.id)
        let activity = Activity()
        var executor = files.executor([rule])
        executor.census = { requested in
            await activity.changeDuringRecheck(requested) {
                try FileManager.default.moveItem(at: movies, to: backup)
                try FileManager.default.moveItem(at: replacement, to: movies)
            }
        }
        let run = await executor.apply(
            TidyPlan(findings: [finding], created: Date()), trigger: .manual, context: files.context())
        #expect(await activity.requests == [false, false])
        #expect(run.entries.isEmpty && run.skipped.count == 1)
        #expect(try Data(contentsOf: original) == Data("unreviewed".utf8))
        #expect(try Data(contentsOf: backup.appending(path: "Selected.mov")) == Data("fixture".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.trash.path).isEmpty)
    }

    @Test func futurePlanAndExpiryDuringTheLastCensusLeaveTheBatchUntouched() async throws {
        let files = try TidyFixture()
        var rule = StubRule(id: "personal-media", safety: .irreplaceable)
        rule.defaultHours = 0
        let items = try ["first", "second"].map { try files.file("home/Movies/" + $0 + ".mov") }
        let findings = try items.map { try files.finding($0, rule: rule.id) }
        let created = Date()
        let plan = TidyPlan(findings: findings, created: created)
        let clock = OSAllocatedUnfairLock(initialState: created.addingTimeInterval(-61))
        let activity = Activity()
        var executor = files.executor([rule])
        executor.clock = { clock.withLock { $0 } }
        executor.census = { requested in
            await activity.changeDuringRecheck(requested) {
                clock.withLock { $0 = created.addingTimeInterval(TidyExecutor.planSeconds + 1) }
            }
        }
        let future = await executor.apply(plan, trigger: .manual, context: files.context())
        #expect(future.entries.isEmpty && future.skipped.count == 2)
        #expect(future.skipped.allSatisfy { $0.reason.contains("future") })
        #expect(await activity.requests.isEmpty)
        clock.withLock { $0 = created }
        let expired = await executor.apply(plan, trigger: .manual, context: files.context())
        #expect(await activity.requests == [false, false])
        #expect(expired.entries.isEmpty && expired.skipped.count == 2)
        #expect(expired.skipped.allSatisfy { $0.reason.contains("four hours") })
        #expect(items.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        #expect(await executor.journal.failures(of: expired.id).isEmpty)
    }

    @Test func oneShotRulesCannotRunFromApprovalsSchedulesOrRedo() async throws {
        let files = try TidyFixture()
        var policy = files.policy
        policy.automatic = true
        let rules = NukeLevel.extraRules + [PersonalMediaRule(), CopyReviewRule(), MacAppRule()]
        let ids = Set(rules.map(\.id))
        #expect(
            ids == [
                "developer-outputs", "developer-caches", "developer-worktrees", "browser-caches",
                "personal-media", "personal-copies", "personal-apps",
            ])
        #expect(ids.isDisjoint(with: TidyEngine.rules.map(\.id)))
        #expect(ids.union([VerifiedCheckout.ruleID]) == Set(TidyExecutor.manualActions.keys))
        for id in ids { policy.modes[id] = .automatic }
        let context = files.context(policy: policy)
        let executor = files.executor(rules)
        let (survey, scheduled) = await executor.tidy(trigger: .scheduled, context: context)
        #expect(survey.outcomes.isEmpty && scheduled.entries.isEmpty)
        for id in ids {
            let target =
                try id == "personal-media" ? files.file("home/Movies/movie.mov") : files.folder("home/" + id)
            let kind = try #require(TidyExecutor.manualActions[id])
            let finding = try files.finding(target, rule: id, action: .init(kind, []))
            let plan = TidyPlan(findings: [finding], created: Date())
            for trigger in [TidyTrigger.cli, .mcp, .scheduled, .hook] {
                try executor.approve(plan, until: Date().addingTimeInterval(60))
                let run = await executor.apply(plan, trigger: trigger, context: context)
                #expect(run.entries.isEmpty && run.skipped.first?.reason.contains("in the app") == true)
            }
            guard kind == .trash else { continue }
            let simulated = files.executor([StubRule(id: id)])
            let manual = await simulated.apply(plan, trigger: .manual, context: context)
            let entry = try #require(manual.entries.first)
            #expect(await simulated.restore([entry]).isEmpty)
            #expect(await simulated.journal.redoable([entry.id]) == false)
            let redo = await simulated.redo([entry], context: context)
            #expect(redo.entries.isEmpty && redo.skipped.first?.reason.contains("MOAB") == true)
            #expect(FileManager.default.fileExists(atPath: target.path))
        }
    }
}
