import Foundation
import Testing

@testable import MUTXCore

struct WorktreeRulesTests {
    /// A home, a shared temporary root, a project folder with one repository and a bare origin, all disposable.
    private final class Fixture: Sendable {
        let root = StorageLocation.physical(URL.temporaryDirectory).appending(
            path: "MUTX-worktrees-\(UUID().uuidString)", directoryHint: .isDirectory)
        var home: URL { root.appending(path: "home", directoryHint: .isDirectory) }
        var shared: URL { root.appending(path: "tmp", directoryHint: .isDirectory) }
        var projects: URL { root.appending(path: "projects", directoryHint: .isDirectory) }
        var main: URL { projects.appending(path: "app", directoryHint: .isDirectory) }
        var common: URL { main.appending(path: ".git", directoryHint: .isDirectory) }
        let repo: Git

        init() async throws {
            for folder in ["home", "tmp", "T", "projects/app", "origin.git"] {
                try FileManager.default.createDirectory(
                    at: root.appending(path: folder), withIntermediateDirectories: true)
            }
            var git = Git(at: root.appending(path: "projects/app"))
            git.extra = ["GIT_ALLOW_PROTOCOL": "file"]
            repo = git
            try await Git(at: root.appending(path: "origin.git")).text("init", "-q", "--bare", "-b", "main")
            try await repo.text("init", "-q", "--template=", "-b", "main")
            try write("one\ntwo\nthree\nfour\nfive\nsix\nseven\n", to: "notes", in: main)
            try await commit(main, "Initial")
            try await repo.text("remote", "add", "origin", root.appending(path: "origin.git").path)
            try await repo.text("push", "-q", "-u", "origin", "main")
            try await repo.text("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func git(_ folder: URL) -> Git {
            var git = Git(at: folder)
            git.extra = ["GIT_ALLOW_PROTOCOL": "file"]
            return git
        }

        func write(_ text: String, to name: String, in folder: URL) throws {
            try Data(text.utf8).write(to: folder.appending(path: name))
        }

        func commit(_ folder: URL, _ message: String) async throws {
            try await git(folder).text("add", "-A")
            try await git(folder).text("commit", "-qm", message)
        }

        /// `git worktree add -b <branch>` at a path relative to the fixture root.
        func worktree(_ path: String, branch: String) async throws -> URL {
            let url = root.appending(path: path, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await repo.text("worktree", "add", "-q", "-b", branch, url.path, "main")
            return url
        }

        func context(
            days: Double = 30, liveness: Liveness? = nil, policy: TidyPolicy = TidyPolicy(),
            projectFolders: [URL]? = nil
        ) -> TidyContext {
            TidyContext(
                home: home, temporary: root.appending(path: "T"), now: Date().addingTimeInterval(days * 86_400),
                liveness: liveness ?? Liveness(holders: [], programs: [], complete: true), policy: policy,
                projectFolders: projectFolders ?? [projects])
        }

        func findings(_ rule: some TidyRule, _ context: TidyContext) async throws -> [TidyFinding] {
            try await rule.findings(in: context)
        }

        func record(_ tree: URL, _ context: TidyContext) async throws -> WorktreeRecord {
            try #require(
                try await WorktreeCensus.survey(context, shared: shared).records.first { $0.path == tree })
        }

        /// A clean worktree whose one commit is already on origin/main.
        func landedWorktree(_ path: String, branch: String) async throws -> URL {
            let tree = try await worktree(path, branch: branch)
            try write("\(branch)\n", to: "landed", in: tree)
            try await commit(tree, "Landed")
            try await repo.text("merge", "-q", "--ff-only", branch)
            try await repo.text("push", "-q", "origin", "main")
            return tree
        }

        var landed: AgentWorktreeRule {
            var rule = AgentWorktreeRule(.landed); rule.shared = shared; return rule
        }
        var abandoned: AgentWorktreeRule {
            var rule = AgentWorktreeRule(.abandoned)
            rule.shared = shared
            return rule
        }
        var dot: AgentWorktreeRule {
            var rule = AgentWorktreeRule(.dot)
            rule.shared = shared
            return rule
        }
        var developer: DeveloperWorktreeRule {
            var rule = DeveloperWorktreeRule()
            rule.shared = shared
            return rule
        }
        var report: WorktreeReportRule { WorktreeReportRule(shared: shared) }
        var prune: PrunableWorktreesRule { PrunableWorktreesRule(shared: shared) }
        var orphans: OrphanWorktreeFoldersRule { OrphanWorktreeFoldersRule(shared: shared) }
        var projectOrphans: ProjectOrphanWorktreesRule { ProjectOrphanWorktreesRule(shared: shared) }
    }

    @Test func aCancelledScanCannotSupplyAnotherCallerWithAPartialCensus() async throws {
        let memo = WorktreeCensus.Memo()
        let first = try await memo.value(for: "project") {
            withUnsafeCurrentTask { $0?.cancel() }
            return WorktreeSurvey(records: [], orphans: [], prunable: [], skipped: 1, repositories: [])
        }
        #expect(first.skipped == 1)
        let retry = try await memo.value(for: "project") {
            WorktreeSurvey(records: [], orphans: [], prunable: [], skipped: 0, repositories: [])
        }
        #expect(retry.skipped == 0)
        let reused = try await memo.value(for: "project") { throw Failure("Expected the complete census.") }
        #expect(reused.skipped == 0)
    }

    @Test func fastForwardedAgentWorktreeLandsAndMainNeverQualifies() async throws {
        let fixture = try await Fixture()
        let tree = try await fixture.worktree("home/.codex/worktrees/task/app", branch: "codex/task")
        try fixture.write("feature\n", to: "feature", in: tree)
        try await fixture.commit(tree, "Feature")
        try await fixture.repo.text("merge", "-q", "--ff-only", "codex/task")
        try await fixture.repo.text("push", "-q", "origin", "main")

        let context = fixture.context()
        let records = try await WorktreeCensus.survey(context, shared: fixture.shared).records
        #expect(records.map(\.path) == [tree])
        let record = try #require(records.first)
        #expect(record.harness == .codex && record.landed && !record.dirty && record.unpushed == 0)
        #expect(record.mainCheckout == fixture.main && record.base == "origin/main" && record.bytes > 0)

        let findings = try await fixture.findings(fixture.landed, context)
        #expect(findings.map(\.path) == [tree.path])
        #expect(
            findings.first?.action
                == TidyAction(.removeWorktree, [fixture.common.path, record.head, record.stamp]))
        #expect(findings.first?.detail.contains("landed in origin/main") == true)
        #expect(findings.first?.detail.contains("created by Codex") == true)
        #expect(try await fixture.findings(fixture.abandoned, context).isEmpty)
        #expect(try await fixture.findings(fixture.report, context).isEmpty)

        let recent = fixture.context(days: 0.5)
        #expect(try await fixture.findings(fixture.landed, recent).isEmpty)
    }

    @Test func squashMergedWorktreeLandsEvenAfterTheDefaultBranchMovesOn() async throws {
        let fixture = try await Fixture()
        let tree = try await fixture.worktree("tmp/agent.Ab12Cd/app", branch: "agent/squash")
        try fixture.write("one\nTWO\nthree\nfour\nfive\nsix\nseven\n", to: "notes", in: tree)
        try await fixture.commit(tree, "Change two")
        try fixture.write("added\n", to: "added", in: tree)
        try await fixture.commit(tree, "Add a file")
        try fixture.write("one\nTWO\nthree\nfour\nfive\nsix\nseven\n", to: "notes", in: fixture.main)
        try fixture.write("added\n", to: "added", in: fixture.main)
        try await fixture.commit(fixture.main, "Squashed")
        try fixture.write("one\nTWO\nthree\nfour\nfive\nsix\nSEVEN\n", to: "notes", in: fixture.main)
        try await fixture.commit(fixture.main, "Later work in the same file")
        try await fixture.repo.text("push", "-q", "origin", "main")
        let objects = try await fixture.repo.text("count-objects", "-v")

        let context = fixture.context()
        let record = try #require(
            try await WorktreeCensus.survey(context, shared: fixture.shared).records.first)
        #expect(record.harness == .tmp && record.landed && record.unpushed == 2)
        #expect(try await fixture.findings(fixture.landed, context).map(\.path) == [tree.path])
        #expect(try await fixture.repo.text("count-objects", "-v") == objects)

        // A further edit on the branch that the default branch lacks means it hasn't landed.
        try fixture.write("one\nTWO\nthree\nFOUR\nfive\nsix\nseven\n", to: "notes", in: tree)
        try await fixture.commit(tree, "More")
        // Its commits stay on agent/squash, so once idle it is abandoned rather than kept.
        let later = fixture.context(days: 31)
        #expect(try await fixture.findings(fixture.landed, later).isEmpty)
        #expect(try await fixture.findings(fixture.report, later).isEmpty)
        let abandoned = try await fixture.findings(fixture.abandoned, later)
        #expect(abandoned.map(\.path) == [tree.path])
        #expect(abandoned.first?.detail.contains("3 unpushed commits stay on agent/squash") == true)
    }

    @Test func uniqueDirtyAndLockedWorktreesAreKeptAndReported() async throws {
        let fixture = try await Fixture()
        let unique = try await fixture.worktree("home/.cursor/worktrees/app/one", branch: "cursor/one")
        try fixture.write("work\n", to: "work", in: unique)
        try await fixture.commit(unique, "Unique work")
        let dirty = try await fixture.worktree("home/.t3/worktrees/app/two", branch: "t3/two")
        try fixture.write("draft\n", to: "draft", in: dirty)
        let locked = try await fixture.worktree("home/.codex/worktrees/three/app", branch: "codex/three")
        try await fixture.repo.text("worktree", "lock", "--reason", "agent running", locked.path)
        let human = try await fixture.worktree("projects/app-review", branch: "review")

        let context = fixture.context()
        let records = try await WorktreeCensus.survey(context, shared: fixture.shared).records
        #expect(Set(records.map(\.path)) == [unique, dirty, locked, human])
        #expect(records.first { $0.path == human }?.harness == .human)
        #expect(records.first { $0.path == dirty }?.dirty == true)
        #expect(records.first { $0.path == locked }?.lockReason == "agent running")

        #expect(try await fixture.findings(fixture.landed, context).isEmpty)
        // Unpushed commits on a branch stay in the repository, so they don't keep the checkout.
        let abandoned = try await fixture.findings(fixture.abandoned, context)
        #expect(abandoned.map(\.path) == [unique.path])
        #expect(abandoned.first?.detail.contains("1 unpushed commit stays on cursor/one") == true)
        let report = try await fixture.findings(fixture.report, context)
        #expect(Set(report.compactMap(\.path)) == [dirty.path, locked.path, human.path])
        #expect(report.first { $0.path == human.path }?.action.arguments == ["unattributed"])
        #expect(report.allSatisfy { $0.action.kind == .report })
        #expect(report.first { $0.path == locked.path }?.detail.contains("Locked (agent running)") == true)
        #expect(report.first { $0.path == locked.path }?.action.arguments == ["locked"])
        #expect(report.first { $0.path == dirty.path }?.detail.hasPrefix("Kept: 1 uncommitted file.") == true)
        await #expect(throws: Failure.self) { try await fixture.report.revalidate(report[0], in: context) }
    }

    @Test func dotOwnershipNeedsALinkedSiblingAndBothNamesInAChosenFolder() async throws {
        let fixture = try await Fixture()
        let dot = try await fixture.worktree(
            "projects/studio-dot-ui-gate", branch: "developer/dot-browser-checks")
        let folderOnly = try await fixture.worktree("projects/app-dot-paint", branch: "feature/paint")
        let branchOnly = try await fixture.worktree("projects/app-layout", branch: "developer/dot-layout")
        let otherParent = try await fixture.worktree(
            "projects/nested/app-dot-other", branch: "developer/dot-other")
        let detached = fixture.projects.appending(path: "app-dot-detached", directoryHint: .isDirectory)
        try await fixture.repo.text("worktree", "add", "-q", "--detach", detached.path, "main")
        let context = fixture.context()
        let records = try await WorktreeCensus.survey(context, shared: fixture.shared).records
        #expect(records.filter { $0.harness == .dot }.map(\.path) == [dot])
        let ambiguous: Set = [folderOnly.path, branchOnly.path, otherParent.path, detached.path]
        #expect(Set(records.filter { $0.harness == .human }.map(\.path.path)) == ambiguous)
        let kept = try await fixture.findings(fixture.report, context)
        #expect(Set(kept.compactMap(\.path)) == ambiguous)
        #expect(kept.allSatisfy { $0.owner == nil && $0.action == TidyAction(.report, ["unattributed"]) })
        #expect(kept.first { $0.path == detached.path }?.detail.contains("Detached HEAD") == true)
        #expect(fixture.dot.territory(in: context).map(\.path) == [dot.path])
        #expect(try await fixture.findings(fixture.landed, context).isEmpty)
        #expect(try await fixture.findings(fixture.abandoned, context).isEmpty)
        let proposed = try await fixture.findings(fixture.dot, context)
        #expect(proposed.map(\.path) == [dot.path])
        let finding = try #require(proposed.first)
        #expect(finding.owner == "Dot" && finding.action.kind == .removeWorktree)
        try await fixture.dot.revalidate(finding, in: context)
        let narrower = fixture.context(projectFolders: [fixture.main])
        #expect(try await fixture.findings(fixture.dot, narrower).isEmpty)
        #expect(try await fixture.findings(fixture.report, narrower).isEmpty)
        await #expect(throws: Failure.self) { try await fixture.dot.revalidate(finding, in: narrower) }
        try await fixture.git(dot).text("branch", "-m", "human/review")
        await #expect(throws: Failure.self) { try await fixture.dot.revalidate(finding, in: context) }
        #expect(try await fixture.findings(fixture.dot, fixture.context()).isEmpty)
    }

    @Test func onlyMOABOffersDeepLinkedCheckoutsAndKeepsLocalAndDetachedCommits() async throws {
        let fixture = try await Fixture()
        let branch = "design/experiment"
        let attached = try await fixture.worktree("projects/team/mobile/archive/ux/Version A", branch: branch)
        try fixture.write("local edit", to: "notes", in: attached)
        try await fixture.commit(attached, "Local changes")
        let first = try await fixture.git(attached).text("rev-parse", "HEAD")
        let detached = fixture.projects.appending(path: "team/mobile/archive/ux/Version B")
        try await fixture.repo.text("worktree", "add", "-q", "--detach", detached.path, "main")
        try fixture.write("detached edit", to: "notes", in: detached)
        try await fixture.commit(detached, "Detached changes")
        let second = try await fixture.git(detached).text("rev-parse", "HEAD")
        let context = fixture.context(days: 0.1)
        let rule = fixture.developer
        #expect(TidyEngine.rule(rule.id) == nil && rule.defaultMode == .review)
        #expect(rule.safety == .irreplaceable && rule.defaultHours == 1)
        let regular = await TidyEngine.survey(
            context, rules: [fixture.landed, fixture.abandoned, fixture.dot, fixture.report])
        #expect(regular.candidates.isEmpty)
        #expect(Set(regular.findings.compactMap(\.path)) == [attached.path, detached.path])
        let survey = await TidyEngine.survey(context, rules: [rule])
        #expect(Set(survey.candidates.compactMap(\.path)) == [attached.path, detached.path])
        #expect(survey.candidates.allSatisfy { $0.owner == nil && WorktreeState.planned($0) != nil })
        let preview = NukePlan(level: .moab, survey: survey, policy: context.policy)
        #expect(preview.findings.count == 2)
        #expect(NukePlan(level: .deep, survey: survey, policy: context.policy).findings.isEmpty)
        let disposable = try TidyFixture()
        var executor = disposable.executor([rule])
        executor.clock = { context.now }
        let run = await preview.apply(Set(preview.findings.map(\.id)), in: context, executor: executor)
        #expect(run.skipped.isEmpty && run.entries.count == 2)
        let linked = try #require(run.entries.first { $0.original == attached.path })
        let pinned = try #require(run.entries.first { $0.original == detached.path })
        #expect(linked.worktree?.head == first && linked.worktree?.branch == branch)
        #expect(pinned.worktree?.head == second && pinned.worktree?.branch == nil)
        #expect(try await fixture.repo.text("rev-parse", branch) == first)
        #expect(try await fixture.repo.text("rev-parse", "refs/mutx/" + pinned.id) == second)
        #expect(FileManager.default.fileExists(atPath: fixture.main.appending(path: "notes").path))
        #expect(await executor.restore(run.entries).isEmpty)
        #expect(await executor.journal.redoable([linked.id]) == false)
        let redo = await executor.redo([linked, pinned], context: context)
        #expect(redo.entries.isEmpty && redo.skipped.count == 2)
        #expect(try await fixture.git(attached).text("rev-parse", "HEAD") == first)
        #expect(try await fixture.git(detached).text("rev-parse", "HEAD") == second)
    }

    @Test func developerWorktreesReportSkippedRepositoriesWithoutMakingThemSelectable() async throws {
        let fixture = try await Fixture()
        let valid = try await fixture.worktree("projects/Review", branch: "review")
        for name in ["unfinished", "broken"] {
            try FileManager.default.createDirectory(
                at: fixture.projects.appending(path: name + "/.git"), withIntermediateDirectories: true)
        }
        let context = fixture.context()
        let rule = fixture.developer
        let findings = try await fixture.findings(rule, context)
        #expect(findings.filter(\.actionable).compactMap(\.path) == [valid.path])
        let warnings = findings.filter { !$0.actionable }
        #expect(warnings.count == 1)
        let warning = try #require(warnings.first)
        #expect(warning.rule == rule.id && warning.path == nil && warning.action.kind == .report)
        #expect(warning.detail == "MUTX couldn’t inspect 2 checkouts or repositories.")
        #expect(!NukeLevel.moab.accepts(warning, rule: rule, policy: context.policy))
        let normal = try await fixture.findings(fixture.report, context).filter { $0.path == nil }
        #expect(normal.map(\.detail) == warnings.map(\.detail))
    }

    @Test func developerWorktreeRequiresFullEvidenceAndCurrentScope() async throws {
        let fixture = try await Fixture()
        try fixture.write("proof/\n", to: ".gitignore", in: fixture.main)
        try await fixture.commit(fixture.main, "Ignore proof")
        let candidate = try await fixture.worktree("projects/Review", branch: "review")
        let dirty = try await fixture.worktree("projects/dirty", branch: "dirty")
        try fixture.write("work", to: "notes", in: dirty)
        let proof = try await fixture.worktree("projects/evidence", branch: "proof")
        let folder = proof.appending(path: "proof")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try fixture.write("evidence", to: "recording", in: folder)
        let busy = try await fixture.worktree("projects/live", branch: "busy")
        let locked = try await fixture.worktree("projects/locked", branch: "locked")
        try await fixture.repo.text("worktree", "lock", locked.path)
        let protected = try await fixture.worktree("projects/keep", branch: "keep")
        let held = try await fixture.worktree("projects/local-notes", branch: "private")
        let admin = try #require(TidyExecutor.admin(of: held, common: fixture.common))
        try Data().write(to: admin.appending(path: "logs/.mutx-keep"))
        _ = try await fixture.worktree("projects-other/outside", branch: "outside")
        _ = try await fixture.worktree("tmp/temporary", branch: "temporary")
        var policy = TidyPolicy()
        policy.protect(protected)
        policy.modes[fixture.developer.id] = .automatic
        #expect(policy.unattendedMode(for: fixture.developer) == .review)
        let live = Liveness(
            holders: [.init(pid: 40, name: "IDE", path: busy.appending(path: "notes").path)],
            programs: [], complete: true)
        let context = fixture.context(
            days: 0.1, liveness: live, policy: policy, projectFolders: [fixture.projects, fixture.shared])
        let rule = fixture.developer
        let findings = try await fixture.findings(rule, context)
        #expect(findings.compactMap(\.path) == [candidate.path])
        let item = try #require(findings.first)
        try await rule.revalidate(item, in: context)
        let narrow = fixture.context(projectFolders: [fixture.main])
        await #expect(throws: Failure.self) { try await rule.revalidate(item, in: narrow) }
        let recent = fixture.context(days: 0.01)
        #expect(try await fixture.findings(rule, recent).isEmpty)
        policy.hours[rule.id] = 24
        #expect(try await fixture.findings(rule, fixture.context(days: 0.1, policy: policy)).isEmpty)
        try fixture.write("new work", to: "notes", in: candidate)
        await #expect(throws: Failure.self) { try await rule.revalidate(item, in: context) }
    }

    @Test func recentDotCheckoutIsInspectableAndOnlyAReviewedPlanCanRemoveIt() async throws {
        let fixture = try await Fixture()
        try fixture.write(".context\nnode_modules\n", to: ".gitignore", in: fixture.main)
        try await fixture.commit(fixture.main, "Ignore shared folders")
        let tree = try await fixture.worktree("projects/app-dot-links", branch: "developer/dot-links")
        for name in [".context", "node_modules"] {
            let source = fixture.main.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try fixture.write("keep", to: "original", in: source)
            try FileManager.default.createSymbolicLink(
                at: tree.appending(path: name), withDestinationURL: source)
        }
        let rules: [any TidyRule] = [fixture.dot, fixture.landed, fixture.abandoned, fixture.report]
        let recent = await TidyEngine.survey(fixture.context(days: 0.25), rules: rules)
        #expect(recent.findings.map(\.action) == [TidyAction(.report, ["recent"])])
        #expect(recent.findings.first?.owner == "Dot")
        #expect(recent.findings.first?.detail.contains("24 hours") == true)
        var policy = TidyPolicy()
        policy.automatic = true
        for rule in rules { policy.modes[rule.id] = .automatic }
        #expect(policy.unattendedMode(for: fixture.dot) == .review)
        let context = fixture.context(days: 2, policy: policy)
        let survey = await TidyEngine.survey(context, rules: rules)
        #expect(survey.findings.map(\.rule) == ["dot-worktrees"])
        let finding = try #require(survey.findings.first)
        #expect(WorktreeState.planned(finding) != nil)
        let plan = TidyPlan(findings: [finding], created: context.now)
        let disposable = try TidyFixture()
        var executor = disposable.executor(rules)
        executor.clock = { context.now }
        let refused = await executor.apply(plan, trigger: .cli, context: context)
        #expect(refused.entries.isEmpty && refused.skipped.first?.reason.contains("review") == true)
        #expect(FileManager.default.fileExists(atPath: tree.path))
        let approved = await executor.apply(plan, trigger: .manual, context: context)
        #expect(approved.entries.map(\.original) == [tree.path])
        #expect(approved.skipped.isEmpty)
        let entry = try #require(approved.entries.first)
        let revision = try await fixture.repo.text("rev-parse", "developer/dot-links")
        #expect(
            entry.worktree
                == TidyEntry.Worktree(
                    common: fixture.common.path, head: revision, branch: "developer/dot-links"))
        let journal = TidyJournal(directory: disposable.support)
        // The journal records whole seconds. A refusal and an approval can have the same timestamp.
        let runs = await journal.runs()
        let recorded = try #require(runs.first { $0.id == approved.id })
        #expect(recorded.entries.map(\.id) == [entry.id])
        #expect(recorded.entries.first?.worktree == entry.worktree)
        #expect(runs.first { $0.id == refused.id }?.entries.isEmpty == true)
        #expect(await journal.undoable([entry]) == [entry.id])
        #expect(!FileManager.default.fileExists(atPath: tree.path))
        for name in [".context", "node_modules"] {
            #expect(try Data(contentsOf: fixture.main.appending(path: "\(name)/original")) == Data("keep".utf8))
        }
        let main = try await fixture.repo.text("rev-parse", "main")
        #expect(try await fixture.repo.text("rev-parse", "developer/dot-links") == main)
        let admin = try #require(
            try FileManager.default.contentsOfDirectory(
                at: disposable.trash, includingPropertiesForKeys: nil
            ).first { $0.path != entry.trashed })
        try FileManager.default.moveItem(at: admin, to: disposable.trash.appending(path: "moved-admin"))
        #expect(await journal.undoable([entry]).isEmpty)
    }

    @Test func dotWorktreesKeepTheirGitLivenessProtectionAndAgeChecks() async throws {
        let fixture = try await Fixture()
        let dirty = try await fixture.worktree("projects/app-dot-dirty", branch: "dev/dot-dirty")
        try fixture.write("edit\n", to: "notes", in: dirty)
        let locked = try await fixture.worktree("projects/app-dot-locked", branch: "dev/dot-locked")
        try await fixture.repo.text("worktree", "lock", locked.path)
        let live = try await fixture.worktree("projects/app-dot-live", branch: "dev/dot-live")
        let protected = try await fixture.worktree("projects/app-dot-keep", branch: "dev/dot-keep")
        let unmerged = try await fixture.worktree("projects/app-dot-progress", branch: "dev/dot-progress")
        try fixture.write("work", to: "notes", in: unmerged)
        try await fixture.commit(unmerged, "Unmerged work")
        var policy = TidyPolicy()
        policy.protect(protected)
        let holder = Liveness.Holder(pid: 57, name: "Dot", path: live.appending(path: "notes").path)
        let busy = Liveness(holders: [holder], programs: ["Dot"], complete: true)
        let context = fixture.context(days: 2, liveness: busy, policy: policy)
        #expect(try await fixture.findings(fixture.dot, context).isEmpty)
        let reports = try await fixture.findings(fixture.report, context)
        let reasons = Dictionary(uniqueKeysWithValues: reports.map { ($0.path, $0.action.arguments) })
        #expect(reasons[dirty.path] == ["dirty"])
        #expect(reasons[locked.path] == ["locked"])
        #expect(reasons[live.path] == ["in-use"])
        #expect(reasons[protected.path] == ["protected"])
        #expect(reasons[unmerged.path] == ["recent"])
        let later = fixture.context(days: 8, liveness: busy, policy: policy)
        let review = try await fixture.findings(fixture.dot, later)
        #expect(review.map(\.path) == [unmerged.path])
        #expect(review.first?.detail.contains("1 unpushed commit stays on dev/dot-progress") == true)
        #expect(try await fixture.findings(fixture.abandoned, later).isEmpty)
        let unknown = Liveness(holders: [], programs: [], complete: false)
        #expect(try await fixture.findings(fixture.dot, fixture.context(liveness: unknown)).isEmpty)
        policy.hours[fixture.abandoned.id] = 240
        #expect(
            try await fixture.findings(fixture.dot, fixture.context(days: 8, liveness: busy, policy: policy))
                .isEmpty)
        policy.modes[fixture.dot.id] = .off
        let off = fixture.context(liveness: busy, policy: policy)
        let disabled = try await fixture.findings(fixture.report, off)
        #expect(disabled.first { $0.path == unmerged.path }?.action.arguments == ["rule-off"])
    }

    @Test func worktreesInTemporaryFoldersAreAbandonedAfterTwoDays() async throws {
        let fixture = try await Fixture()
        let tree = try await fixture.worktree("tmp/agent.Xy34Zw/app", branch: "agent/temp")
        try fixture.write("temp\n", to: "temp", in: tree)
        try await fixture.commit(tree, "Temporary work")
        #expect(try await fixture.findings(fixture.abandoned, fixture.context(days: 1.5)).isEmpty)
        let findings = try await fixture.findings(fixture.abandoned, fixture.context(days: 2.5))
        #expect(findings.map(\.path) == [tree.path])
        #expect(findings.first?.detail.contains("1 unpushed commit stays on agent/temp") == true)
    }

    @Test func pushedButUnmergedWorktreeIsAbandonedAfterAWeek() async throws {
        let fixture = try await Fixture()
        let tree = try await fixture.worktree("home/.claude/worktrees/idea", branch: "claude/idea")
        try fixture.write("idea\n", to: "idea", in: tree)
        try await fixture.commit(tree, "Idea")
        try await fixture.git(tree).text("push", "-q", "-u", "origin", "claude/idea")

        #expect(try await fixture.findings(fixture.abandoned, fixture.context(days: 5)).isEmpty)
        let context = fixture.context(days: 8)
        let findings = try await fixture.findings(fixture.abandoned, context)
        #expect(findings.map(\.path) == [tree.path])
        #expect(findings.first?.owner == "Claude Code")
        #expect(try await fixture.findings(fixture.landed, context).isEmpty)
    }

    @Test func missingWorktreeFolderBecomesOnePruneFinding() async throws {
        let fixture = try await Fixture()
        let gone = try await fixture.worktree("tmp/gone.Xy12/app", branch: "gone")
        let kept = try await fixture.worktree("tmp/kept.Xy12/app", branch: "kept")
        try await fixture.repo.text("worktree", "lock", kept.path)
        try FileManager.default.removeItem(at: gone)
        try FileManager.default.removeItem(at: kept)

        let context = fixture.context()
        let findings = try await fixture.findings(fixture.prune, context)
        #expect(findings.count == 1)
        let finding = try #require(findings.first)
        #expect(finding.action == TidyAction(.pruneWorktrees, [fixture.common.path, "app"]))
        #expect(finding.path == fixture.common.appending(path: "worktrees").path)
        #expect(finding.bytes == 0 && finding.title.hasPrefix("1 missing worktree"))
        #expect(fixture.prune.defaultMode == .automatic)
        try await fixture.prune.revalidate(finding, in: context)
        try await WorktreeCensus.verifyPrune(fixture.common, expected: ["app"], hours: 0)
        let files = try TidyFixture()
        var executor = files.executor([fixture.prune])
        executor.clock = { context.now }
        let run = await executor.apply(
            TidyPlan(findings: [finding], created: context.now), trigger: .manual, context: context)
        #expect(run.entries.count == 1 && run.skipped.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.common.appending(path: "worktrees/app").path))
        #expect(
            FileManager.default.fileExists(atPath: fixture.common.appending(path: "worktrees/app1/locked").path)
        )
        await #expect(throws: (any Error).self) { try await fixture.prune.revalidate(finding, in: context) }
    }

    @Test func pruneProtectsNestedGitRecordsAddedAfterReview() async throws {
        let fixture = try await Fixture()
        let gone = try await fixture.worktree("tmp/gone/app", branch: "gone")
        let admin = try #require(TidyExecutor.admin(of: gone, common: fixture.common))
        try FileManager.default.removeItem(at: gone)
        let context = fixture.context()
        let finding = try #require(try await fixture.findings(fixture.prune, context).first)
        let marker = admin.appending(path: "logs/.mutx-keep")
        try Data().write(to: marker)
        let files = try TidyFixture()
        var executor = files.executor([fixture.prune])
        executor.clock = { context.now }
        let run = await executor.apply(
            TidyPlan(findings: [finding], created: context.now), trigger: .manual, context: context)
        #expect(run.entries.isEmpty && run.skipped.first?.reason.contains("protected") == true)
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func worktreeAdminStaysPutIfProtectedDuringTheMoveAndDuringRedo() async throws {
        let fixture = try await Fixture()
        let tree = try await fixture.worktree("projects/app-dot-keep", branch: "dev/dot-keep")
        let admin = try #require(TidyExecutor.admin(of: tree, common: fixture.common))
        let context = fixture.context()
        let survey = await TidyEngine.survey(context, rules: [fixture.dot])
        let finding = try #require(survey.candidates.first)
        let marker = admin.appending(path: "logs/.mutx-keep")
        let files = try TidyFixture()
        var executor = files.executor([fixture.dot])
        executor.clock = { context.now }
        let move = executor.trash
        executor.trash = { url in
            let target = try move(url)
            if url.path == tree.path { try Data().write(to: marker) }
            return target
        }
        let run = await executor.apply(
            TidyPlan(findings: [finding], created: context.now), trigger: .manual, context: context)
        let entry = try #require(run.entries.first)
        #expect(FileManager.default.fileExists(atPath: marker.path))
        #expect(await executor.restore([entry]).isEmpty)
        let protected = await executor.redo([entry], context: context)
        #expect(protected.entries.isEmpty && protected.skipped.first?.reason.contains("protected") == true)
        try FileManager.default.removeItem(at: marker)
        try await fixture.git(tree).text("commit", "-qm", "New local work", "--allow-empty")
        let changed = await executor.redo([entry], context: context)
        #expect(changed.entries.isEmpty && changed.skipped.first?.reason.contains("commit changed") == true)
        #expect(FileManager.default.fileExists(atPath: tree.path))
    }

    @Test func unreachableRegistrationBlocksTheWholePruneEvenAfterReview() async throws {
        let fixture = try await Fixture()
        let external = try await fixture.worktree("tmp/external/app", branch: "external")
        let gone = try await fixture.worktree("tmp/gone/app", branch: "gone")
        try FileManager.default.removeItem(at: gone)
        let context = fixture.context()
        let finding = try #require(try await fixture.findings(fixture.prune, context).first)
        #expect(finding.action.arguments == [fixture.common.path, "app1"])
        try await fixture.prune.revalidate(finding, in: context)
        // Point one entry at a volume that isn't mounted, as if its drive were unplugged.
        let link = fixture.common.appending(path: "worktrees/app/gitdir")
        let destination = Data("/Volumes/MUTX-absent-\(UUID().uuidString)/app/.git\n".utf8)
        try destination.write(to: link)
        try FileManager.default.removeItem(at: external)
        #expect(try await fixture.findings(fixture.prune, fixture.context()).isEmpty)
        await #expect(throws: Failure.self) { try await fixture.prune.revalidate(finding, in: context) }
        await #expect(throws: Failure.self) {
            try await WorktreeCensus.verifyPrune(fixture.common, expected: ["app1"], hours: 0)
        }
        let files = try TidyFixture()
        var executor = files.executor([fixture.prune])
        executor.clock = { context.now }
        let run = await executor.apply(
            TidyPlan(findings: [finding], created: context.now), trigger: .manual, context: context)
        #expect(run.entries.isEmpty && run.skipped.count == 1)
        #expect(try Data(contentsOf: link) == destination)
        #expect(
            FileManager.default.fileExists(atPath: fixture.common.appending(path: "worktrees/app1/index").path))
    }

    @Test func pruneRefusesWhenTheMissingSetGrows() async throws {
        let fixture = try await Fixture()
        let gone = try await fixture.worktree("tmp/gone/app", branch: "gone")
        let later = try await fixture.worktree("tmp/later/app", branch: "later")
        try FileManager.default.removeItem(at: gone)
        let context = fixture.context()
        let finding = try #require(try await fixture.findings(fixture.prune, context).first)
        try await fixture.prune.revalidate(finding, in: context)
        try FileManager.default.removeItem(at: later)
        await #expect(throws: Failure.self) { try await fixture.prune.revalidate(finding, in: context) }
        await #expect(throws: Failure.self) {
            try await WorktreeCensus.verifyPrune(fixture.common, expected: ["app"], hours: 0)
        }
    }

    @Test func missingDetachedWorktreeNeedsADurableReferenceBeforePruning() async throws {
        let fixture = try await Fixture()
        let tree = fixture.shared.appending(path: "detached")
        try await fixture.repo.text("worktree", "add", "-q", "--detach", tree.path, "main")
        try await fixture.git(tree).text("commit", "-qm", "Only here", "--allow-empty")
        let head = try await fixture.git(tree).text("rev-parse", "HEAD")
        let admin = try #require(TidyExecutor.admin(of: tree, common: fixture.common))
        try FileManager.default.removeItem(at: tree)
        #expect(try await fixture.findings(fixture.prune, fixture.context()).isEmpty)
        await #expect(throws: Failure.self) {
            try await WorktreeCensus.verifyPrune(fixture.common, expected: ["detached"], hours: 0)
        }
        #expect(try String(contentsOf: admin.appending(path: "HEAD"), encoding: .utf8) == head + "\n")
        try await fixture.repo.text("update-ref", "refs/mutx/recovery", head)
        let context = fixture.context()
        let finding = try #require(try await fixture.findings(fixture.prune, context).first)
        try await fixture.prune.revalidate(finding, in: context)
        try await WorktreeCensus.verifyPrune(fixture.common, expected: ["detached"], hours: 0)
        try await fixture.repo.text("update-ref", "-d", "refs/mutx/recovery")
        await #expect(throws: Failure.self) { try await fixture.prune.revalidate(finding, in: context) }
    }

    @Test func missingWorktreeWithStagedWorkBlocksPruningOtherRegistrations() async throws {
        let fixture = try await Fixture()
        let staged = try await fixture.worktree("tmp/staged", branch: "staged")
        let clean = try await fixture.worktree("tmp/clean", branch: "clean")
        try fixture.write("only in the index", to: "notes", in: staged)
        try await fixture.git(staged).text("add", "notes")
        let index = fixture.common.appending(path: "worktrees/staged/index")
        let before = try Data(contentsOf: index)
        for tree in [staged, clean] { try FileManager.default.removeItem(at: tree) }
        #expect(try await fixture.findings(fixture.prune, fixture.context()).isEmpty)
        await #expect(throws: Failure.self) {
            try await WorktreeCensus.verifyPrune(fixture.common, expected: ["clean"], hours: 0)
        }
        #expect(try Data(contentsOf: index) == before)
    }

    @Test func pruneKeepsPausedOperationsAndUnrecognizedRegistrations() async throws {
        let fixture = try await Fixture()
        let tree = try await fixture.worktree("tmp/gone", branch: "gone")
        let admin = try #require(TidyExecutor.admin(of: tree, common: fixture.common))
        try FileManager.default.removeItem(at: tree)
        let context = fixture.context()
        let finding = try #require(try await fixture.findings(fixture.prune, context).first)
        for extra in [
            admin.appending(path: "rebase-apply"), admin.deletingLastPathComponent().appending(path: "unknown"),
        ] {
            try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: false)
            #expect(try await fixture.findings(fixture.prune, fixture.context()).isEmpty)
            await #expect(throws: Failure.self) {
                try await WorktreeCensus.verifyPrune(fixture.common, expected: ["gone"], hours: 0)
            }
            #expect(FileManager.default.fileExists(atPath: extra.path))
            try FileManager.default.removeItem(at: extra)
        }
        #expect(finding.action.arguments == [fixture.common.path, "gone"])
    }

    @Test func ignoredFilesGitWouldDeleteKeepTheWorktree() async throws {
        let fixture = try await Fixture()
        try fixture.write(".claude/\n.env\nnode_modules/\n.build/\n", to: ".gitignore", in: fixture.main)
        try fixture.write("{}", to: "package.json", in: fixture.main)
        try fixture.write("{}", to: "package-lock.json", in: fixture.main)
        try fixture.write("package", to: "Package.swift", in: fixture.main)
        try await fixture.commit(fixture.main, "Ignore")
        try await fixture.repo.text("push", "-q", "origin", "main")
        let tree = try await fixture.worktree("home/.codex/worktrees/outer/app", branch: "codex/outer")
        let package = tree.appending(path: "node_modules/left-pad", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try fixture.write("module.exports = 1\n", to: "index.js", in: package)
        try fixture.write("{}", to: "package.json", in: package)
        try fixture.write("{}", to: "node_modules/.package-lock.json", in: tree)
        try swiftBuild(at: tree.appending(path: ".build"))

        let context = fixture.context()
        #expect(Set(try await fixture.record(tree, context).rebuildable) == [".build/", "node_modules/"])
        #expect(try await fixture.findings(fixture.landed, context).map(\.path) == [tree.path])

        // A nested Claude worktree inside an ignored folder: `git status` in the outer tree is empty.
        let inner = tree.appending(path: ".claude/worktrees/inner", directoryHint: .isDirectory)
        try await fixture.repo.text("worktree", "add", "-q", "-b", "claude/inner", inner.path, "main")
        try fixture.write("wip\n", to: "wip.txt", in: inner)
        #expect(try await fixture.git(tree).text("status", "--porcelain").isEmpty)
        let nested = fixture.context(days: 31)
        let record = try #require(
            try await WorktreeCensus.survey(nested, shared: fixture.shared).records.first { $0.path == tree })
        #expect(!record.dirty && record.precious == [".claude/"])
        #expect(try await fixture.findings(fixture.landed, nested).isEmpty)
        let report = try await fixture.findings(fixture.report, nested)
        #expect(report.first { $0.path == tree.path }?.detail.contains("Ignored files: .claude/") == true)
        #expect(
            report.first { $0.path == tree.path }?.action.arguments == [
                "precious-ignored", "nested-repository",
            ])

        try FileManager.default.removeItem(at: inner)
        try await fixture.repo.text("worktree", "prune")
        try fixture.write("TOKEN=secret\n", to: ".env", in: tree)
        let secret = fixture.context(days: 32)
        #expect(try await fixture.findings(fixture.landed, secret).isEmpty)

        // A nested Git marker is never a rebuild receipt, even at a conventional SwiftPM path.
        try FileManager.default.removeItem(at: tree.appending(path: ".env"))
        try fixture.write("gitdir: /elsewhere\n", to: ".git", in: package)
        let clone = tree.appending(path: ".build/checkouts/dependency/.git", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: clone, withIntermediateDirectories: true)
        #expect(
            IgnoredFiles.precious(["node_modules/", ".build/"], in: tree, deadline: .distantFuture)
                == ["node_modules/", ".build/"])
    }

    /// Agents link a worktree's `.context` to the main checkout's. Removal deletes only links, never their targets.
    @Test func ignoredEntriesHoldingOnlyLinksLoseNothing() throws {
        let tree = try TestScratch.folder()
        defer { TestScratch.remove(tree) }
        let target = tree.appending(path: "target", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("notes\n".utf8).write(to: target.appending(path: "notes.md"))
        let manager = FileManager.default
        try manager.createSymbolicLink(at: tree.appending(path: ".context"), withDestinationURL: target)
        try manager.createDirectory(
            at: tree.appending(path: "shared/inner", directoryHint: .isDirectory),
            withIntermediateDirectories: true)
        try manager.createSymbolicLink(
            at: tree.appending(path: "shared/inner/link"), withDestinationURL: target)
        try manager.createSymbolicLink(
            at: tree.appending(path: "shared/dangling"), withDestinationURL: tree.appending(path: "gone"))
        try manager.createDirectory(at: tree.appending(path: "mixed"), withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: tree.appending(path: "mixed/link"), withDestinationURL: target)
        try Data("draft\n".utf8).write(to: tree.appending(path: "mixed/draft.md"))

        let (precious, rebuildable) = IgnoredFiles.classify(
            [".context", "shared/", "mixed/"], in: tree, deadline: .distantFuture)
        #expect(precious == ["mixed/"])
        #expect(rebuildable == [".context", "shared/"])
        #expect(IgnoredFiles.onlyLinks(tree.appending(path: "target"), deadline: .distantFuture) == false)
    }

    @Test func liveOrUncheckedWorktreesAreKept() async throws {
        let fixture = try await Fixture()
        let tree = try await fixture.worktree("home/.codex/worktrees/live/app", branch: "codex/live")
        let holder = Liveness.Holder(pid: 42, name: "codex", path: tree.appending(path: "src").path)
        let live = fixture.context(liveness: Liveness(holders: [holder], programs: ["codex"], complete: true))
        #expect(try await fixture.findings(fixture.landed, live).isEmpty)
        let unchecked = fixture.context(liveness: Liveness(holders: [], programs: [], complete: false))
        #expect(try await fixture.findings(fixture.landed, unchecked).isEmpty)
        let report = try await fixture.findings(fixture.report, live)
        #expect(report.first?.detail == "Kept: In use by codex (42). Created by Codex.")
        #expect(try await fixture.findings(fixture.landed, fixture.context()).map(\.path) == [tree.path])
    }

    @Test func revalidateRefusesAfterANewCommitInASubfolder() async throws {
        let fixture = try await Fixture()
        let src = fixture.main.appending(path: "src", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try fixture.write("one\n", to: "file", in: src)
        try await fixture.commit(fixture.main, "Source")
        try await fixture.repo.text("push", "-q", "origin", "main")
        let tree = try await fixture.worktree("home/.codex/worktrees/again/app", branch: "codex/again")
        let context = fixture.context()
        let finding = try #require(try await fixture.findings(fixture.landed, context).first)
        try await fixture.landed.revalidate(finding, in: context)

        let root = try Fingerprint.of(tree)
        try fixture.write("two\n", to: "file", in: tree.appending(path: "src"))
        try await fixture.commit(tree, "Late work")
        #expect(try Fingerprint.of(tree) == root)
        await #expect(throws: Failure.self) { try await fixture.landed.revalidate(finding, in: context) }
    }

    @Test func detachedWorktreeAndDanglingOriginHeadStillLand() async throws {
        let fixture = try await Fixture()
        try await fixture.repo.text("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/gone")
        let tree = fixture.root.appending(path: "home/.t3/worktrees/app/detached", directoryHint: .isDirectory)
        try await fixture.repo.text("worktree", "add", "-q", "--detach", tree.path, "main")

        let context = fixture.context()
        let record = try #require(
            try await WorktreeCensus.survey(context, shared: fixture.shared).records.first)
        #expect(record.branch == nil && record.name == record.head.shortHash && record.harness == .t3)
        #expect(record.base == "origin/main" && record.landed)
        #expect(try await fixture.findings(fixture.landed, context).map(\.path) == [tree.path])
    }

    @Test func harnessAndSyncClassificationIgnoresCase() {
        let home = URL(filePath: "/Users/someone", directoryHint: .isDirectory)
        let temporaries = [URL(filePath: "/private/tmp", directoryHint: .isDirectory)]
        func harness(_ path: String) -> WorktreeRecord.Harness {
            WorktreeCensus.harness(of: URL(filePath: path), home: home, temporaries: temporaries)
        }
        #expect(harness("/Users/someone/Documents/Codex.nosync/2026-12-01/app") == .codex)
        #expect(harness("/users/someone/.CODEX/worktrees/1/app") == .codex)
        #expect(harness("/Users/someone/Code/app/.claude/worktrees/task") == .claude)
        #expect(harness("/private/tmp/agent.x/app") == .tmp)
        #expect(harness("/Users/someone/Code/app-review") == .human)
        #expect(WorktreeCensus.synced(URL(filePath: "/Users/someone/documents/app"), home: home))
        #expect(!WorktreeCensus.synced(URL(filePath: "/Users/someone/Documents/Codex.nosync/app"), home: home))
        #expect(!WorktreeCensus.vanished("/Volumes/MUTX-absent-\(UUID().uuidString)/app"))
        #expect(!WorktreeCensus.vanished("/MUTX-absent-\(UUID().uuidString)/app"))
        #expect(WorktreeCensus.vanished(URL.temporaryDirectory.appending(path: UUID().uuidString).path))
    }

    @Test func brokenGitLinkInAHarnessFolderIsAnIrreplaceableOrphan() async throws {
        let fixture = try await Fixture()
        let folder = fixture.home.appending(path: ".claude/worktrees/stale", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try fixture.write("gitdir: \(fixture.root.path)/gone/.git/worktrees/stale\n", to: ".git", in: folder)
        try fixture.write("left behind\n", to: "notes", in: folder)
        let nested = fixture.main.appending(path: ".claude/worktrees/old", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try fixture.write("gitdir: \(fixture.common.path)/worktrees/old\n", to: ".git", in: nested)
        let unplugged = fixture.home.appending(
            path: ".cursor/worktrees/app/unplugged", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: unplugged, withIntermediateDirectories: true)
        try fixture.write("gitdir: /Volumes/MUTX-absent-\(UUID())/app/.git\n", to: ".git", in: unplugged)
        let human = fixture.projects.appending(path: "copy", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: human, withIntermediateDirectories: true)
        try fixture.write("gitdir: \(fixture.root.path)/gone/.git/worktrees/copy\n", to: ".git", in: human)

        let context = fixture.context()
        let findings = try await fixture.findings(fixture.orphans, context)
            .sorted { $0.path ?? "" < $1.path ?? "" }
        #expect(findings.map(\.path) == [folder.path, nested.path].sorted())
        #expect(findings.first?.detail.contains("git worktree repair") == true)
        #expect(findings.first?.action == .trash && fixture.orphans.safety == .irreplaceable)
        #expect(context.policy.mode(for: fixture.orphans) == .review)
        try await fixture.orphans.revalidate(try #require(findings.first), in: context)
        try fixture.write("gitdir: ../../../../projects/app/.git\n", to: ".git", in: folder)
        await #expect(throws: (any Error).self) {
            try await fixture.orphans.revalidate(try #require(findings.first), in: context)
        }
    }

    @Test func brokenGitLinksInProjectAndTemporaryFoldersAreReviewOnlyOrphansAfterAWeek() async throws {
        let fixture = try await Fixture()
        func orphan(_ folder: URL, gitdir: String) throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try fixture.write("gitdir: \(gitdir)\n", to: ".git", in: folder)
            try fixture.write("left behind\n", to: "notes", in: folder)
        }
        // Git's record of the worktree was pruned, but the folder stayed beside the project.
        let pruned = fixture.projects.appending(path: "worktrees/old-task", directoryHint: .isDirectory)
        try orphan(pruned, gitdir: "\(fixture.common.path)/worktrees/old-task")
        let scratch = fixture.shared.appending(path: "agent-run/app", directoryHint: .isDirectory)
        try orphan(scratch, gitdir: "\(fixture.root.path)/gone/.git/worktrees/app")
        let unchosen = fixture.home.appending(path: "Elsewhere/app", directoryHint: .isDirectory)
        try orphan(unchosen, gitdir: "\(fixture.root.path)/gone/.git/worktrees/elsewhere")
        let agent = fixture.home.appending(path: ".claude/worktrees/stale", directoryHint: .isDirectory)
        try orphan(agent, gitdir: "\(fixture.root.path)/gone/.git/worktrees/stale")
        let rule = fixture.projectOrphans

        #expect(try await fixture.findings(rule, fixture.context(days: 3)).isEmpty)
        let context = fixture.context()
        let findings = try await fixture.findings(rule, context).sorted { $0.path ?? "" < $1.path ?? "" }
        #expect(findings.map(\.path) == [pruned.path, scratch.path].sorted())
        #expect(findings.allSatisfy { $0.action == .trash && $0.detail.contains("git worktree repair") })
        #expect(findings.first { $0.path == pruned.path }?.detail.contains("project folders") == true)
        #expect(findings.first { $0.path == scratch.path }?.detail.contains("temporary folder") == true)
        #expect(Set(rule.territory(in: context).map(\.path)) == [pruned.path, scratch.path])
        #expect(rule.safety == .irreplaceable && !rule.permitsAutomatic)
        #expect(context.policy.mode(for: rule) == .review)
        // The agent rule keeps its own folders and still never offers project or temporary ones.
        #expect(try await fixture.findings(fixture.orphans, context).map(\.path) == [agent.path])

        let found = try #require(findings.first { $0.path == pruned.path })
        try await rule.revalidate(found, in: context)
        try fixture.write("edited again\n", to: "notes", in: pruned)
        await #expect(throws: (any Error).self) { try await rule.revalidate(found, in: context) }
        try fixture.write("gitdir: ../../app/.git\n", to: ".git", in: pruned)
        await #expect(throws: (any Error).self) {
            try await rule.revalidate(try #require(findings.first { $0.path == pruned.path }), in: context)
        }
        // A temporary checkout the person chose as a project folder is never offered as a whole.
        let chosen = fixture.context(projectFolders: [fixture.projects, scratch])
        #expect(try await fixture.findings(rule, chosen).isEmpty)
        await #expect(throws: (any Error).self) {
            try await rule.revalidate(try #require(findings.first { $0.path == scratch.path }), in: chosen)
        }
        try fixture.write("", to: ".mutx-keep", in: scratch)
        await #expect(throws: (any Error).self) {
            try await rule.revalidate(try #require(findings.first { $0.path == scratch.path }), in: context)
        }
    }

    @Test func orphanSurveyAndRevalidationBothHonorNestedKeepMarkers() async throws {
        let fixture = try await Fixture()
        let folder = fixture.home.appending(path: ".claude/worktrees/lost", directoryHint: .isDirectory)
        let nested = folder.appending(path: "notes", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try fixture.write("gitdir: \(fixture.root.path)/gone/.git/worktrees/lost\n", to: ".git", in: folder)
        let context = fixture.context()
        let finding = try #require(try await fixture.findings(fixture.orphans, context).first)
        try fixture.write("", to: ".mutx-keep", in: nested)
        #expect(try await fixture.findings(fixture.orphans, fixture.context()).isEmpty)
        await #expect(throws: Failure.self) {
            try await fixture.orphans.revalidate(finding, in: context)
        }
    }

    // MARK: - Ignored files

    private func swiftBuild(at folder: URL) throws {
        try FileManager.default.createDirectory(
            at: folder.appending(path: "debug"), withIntermediateDirectories: true)
        for path in ["build.db", "debug.yaml", "debug/module.o"] {
            try Data("build".utf8).write(to: folder.appending(path: path))
        }
    }

    @Test func aLocalSwiftPMCheckoutInsideAnIgnoredBuildInvalidatesTheReviewedWorktree() async throws {
        let fixture = try await Fixture()
        try fixture.write(".build/\n", to: ".gitignore", in: fixture.main)
        try fixture.write("package", to: "Package.swift", in: fixture.main)
        try await fixture.commit(fixture.main, "Package")
        let tree = try await fixture.worktree("projects/Review", branch: "review")
        try swiftBuild(at: tree.appending(path: ".build"))
        let rule = fixture.developer
        let context = fixture.context()
        let proposed = try #require(try await fixture.findings(rule, context).first)
        let reviewed = await WorktreeState.attached(proposed)
        try await rule.revalidate(proposed, in: context)
        let clone = tree.appending(path: ".build/checkouts/sample", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: clone, withIntermediateDirectories: true)
        try await fixture.git(clone).text("init", "-q", "--template=", "-b", "local-only")
        try fixture.write("local commit", to: "Source.swift", in: clone)
        try await fixture.commit(clone, "Not on a remote")
        let local = try await fixture.git(clone).text("rev-parse", "HEAD")
        #expect(IgnoredFiles.precious([".build/"], in: tree, deadline: .distantFuture) == [".build/"])
        try fixture.write("local edits", to: "Source.swift", in: clone)
        try fixture.write("irreproducible", to: "research.txt", in: clone)
        #expect(try await WorktreeState.capture(tree) == WorktreeState.planned(reviewed))
        #expect(try Fingerprint.of(tree) == reviewed.fingerprint)
        await #expect(throws: Failure.self) { try await rule.revalidate(proposed, in: context) }
        let current = fixture.context(days: 31)
        let record = try await fixture.record(tree, current)
        #expect(!record.dirty && record.precious == [".build/"])
        #expect(try await fixture.findings(rule, current).isEmpty)

        let sandbox = try TidyFixture()
        var executor = sandbox.executor([rule])
        executor.clock = { current.now }
        let result = await executor.apply(
            TidyPlan(findings: [reviewed], created: current.now), trigger: .manual, context: current)
        #expect(result.entries.isEmpty && result.skipped.count == 1)
        #expect(try await fixture.git(clone).text("rev-parse", "HEAD") == local)
        #expect(try String(contentsOf: clone.appending(path: "Source.swift"), encoding: .utf8) == "local edits")
        #expect(FileManager.default.fileExists(atPath: clone.appending(path: "research.txt").path))
    }

    private func pythonEnvironment(at folder: URL) throws {
        let site = "lib/python3.13/site-packages"
        for name in ["bin", site + "/sample", site + "/sample-1.0.dist-info"] {
            try FileManager.default.createDirectory(
                at: folder.appending(path: name), withIntermediateDirectories: true)
        }
        for name in [
            "pyvenv.cfg", "bin/python", site + "/sample/__init__.py", site + "/sample-1.0.dist-info/RECORD",
        ] {
            try Data("example".utf8).write(to: folder.appending(path: name))
        }
    }

    @Test func ignoredEvidenceInsideAnInstallKeepsTheWholeWorktreeEvenAfterReview() async throws {
        let fixture = try await Fixture()
        try FileManager.default.createDirectory(
            at: fixture.main.appending(path: "platform"), withIntermediateDirectories: true)
        try fixture.write(".venv/\n", to: ".gitignore", in: fixture.main)
        try fixture.write("package", to: "platform/pyproject.toml", in: fixture.main)
        try fixture.write("locked", to: "platform/uv.lock", in: fixture.main)
        try await fixture.commit(fixture.main, "Python project")
        let tree = try await fixture.worktree("projects/app-dot-proof", branch: "developer/dot-proof")
        let folder = tree.appending(path: "platform/.venv", directoryHint: .isDirectory)
        try pythonEnvironment(at: folder)
        let context = fixture.context()
        let finding = try #require(try await fixture.findings(fixture.dot, context).first)
        try await fixture.dot.revalidate(finding, in: context)
        for name in ["dot-ui-evidence", "dot-release-checks"] {
            let proof = folder.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: proof, withIntermediateDirectories: true)
            try fixture.write("proof", to: "result.json", in: proof)
        }
        #expect(try await fixture.git(tree).text("status", "--porcelain").isEmpty)
        #expect(try Fingerprint.of(tree) == finding.fingerprint)
        await #expect(throws: Failure.self) { try await fixture.dot.revalidate(finding, in: context) }
        let later = fixture.context(days: 31)
        let record = try await fixture.record(tree, later)
        #expect(!record.dirty && record.precious == ["platform/.venv/"])
        #expect(try await fixture.findings(fixture.dot, later).isEmpty)
        #expect(
            try await fixture.findings(fixture.report, later).first?.action.arguments == ["precious-ignored"])
        let individual = ["platform/.venv/dot-ui-evidence/result.json", "platform/.venv/dot-release-checks/"]
        #expect(IgnoredFiles.precious(individual, in: tree, deadline: .distantFuture) == individual)
        let build = tree.appending(path: "build/reports/venv", directoryHint: .isDirectory)
        try pythonEnvironment(at: build)
        try fixture.write("package", to: "build/reports/pyproject.toml", in: tree)
        try fixture.write("locked", to: "build/reports/uv.lock", in: tree)
        let parentAndChild = ["build/", "build/reports/venv/"]
        #expect(IgnoredFiles.precious(parentAndChild, in: tree, deadline: .distantFuture) == ["build/"])
        try fixture.write("keep", to: "my-report.md", in: build)
        let nested = parentAndChild + ["build/reports/venv/my-report.md"]
        #expect(IgnoredFiles.precious(nested, in: tree, deadline: .distantFuture) == nested)
    }

    @Test func ignoredNamesAloneDoNotProveAnythingIsRebuildable() throws {
        let root = StorageLocation.physical(URL.temporaryDirectory).appending(
            path: "MUTX-ignored-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        for folder in ["gen", "tuist", "Apps/Studio"] {
            try FileManager.default.createDirectory(
                at: root.appending(path: folder), withIntermediateDirectories: true)
        }
        try Data().write(to: root.appending(path: "gen/project.yml"))
        try Data().write(to: root.appending(path: "tuist/Project.swift"))
        try Data().write(to: root.appending(path: "Apps/Studio/project.json"))
        for name in ["pyproject.toml", "uv.lock", "Package.swift", ".DS_Store", "Apps/Studio/.DS_Store"] {
            try Data("fixture".utf8).write(to: root.appending(path: name))
        }
        for name in [".venv", "venv"] {
            try pythonEnvironment(at: root.appending(path: name, directoryHint: .isDirectory))
        }
        try swiftBuild(at: root.appending(path: ".build"))
        let rebuildable = [
            ".venv/", "venv/", ".build/", ".build/debug/module.o", ".DS_Store", "Apps/Studio/.DS_Store",
        ]
        let unproven = [
            "node_modules/", "target/", "dist/", "build/", "out/", ".next/",
            ".nuxt/",
            ".turbo/", ".svelte-kit/", "site/.astro/", ".parcel-cache/", ".vite/", "coverage/", ".nyc_output/",
            "pkg/__pycache__/", "pkg/module.pyc", "platform/archon.egg-info/", ".eggs/", ".mypy_cache/",
            ".ruff_cache/0.15.22/", "platform/.ruff_cache/.gitignore", ".pytest_cache/", ".tox/",
            ".hypothesis/",
            ".gradle/", "DerivedData/", ".swiftpm/", "ios/Pods/", ".dart_tool/", ".cache/",
            "tsconfig.tsbuildinfo",
            ".eslintcache", "gen/Radura.xcodeproj/", "tuist/App.xcworkspace/",
            "Apps/Studio/Studio.xcodeproj/project.xcworkspace/xcuserdata/", "platform/tests/ui/node_modules",
        ]
        for path in unproven {
            let file = root.appending(path: path + (path.hasSuffix("/") ? "personal-notes.txt" : ""))
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("local".utf8).write(to: file)
        }
        let precious =
            unproven + [
                ".env", ".env.local", "web/.env.production", "config.local", ".context", ".context/",
                "certs/server.pem",
                "deploy.key", "id_ed25519", "data.sqlite", "app.db", "notes.md", "NOTES/", "unknown.bin",
                ".claude/settings.local.json", ".codex/hooks.json", "Radura.xcodeproj/",
                "Apps/Other.xcodeproj/",
                "missing/.DS_Store", "no-inputs/.build/", "build/personal-notes.txt", "../.build/", "/.build/",
            ]
        let sorted = IgnoredFiles.classify(rebuildable + precious, in: root, deadline: .distantFuture)
        #expect(sorted.rebuildable == rebuildable)
        #expect(sorted.precious == precious)
        #expect(IgnoredFiles.precious(rebuildable, in: root, deadline: .distantPast) == rebuildable)
    }

    @Test func preciousIgnoredFilesKeepAWorktreeAndRebuildableOnesAreReported() async throws {
        let fixture = try await Fixture()
        try fixture.write(
            ".context/\n*.egg-info/\n.astro/\n.ruff_cache/\n__pycache__/\n", to: ".gitignore", in: fixture.main)
        try fixture.write("[tool.ruff]", to: "pyproject.toml", in: fixture.main)
        try fixture.write("value = 1", to: "module.py", in: fixture.main)
        try await fixture.commit(fixture.main, "Ignore")
        try await fixture.repo.text("push", "-q", "origin", "main")
        let tree = try await fixture.worktree("home/.codex/worktrees/research/app", branch: "codex/research")
        for folder in [
            ".context", "platform/archon.egg-info", "site/.astro", ".ruff_cache/0.15.22", "__pycache__",
        ] {
            try FileManager.default.createDirectory(
                at: tree.appending(path: folder), withIntermediateDirectories: true)
        }
        try fixture.write("findings\n", to: "notes.md", in: tree.appending(path: ".context"))
        try fixture.write(
            "Name: archon\n", to: "PKG-INFO", in: tree.appending(path: "platform/archon.egg-info"))
        try fixture.write("{}\n", to: "types.json", in: tree.appending(path: "site/.astro"))
        try fixture.write("*\n", to: ".gitignore", in: tree.appending(path: ".ruff_cache"))
        try fixture.write("tag", to: ".ruff_cache/CACHEDIR.TAG", in: tree)
        try fixture.write("cache", to: ".ruff_cache/0.15.22/1234", in: tree)
        try fixture.write("cache", to: "__pycache__/module.cpython-313.pyc", in: tree)

        let context = fixture.context()
        let record = try await fixture.record(tree, context)
        #expect(Set(record.precious) == [".context/", "platform/archon.egg-info/", "site/.astro/"])
        #expect(Set(record.rebuildable) == [".ruff_cache/", "__pycache__/"])
        #expect(try await fixture.findings(fixture.landed, context).isEmpty)
        let report = try #require(try await fixture.findings(fixture.report, context).first)
        #expect(
            report.detail
                == "Kept: Ignored files: .context/, platform/archon.egg-info/, site/.astro/. Created by Codex.")
        #expect(report.action.arguments == ["precious-ignored"])

        try FileManager.default.removeItem(at: tree.appending(path: "platform/archon.egg-info"))
        try FileManager.default.removeItem(at: tree.appending(path: "site/.astro"))
        let research = fixture.context(days: 30.5)
        #expect(try await fixture.record(tree, research).precious == [".context/"])
        #expect(try await fixture.findings(fixture.landed, research).isEmpty)
        try FileManager.default.removeItem(at: tree.appending(path: ".context"))
        let later = fixture.context(days: 31)
        let finding = try #require(try await fixture.findings(fixture.landed, later).first)
        #expect(finding.detail.contains("also deletes rebuildable .ruff_cache/, __pycache__/"))
        #expect(try await fixture.findings(fixture.report, later).isEmpty)
    }

    // MARK: - Guards

    @Test func stoppedInteractiveRebaseKeepsALandedWorktree() async throws {
        let fixture = try await Fixture()
        let tree = try await fixture.landedWorktree("home/.codex/worktrees/rebase/app", branch: "codex/rebase")
        #expect(try await fixture.findings(fixture.landed, fixture.context()).map(\.path) == [tree.path])

        var git = fixture.git(tree)
        git.extra["GIT_SEQUENCE_EDITOR"] = "sed -i.orig -e '1s/^pick/edit/'"
        try await git.text("rebase", "-q", "-i", "HEAD~1")
        let context = fixture.context(days: 31)
        let record = try await fixture.record(tree, context)
        #expect(record.branch == nil && !record.dirty)
        #expect(record.holds.map(\.kind) == [.paused])
        #expect(record.holds.first?.text == "Rebase in progress")
        #expect(try await fixture.findings(fixture.landed, context).isEmpty)
        let report = try #require(try await fixture.findings(fixture.report, context).first)
        #expect(report.action.arguments == ["paused"])

        try await git.text("rebase", "--abort")
        #expect(
            try await fixture.findings(fixture.landed, fixture.context(days: 32)).map(\.path) == [tree.path])
    }

    @Test func mergeInProgressAndAStaleIndexLockKeepTheWorktree() async throws {
        let fixture = try await Fixture()
        let tree = try await fixture.landedWorktree("home/.codex/worktrees/lock/app", branch: "codex/lock")
        let admin = fixture.common.appending(path: "worktrees/app")
        try Data().write(to: admin.appending(path: "index.lock"))
        var record = try await fixture.record(tree, fixture.context())
        #expect(record.holds.map(\.text) == ["Git’s index is locked"])
        try FileManager.default.removeItem(at: admin.appending(path: "index.lock"))
        try Data((record.head + "\n").utf8).write(to: admin.appending(path: "MERGE_HEAD"))
        record = try await fixture.record(tree, fixture.context(days: 31))
        #expect(record.holds.map(\.text) == ["Merge in progress"])
        #expect(try await fixture.findings(fixture.landed, fixture.context(days: 31)).isEmpty)
    }

    @Test func detachedCommitsOnNoBranchArePinnedNotKept() async throws {
        let fixture = try await Fixture()
        let tree = fixture.root.appending(path: "home/.t3/worktrees/app/loose", directoryHint: .isDirectory)
        try await fixture.repo.text("worktree", "add", "-q", "--detach", tree.path, "main")
        try fixture.write("loose\n", to: "loose", in: tree)
        try await fixture.commit(tree, "Loose")

        let context = fixture.context()
        let record = try await fixture.record(tree, context)
        #expect(record.branch == nil && record.unpushed == 1 && !record.landed)
        #expect(record.holds.map(\.text) == ["Detached HEAD with 1 commit on no branch"])
        // The executor pins the commit under refs/mutx/ before removal, so the checkout isn't needed to keep it.
        let abandoned = try await fixture.findings(fixture.abandoned, context)
        #expect(abandoned.map(\.path) == [tree.path])
        #expect(abandoned.first?.detail.contains("refs/mutx/") == true)
        #expect(try await fixture.findings(fixture.report, context).isEmpty)

        // Once a branch holds the commit, only the missing push keeps it.
        try await fixture.repo.text("branch", "keep", record.head)
        let kept = try await fixture.record(tree, fixture.context(days: 31))
        #expect(kept.holds.map(\.kind) == [.unpushed])
    }

    @Test func hiddenEditsInSkipWorktreeAndAssumeUnchangedFilesKeepTheWorktree() async throws {
        let fixture = try await Fixture()
        try fixture.write("a\n", to: "settings", in: fixture.main)
        try fixture.write("b\n", to: "sparse", in: fixture.main)
        let bulk = fixture.main.appending(path: "bulk", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bulk, withIntermediateDirectories: true)
        for index in 0..<600 { try fixture.write("\(index)\n", to: "\(index)", in: bulk) }
        try await fixture.commit(fixture.main, "More files")
        try await fixture.repo.text("push", "-q", "origin", "main")
        let tree = try await fixture.landedWorktree("home/.codex/worktrees/hidden/app", branch: "codex/hidden")
        let git = fixture.git(tree)
        let skipped = (0..<600).map { "bulk/\($0)" } + ["sparse"]
        _ = try await git.string(["update-index", "--skip-worktree"] + skipped)
        try await git.text("update-index", "--assume-unchanged", "settings")

        // Skip-worktree files left out of the checkout, as a sparse checkout does, aren't changes however many.
        try FileManager.default.removeItem(at: tree.appending(path: "bulk"))
        try FileManager.default.removeItem(at: tree.appending(path: "sparse"))
        #expect(try await fixture.record(tree, fixture.context()).holds.isEmpty)

        try fixture.write("edited\n", to: "settings", in: tree)
        try fixture.write("edited\n", to: "sparse", in: tree)
        #expect(try await git.text("status", "--porcelain").isEmpty)
        let context = fixture.context(days: 31)
        let record = try await fixture.record(tree, context)
        #expect(record.holds.map(\.text) == ["2 hidden edits (skip-worktree or assume-unchanged)"])
        #expect(try await fixture.findings(fixture.landed, context).isEmpty)
    }

    @Test func submoduleWithUnpushedCommitsKeepsTheWorktree() async throws {
        let fixture = try await Fixture()
        let library = fixture.root.appending(path: "lib", directoryHint: .isDirectory)
        let origin = fixture.root.appending(path: "lib.git", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
        try await fixture.git(origin).text("init", "-q", "--bare", "-b", "main")
        try await fixture.git(library).text("init", "-q", "--template=", "-b", "main")
        try fixture.write("lib\n", to: "lib.txt", in: library)
        try await fixture.commit(library, "Library")
        try await fixture.git(library).text("remote", "add", "origin", origin.path)
        try await fixture.git(library).text("push", "-q", "-u", "origin", "main")
        let file = ["-c", "protocol.file.allow=always"]
        _ = try await fixture.repo.string(file + ["submodule", "add", "-q", origin.path, "lib"])
        try await fixture.commit(fixture.main, "Add library")
        try await fixture.repo.text("push", "-q", "origin", "main")

        let tree = try await fixture.worktree("home/.claude/worktrees/sub", branch: "claude/sub")
        _ = try await fixture.git(tree).string(file + ["submodule", "update", "-q", "--init"])
        let module = tree.appending(path: "lib", directoryHint: .isDirectory)
        try await fixture.git(module).text("checkout", "-q", "-b", "work")
        try fixture.write("change\n", to: "lib.txt", in: module)
        try await fixture.commit(module, "Local library change")
        try await fixture.commit(tree, "Point at the change")
        try await fixture.git(tree).text("push", "-q", "-u", "origin", "claude/sub")

        let context = fixture.context(days: 15)
        let record = try await fixture.record(tree, context)
        #expect(!record.dirty && record.unpushed == 0)
        #expect(record.holds.map(\.text) == ["Submodule lib has 1 unpushed commit"])
        #expect(try await fixture.findings(fixture.abandoned, context).isEmpty)
    }

    @Test func nestedRepositoryThatIsntASubmoduleKeepsTheWorktree() async throws {
        let fixture = try await Fixture()
        let tree = try await fixture.worktree("home/.cursor/worktrees/app/nested", branch: "cursor/nested")
        let nested = tree.appending(path: "tools/vendor/thing", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try await fixture.git(nested).text("init", "-q", "--template=", "-b", "main")
        try fixture.write("vendored\n", to: "README", in: nested)
        try await fixture.commit(nested, "Vendored")
        // An agent's `git add -A` records an embedded repository as a bare gitlink, with no .gitmodules entry.
        try await fixture.git(tree).text("add", "tools/vendor/thing")
        try await fixture.git(tree).text("commit", "-qm", "Embed")
        try await fixture.git(tree).text("push", "-q", "-u", "origin", "cursor/nested")
        // Deeper than four levels isn't searched.
        let deep = tree.appending(path: "a/b/c/d/e", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: deep.appending(path: ".git"), withIntermediateDirectories: true)
        #expect(
            WorktreeCensus.nestedRepositories(in: tree, except: [], deadline: .distantFuture)
                == ["tools/vendor/thing/"])
        try FileManager.default.removeItem(at: tree.appending(path: "a"))

        let context = fixture.context(days: 15)
        let record = try await fixture.record(tree, context)
        #expect(record.holds.map(\.text) == ["Nested repository: tools/vendor/thing/"])
        #expect(try await fixture.findings(fixture.abandoned, context).isEmpty)
        #expect(
            try await fixture.findings(fixture.report, context).first?.action.arguments == ["nested-repository"]
        )
    }

    // MARK: - Landing

    @Test func squashMergeLandsAfterTheRemoteBranchIsDeleted() async throws {
        let fixture = try await Fixture()
        let tree = try await fixture.worktree("home/.codex/worktrees/squash/app", branch: "codex/squash")
        try fixture.write("one\nTWO\nthree\nfour\nfive\nsix\nseven\n", to: "notes", in: tree)
        try await fixture.commit(tree, "Change two")
        try await fixture.git(tree).text("push", "-q", "-u", "origin", "codex/squash")
        try await fixture.repo.text("merge", "-q", "--squash", "codex/squash")
        try await fixture.repo.text("commit", "-qm", "Squashed (#1)")
        try await fixture.repo.text("push", "-q", "origin", "main")
        try await fixture.repo.text("push", "-q", "origin", "--delete", "codex/squash")
        try await fixture.repo.text("fetch", "-q", "--prune", "origin")

        let context = fixture.context()
        let record = try await fixture.record(tree, context)
        #expect(record.unpushed == 1 && record.landed && record.base == "origin/main" && record.upstreamGone)
        #expect(record.fetched != nil && record.holds.isEmpty)
        let finding = try #require(try await fixture.findings(fixture.landed, context).first)
        #expect(
            finding.detail.hasPrefix("Clean, landed in origin/main, fetched 30 days ago, upstream branch gone"))
        #expect(try await fixture.findings(fixture.report, context).isEmpty)
    }

    @Test func landingCountsInTheLocalDefaultBranchWhenOriginIsStaleOrAbsent() async throws {
        let fixture = try await Fixture()
        let tree = try await fixture.worktree("home/.codex/worktrees/local/app", branch: "codex/local")
        try fixture.write("local\n", to: "local", in: tree)
        try await fixture.commit(tree, "Local work")
        try fixture.write("local\n", to: "local", in: fixture.main)
        try await fixture.commit(fixture.main, "Squashed locally")

        let context = fixture.context()
        var record = try await fixture.record(tree, context)
        #expect(record.landed && record.base == "main")
        let finding = try #require(try await fixture.findings(fixture.landed, context).first)
        #expect(finding.detail.hasPrefix("Clean, landed in main, idle"))

        try await fixture.repo.text("remote", "remove", "origin")
        record = try await fixture.record(tree, fixture.context(days: 31))
        #expect(record.landed && record.base == "main")

        // Without origin/HEAD, main, master and trunk are tried on origin first, then locally.
        let refs: Set<String> = ["refs/remotes/origin/trunk", "refs/heads/trunk", "refs/heads/master"]
        #expect(
            WorktreeCensus.bases(refs, nil).map(\.name) == ["master", "origin/trunk", "trunk"])
        #expect(WorktreeCensus.bases(refs, "gone").map(\.name) == ["master", "origin/trunk", "trunk"])
        #expect(WorktreeCensus.bases(refs, "trunk").map(\.name) == ["origin/trunk", "trunk"])
    }

    @Test func reportReasonsGroupKeptWorktreesBySize() {
        func finding(_ path: String, _ bytes: Int64, _ reasons: [String]) -> TidyFinding {
            TidyFinding(
                rule: "worktree-report", path: path, title: path, detail: "", bytes: bytes, lastActivity: nil,
                owner: nil, action: TidyAction(.report, reasons), fingerprint: "")
        }
        let reasons = WorktreeReportRule.reasons([
            finding("/a", 300, ["precious-ignored", "unpushed"]), finding("/b", 200, ["unpushed"]),
            finding("/c", 50, ["dirty"]),
        ])
        #expect(reasons.map(\.reason) == ["unpushed", "precious-ignored", "dirty"])
        #expect(reasons.map(\.count) == [2, 1, 1] && reasons.map(\.bytes) == [500, 300, 50])
    }

    // MARK: - T3

    @Test func t3ThreadStateKeepsOrExplainsAWorktree() async throws {
        let fixture = try await Fixture()
        let tree = try await fixture.landedWorktree("home/.t3/worktrees/app/t3-1a2b", branch: "t3/login")
        let t3 = try T3Fixture(home: fixture.home)
        try t3.thread(
            "t1", title: "Fix login", worktree: tree.path, payload: ["pinnedAt": "2026-11-01T00:00:00.000Z"])

        let pinned = fixture.context()
        #expect(try await fixture.findings(fixture.landed, pinned).isEmpty)
        let report = try #require(try await fixture.findings(fixture.report, pinned).first)
        #expect(report.detail == "Kept: T3 thread ‘Fix login’ is pinned. Created by T3 Code.")
        #expect(report.action.arguments == ["t3-active"])

        try t3.exec(
            """
            UPDATE orchestration_v2_projection_threads SET payload_json =
              json_set(json_remove(payload_json, '$.pinnedAt'), '$.settledOverride', 'settled',
                '$.settledAt', '\(T3Fixture.iso(Date()))')
            """)
        let settled = fixture.context(days: 31)
        let finding = try #require(try await fixture.findings(fixture.landed, settled).first)
        #expect(finding.detail.contains("; T3 thread ‘Fix login’ settled 31 days ago"))

        try t3.settings(["storageCleanup": ["worktreeAfterDays": 7]])
        let managed = fixture.context(days: 32)
        #expect(try await fixture.findings(fixture.landed, managed).isEmpty)
        #expect(
            try await fixture.findings(fixture.report, managed).first?.detail
                == "Kept: T3’s own cleanup manages it. Created by T3 Code.")
    }

    @Test func dirtyWorktreesInTemporaryFoldersAreFlaggedVolatile() async throws {
        let fixture = try await Fixture()
        let scratch = try await fixture.worktree("T/agent/app", branch: "scratch")
        try fixture.write("draft\n", to: "draft", in: scratch)
        let shared = try await fixture.worktree("tmp/agent/app", branch: "shared")
        try fixture.write("draft\n", to: "draft", in: shared)
        let clean = try await fixture.worktree("tmp/clean/app", branch: "clean")
        let harness = try await fixture.worktree("home/.codex/worktrees/four/app", branch: "codex/four")
        try fixture.write("draft\n", to: "draft", in: harness)

        let report = try await fixture.findings(fixture.report, fixture.context())
        let found = Dictionary(
            uniqueKeysWithValues: report.compactMap { finding in finding.path.map { ($0, finding) } })
        #expect(found[scratch.path]?.action.arguments == ["dirty", "volatile"])
        #expect(
            found[scratch.path]?.detail.contains(
                "In the temporary folder ($TMPDIR): uncommitted work is lost when macOS clears it") == true)
        #expect(
            found[shared.path]?.detail.contains(
                "In /private/tmp: uncommitted work is lost when macOS clears it")
                == true)
        #expect(found[harness.path]?.action.arguments == ["dirty"])
        #expect(found[clean.path] == nil)
    }

    @Test func claudeWorktreesInsideCheckoutsAreWorktreeTerritory() async throws {
        let fixture = try await Fixture()
        let local = fixture.main.appending(path: ".claude/worktrees", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let territory = fixture.report.territory(in: fixture.context()).map {
            StorageLocation.physical($0).path
        }
        #expect(territory.contains(StorageLocation.physical(local).path))
    }
}
