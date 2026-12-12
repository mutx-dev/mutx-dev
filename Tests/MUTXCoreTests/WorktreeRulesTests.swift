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

        func context(days: Double = 30, liveness: Liveness? = nil) -> TidyContext {
            TidyContext(
                home: home, temporary: root.appending(path: "T"), now: Date().addingTimeInterval(days * 86_400),
                liveness: liveness ?? Liveness(holders: [], programs: [], complete: true), policy: TidyPolicy(),
                projectFolders: [projects])
        }

        func findings(_ rule: some TidyRule, _ context: TidyContext) async throws -> [TidyFinding] {
            try await rule.findings(in: context)
        }

        var landed: AgentWorktreeRule {
            var rule = AgentWorktreeRule(.landed); rule.shared = shared; return rule
        }
        var abandoned: AgentWorktreeRule {
            var rule = AgentWorktreeRule(.abandoned)
            rule.shared = shared
            return rule
        }
        var report: WorktreeReportRule { WorktreeReportRule(shared: shared) }
        var prune: PrunableWorktreesRule { PrunableWorktreesRule(shared: shared) }
        var orphans: OrphanWorktreeFoldersRule { OrphanWorktreeFoldersRule(shared: shared) }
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
        #expect(findings.first?.action == TidyAction(.removeWorktree, [fixture.common.path]))
        #expect(findings.first?.detail.contains("landed in origin/main") == true)
        #expect(findings.first?.detail.contains("created by Codex") == true)
        #expect(try await fixture.findings(fixture.abandoned, context).isEmpty)
        #expect(try await fixture.findings(fixture.report, context).isEmpty)

        let recent = fixture.context(days: 1)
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
        let later = fixture.context(days: 31)
        #expect(try await fixture.findings(fixture.landed, later).isEmpty)
        #expect(try await fixture.findings(fixture.report, later).map(\.path) == [tree.path])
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
        #expect(try await fixture.findings(fixture.abandoned, context).isEmpty)
        let report = try await fixture.findings(fixture.report, context)
        #expect(Set(report.compactMap(\.path)) == [unique.path, dirty.path, locked.path])
        #expect(report.allSatisfy { $0.action == .report })
        #expect(report.first { $0.path == locked.path }?.detail.contains("locked (agent running)") == true)
        await #expect(throws: Failure.self) { try await fixture.report.revalidate(report[0], in: context) }
    }

    @Test func pushedButUnmergedWorktreeIsAbandonedAfterTwoWeeks() async throws {
        let fixture = try await Fixture()
        let tree = try await fixture.worktree("home/.claude/worktrees/idea", branch: "claude/idea")
        try fixture.write("idea\n", to: "idea", in: tree)
        try await fixture.commit(tree, "Idea")
        try await fixture.git(tree).text("push", "-q", "-u", "origin", "claude/idea")

        #expect(try await fixture.findings(fixture.abandoned, fixture.context(days: 10)).isEmpty)
        let context = fixture.context(days: 15)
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
        #expect(finding.action == TidyAction(.pruneWorktrees, [fixture.common.path]))
        #expect(finding.bytes == 0 && finding.title.hasPrefix("1 missing worktree"))
        #expect(fixture.prune.defaultMode == .automatic)
        try await fixture.prune.revalidate(finding, in: context)
        try await fixture.repo.text("worktree", "prune")
        await #expect(throws: (any Error).self) { try await fixture.prune.revalidate(finding, in: context) }
    }

    @Test func liveOrUncheckedWorktreesAreKept() async throws {
        let fixture = try await Fixture()
        let tree = try await fixture.worktree("home/.codex/worktrees/live/app", branch: "codex/live")
        let holder = Liveness.Holder(pid: 42, name: "codex", path: tree.appending(path: "src").path)
        let live = fixture.context(liveness: Liveness(holders: [holder], programs: ["codex"], complete: true))
        #expect(try await fixture.findings(fixture.landed, live).isEmpty)
        let unchecked = fixture.context(liveness: Liveness(holders: [], programs: [], complete: false))
        #expect(try await fixture.findings(fixture.landed, unchecked).isEmpty)
        #expect(try await fixture.findings(fixture.landed, fixture.context()).map(\.path) == [tree.path])
    }

    @Test func revalidateRefusesAfterANewCommit() async throws {
        let fixture = try await Fixture()
        let tree = try await fixture.worktree("home/.codex/worktrees/again/app", branch: "codex/again")
        let context = fixture.context()
        let finding = try #require(try await fixture.findings(fixture.landed, context).first)
        try await fixture.landed.revalidate(finding, in: context)

        try fixture.write("late\n", to: "late", in: tree)
        try await fixture.commit(tree, "Late work")
        await #expect(throws: (any Error).self) { try await fixture.landed.revalidate(finding, in: context) }
    }

    @Test func brokenGitLinkInAHarnessFolderIsAnIrreplaceableOrphan() async throws {
        let fixture = try await Fixture()
        let folder = fixture.home.appending(path: ".claude/worktrees/stale", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try fixture.write("gitdir: /nonexistent/.git/worktrees/stale\n", to: ".git", in: folder)
        try fixture.write("left behind\n", to: "notes", in: folder)
        let human = fixture.projects.appending(path: "copy", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: human, withIntermediateDirectories: true)
        try fixture.write("gitdir: /nonexistent/.git/worktrees/copy\n", to: ".git", in: human)

        let context = fixture.context()
        let findings = try await fixture.findings(fixture.orphans, context)
        #expect(findings.map(\.path) == [folder.path])
        #expect(findings.first?.action == .trash && fixture.orphans.safety == .irreplaceable)
        #expect(context.policy.mode(for: fixture.orphans) == .review)
        try await fixture.orphans.revalidate(try #require(findings.first), in: context)
        try fixture.write("gitdir: \(fixture.common.path)\n", to: ".git", in: folder)
        await #expect(throws: (any Error).self) {
            try await fixture.orphans.revalidate(try #require(findings.first), in: context)
        }
    }
}
