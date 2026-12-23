import Foundation
import Testing
@testable import MUTX
@testable import MUTXCore

@Suite(.attended) struct NukeTests {
    private func survey(_ items: [TidyFinding], at now: Date = .now) -> TidySurvey {
        TidySurvey(
            date: now,
            outcomes: Dictionary(grouping: items, by: \.rule).map {
                .init(rule: $0.key, findings: $0.value, problem: nil, seconds: 0)
            },
            liveness: .init(processes: 1, paths: 0, complete: true, bollard: false))
    }

    private func context(_ f: TidyFixture, policy: TidyPolicy? = nil) -> TidyContext {
        TidyContext(
            home: f.home, temporary: f.root, now: Date().addingTimeInterval(7200),
            liveness: f.context().liveness, policy: policy ?? f.policy, projectFolders: [f.root])
    }

    @Test func levelsAreNestedAndOnlyMOABIncludesPersonalFilesButNeverReportsOrUnknownRules() throws {
        let f = try TidyFixture()
        let examples: [(String, TidyAction)] = [
            ("node-compile-cache", .trash), ("npx-cache", .trash),
            ("dot-worktrees", .init(.removeWorktree)), ("abandoned-agent-worktrees", .init(.removeWorktree)),
            ("developer-outputs", .trash), ("developer-caches", .trash),
            ("developer-worktrees", .init(.removeWorktree)), ("worktree-report", .report),
            ("codex-old-sessions", .trash), ("tool-download-caches", .init(.command)),
            ("personal-media", .trash), ("verified-github-checkouts", .trash), ("idle-build-outputs", .report),
            ("screenshots", .trash), ("archived", .trash), ("prunable-worktrees", .init(.pruneWorktrees)),
        ]
        let items = try examples.map { try f.finding(f.file("home/\($0.0)"), rule: $0.0, action: $0.1) }
        let scan = survey(items)
        var policy = f.policy
        let plans = NukeLevel.allCases.map { NukePlan(level: $0, survey: scan, policy: policy) }
        // Sweep moves files and worktrees; Deep adds reviewed commands and screenshots; MOAB adds personal media.
        // Old sessions start off.
        let deep = Array(items.prefix(7)) + [items[9], items[13], items[15]]
        let moab = deep + [items[10]]
        #expect(Set(plans[0].findings.map(\.id)) == Set(items.prefix(7).map(\.id)))
        #expect(Set(plans[1].findings.map(\.id)) == Set(deep.map(\.id)))
        #expect(Set(plans[2].findings.map(\.id)) == Set(moab.map(\.id)))
        #expect(plans[2].bytes == Int64(moab.count) * 4096)
        #expect(!plans[2].expired(at: scan.date.addingTimeInterval(14_400)))
        #expect(plans[2].expired(at: scan.date.addingTimeInterval(14_401)))
        policy.modes["node-compile-cache"] = .off
        #expect(!NukePlan(level: .moab, survey: scan, policy: policy).findings.contains(items[0]))
        let normal = Set(TidyEngine.rules.map(\.id))
        #expect(normal.isDisjoint(with: Set(examples[4...6].map(\.0))))
        #expect(!normal.contains(VerifiedCheckout.ruleID))
        #expect(!normal.contains("personal-media"))
    }

    @Test func oneScanServesEveryLevelAndOnlyMOABTakesWhatWasUsedThisHour() throws {
        let f = try TidyFixture()
        let folder = try f.folder("home/Projects/Keep")
        var policy = f.policy
        policy.hours["idle-dependencies"] = 48
        policy.modes["abandoned-agent-worktrees"] = .off
        let original = context(f, policy: policy)
        let fresh = NukeLevel.moab.context(original, keeping: [folder])
        #expect(fresh.policy.protects(folder) && !original.policy.protects(folder))
        #expect(fresh.policy.hours["idle-dependencies"] == 0 && fresh.policy.hours["personal-media"] == 0)
        #expect(NukeLevel.sweep.context(original).policy.hours == fresh.policy.hours)
        #expect(fresh.policy.modes["abandoned-agent-worktrees"] == .off)
        #expect(original.policy.hours["idle-build-outputs"] == nil)
        let now = Date()
        func used(_ name: String, _ seconds: TimeInterval) throws -> TidyFinding {
            let url = try f.file("home/\(name)")
            return TidyFinding(
                rule: "npx-cache", path: url.path, title: name, detail: "Fixture.", bytes: 4096,
                lastActivity: now.addingTimeInterval(-seconds), owner: "Test", action: .trash,
                fingerprint: try Fingerprint.of(url))
        }
        let recent = try used("recent", 600)
        let old = try used("old", 7200)
        let scan = survey([recent, old], at: now)
        #expect(NukePlan(level: .sweep, survey: scan, policy: policy).findings == [old])
        #expect(NukePlan(level: .deep, survey: scan, policy: policy).findings == [old])
        #expect(Set(NukePlan(level: .moab, survey: scan, policy: policy).findings) == [recent, old])
    }

    @Test func changingScopeOrApprovingHiddenItemsCannotMoveAnything() async throws {
        let f = try TidyFixture()
        let ctx = context(f)
        let root = try f.folder("home/Build")
        let folder = try f.folder("home/Build/Nested")
        let outer = try f.finding(root, rule: "developer-outputs")
        let inner = try f.finding(folder, rule: "npx-cache")
        let scan = survey([inner, outer], at: ctx.now)
        let plan = NukePlan(level: .deep, survey: scan, policy: f.policy, roots: ctx.projectFolders)
        #expect(plan.findings.map(\.id) == [outer.id])
        let executor = f.executor([StubRule(id: outer.rule)])
        for chosen in [Set<String>(), [inner.id], [outer.id, inner.id]] {
            let run = await plan.apply(chosen, in: ctx, executor: executor)
            #expect(run.entries.isEmpty && !run.skipped.isEmpty)
        }
        let changed = await plan.apply([outer.id], in: f.context(), executor: executor)
        #expect(changed.entries.isEmpty && !changed.skipped.isEmpty)
        #expect(FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func reviewMeasurementsOnlyApplyToTheExactSelectedPlanItems() async throws {
        let f = try TidyFixture()
        let ctx = context(f)
        let items = try ["valid", "stale", "altered", "unselected", "replaced"].map {
            try f.finding(f.folder("home/" + $0), rule: "developer-outputs")
        }
        let plan = NukePlan(level: .deep, survey: survey(items, at: ctx.now), policy: f.policy)
        var estimate = Freeable()
        estimate.apparent = 4096
        estimate.bytes = 101
        estimate.cloned = 3995
        let measured = items.enumerated().map { index, item in
            TidyFinding(
                rule: item.rule, path: item.path, title: item.title, detail: item.detail,
                bytes: item.bytes, lastActivity: item.lastActivity, owner: item.owner,
                action: index == 2 ? .report : item.action,
                fingerprint: index == 1 ? "another file" : item.fingerprint, freeable: estimate)
        }
        let paths = try items.map { try #require($0.path) }
        let old = try #require(items[4].url)
        try FileManager.default.moveItem(at: old, to: f.root.appending(path: "previous"))
        _ = try f.folder("home/replaced")
        let run = await plan.apply(
            Set(items.map(\.id)).subtracting([items[3].id]), measured: measured, in: ctx,
            executor: f.executor([StubRule(id: "developer-outputs")]))
        let receipts = Dictionary(uniqueKeysWithValues: run.entries.map { ($0.original, $0.promised) })
        #expect(receipts.count == 3)
        #expect(receipts[paths[0]] == 101)
        // Empty directories give back zero bytes when the executor has to measure them itself.
        #expect(receipts[paths[1]] == 0)
        #expect(receipts[paths[2]] == 0)
        #expect(FileManager.default.fileExists(atPath: paths[3]))
        #expect(FileManager.default.fileExists(atPath: old.path))
        #expect(run.skipped.map(\.finding) == [items[4].id])
    }

    @Test func verifyEveryFullBranchAndUnpeeledTag() throws {
        let head = String(repeating: "1", count: 40)
        let tag = String(repeating: "2", count: 40)
        let refs = ["refs/heads/main": head, "refs/tags/v1": tag]
        let main = "\(head)\trefs/heads/main\n"
        let tagged = "\(tag)\trefs/tags/v1\n"
        try GitHub.verifyReferences(refs, in: main + tagged)
        for response in [
            "", main, tagged, main + main + tagged, main + "\(head)\trefs/tags/v1\n",
            main + "\(tag)\trefs/tags/v1^{}\n",
        ] {
            #expect(throws: Failure.self) { try GitHub.verifyReferences(refs, in: response) }
        }
        #expect(throws: Failure.self) { try GitHub.verifyReferences([:], in: main) }
    }

    @Test func verifiedCheckoutNeedsTwoChecksAndUndoRestoresWholeProject() async throws {
        let repo = try await AuditFixture()
        let ctx = context(repo.files)
        let remote: GitHub.RemoteCheck = { audit in
            #expect(audit.requiredRefs["refs/heads/release"] == audit.head)
            #expect(audit.requiredRefs["refs/tags/v1"] != nil)
        }
        let proof = try await VerifiedCheckout.inspect(repo.root, in: ctx, remote: remote)
        let scan = survey([], at: ctx.now)
        let plan = NukePlan(level: .moab, survey: scan, policy: ctx.policy, verified: [proof])
        #expect(
            NukePlan(level: .sweep, survey: scan, policy: ctx.policy, verified: [proof]).findings.count == 1)
        let refused = await plan.apply(
            [proof.id], in: ctx,
            executor: repo.files.executor([
                CheckoutRule(allowed: [repo.root], remote: { _ in throw Failure("Remote changed") })
            ]))
        #expect(refused.entries.isEmpty)
        #expect(refused.skipped.first?.reason.contains("Remote changed") == true)
        let engine = repo.files.executor([CheckoutRule(allowed: [repo.root], remote: remote)])
        let run = await plan.apply([proof.id], in: ctx, executor: engine)
        let receipt = try #require(run.entries.first, "\(run.skipped)")
        #expect(receipt.repository?.owner == "acme")
        #expect(receipt.repository?.branch == "release")
        #expect(receipt.repository?.head == proof.finding.action.arguments.last)
        #expect(!FileManager.default.fileExists(atPath: repo.root.path))
        #expect(await engine.restore([receipt]).isEmpty)
        let restored = try await RepositoryAudit.inspect(repo.root)
        #expect(receipt.repository?.head == restored.head)
    }

    @Test func remoteWaitCannotHideNewIgnoredFiles() async throws {
        let repo = try await AuditFixture()
        let ctx = context(repo.files)
        let proof = try await VerifiedCheckout.inspect(repo.root, in: ctx, remote: { _ in })
        let plan = NukePlan(
            level: .moab, survey: survey([], at: ctx.now), policy: ctx.policy, verified: [proof])
        let file = repo.root.appending(path: "nested/.env.production")
        let engine = repo.files.executor([
            CheckoutRule(
                allowed: [repo.root],
                remote: { _ in
                    try Data("fixture".utf8).write(to: file)
                })
        ])
        let run = await plan.apply([proof.id], in: ctx, executor: engine)
        #expect(run.entries.isEmpty)
        #expect(!run.skipped.isEmpty)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func personalFilesAndWholeProjectsCanNeverBeSweptUpBySelectAll() throws {
        let f = try TidyFixture()
        let cache = try f.finding(f.file("home/cache"), rule: "developer-caches")
        let repo = try f.finding(f.file("home/repo"), rule: VerifiedCheckout.ruleID)
        let music = try f.finding(f.file("home/music"), rule: "personal-media")
        let command = try f.finding(f.file("home/installer"), rule: "installer", action: .init(.command))
        let items = [cache, repo, music, command]
        let request = ReviewRequest(title: "Review", findings: items)
        let review = ReviewCache()
        let all = review.selection(request, measured: nil, chosen: [], query: "", policy: f.policy)
        #expect(all.selectable == [cache.id])
        #expect(all.selected.isEmpty)
        #expect(all.sections.isEmpty && all.hasProjects)
        let some = review.selection(
            request, measured: nil, chosen: [repo.id, cache.id], query: "cache", policy: f.policy)
        #expect(some.hiddenCount == 1)
        #expect(some.repos == [repo])
        #expect(some.selected == [cache, repo])
        var policy = f.policy
        policy.protect(try #require(cache.url))
        let held = review.selection(request, measured: nil, chosen: [cache.id], query: "", policy: policy)
        #expect(held.selected.isEmpty && held.selectable.isEmpty)
    }

    @Test func reviewReusesRowsBetweenCheckboxesAndRebuildsForChangedInputs() throws {
        let f = try TidyFixture()
        let first = try f.finding(f.folder("home/builds"), rule: "developer-outputs")
        let second = try f.finding(f.folder("home/downloads"), rule: "npx-cache")
        let plan = NukePlan(level: .deep, survey: survey([first, second]), policy: f.policy)
        let request = ReviewRequest(title: "Review", findings: [first, second], nuke: plan)
        let review = ReviewCache()
        let empty = review.selection(request, measured: nil, chosen: [], query: "", policy: f.policy)
        #expect(empty.sections.count == 2)
        for i in 0..<100 {
            let item = i.isMultiple(of: 2) ? first : second
            let list = review.selection(request, measured: nil, chosen: [item.id], query: "", policy: f.policy)
            #expect(list.rows === empty.rows)
            #expect(list.selected == [item] && list.bytes == item.bytes)
        }
        var measured = [first, second]
        measured[0].freeable = .unmeasured(first.bytes)
        let both: Set<String> = [first.id, second.id]
        let pending = review.selection(request, measured: measured, chosen: both, query: "", policy: f.policy)
        #expect(pending.hasUnmeasured && pending.rows !== empty.rows)
        var size = Freeable()
        size.apparent = first.bytes
        measured[0].freeable = size
        let filtered = review.selection(
            request, measured: measured, chosen: both, query: "downloads", policy: f.policy)
        #expect(!filtered.hasUnmeasured && filtered.estimate == second.bytes)
        #expect(filtered.hiddenCount == 1 && filtered.selected == measured)
        #expect(filtered.sections.map(\.id) == [second.rule] && filtered.selectable == [second.id])
        var policy = f.policy
        policy.modes[first.rule] = .off
        let restricted = review.selection(
            request, measured: measured, chosen: both, query: "downloads", policy: policy)
        #expect(restricted.hiddenCount == 0 && restricted.selected == [second])
        let next = ReviewRequest(title: "Another review", findings: [first])
        let newList = review.selection(next, measured: nil, chosen: both, query: "", policy: f.policy)
        #expect(newList.selected == [first] && newList.sections.isEmpty)
    }
}
