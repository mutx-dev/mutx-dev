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
        #expect(Set(report.compactMap(\.path)) == [dirty.path, locked.path])
        #expect(report.allSatisfy { $0.action.kind == .report })
        #expect(report.first { $0.path == locked.path }?.detail.contains("Locked (agent running)") == true)
        #expect(report.first { $0.path == locked.path }?.action.arguments == ["locked"])
        #expect(report.first { $0.path == dirty.path }?.detail.hasPrefix("Kept: 1 uncommitted file.") == true)
        await #expect(throws: Failure.self) { try await fixture.report.revalidate(report[0], in: context) }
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
        try await fixture.repo.text("worktree", "prune")
        await #expect(throws: (any Error).self) { try await fixture.prune.revalidate(finding, in: context) }
    }

    @Test func pruneSkipsUnmountedVolumesAndRefusesWhenTheMissingSetGrows() async throws {
        let fixture = try await Fixture()
        let external = try await fixture.worktree("tmp/external/app", branch: "external")
        let gone = try await fixture.worktree("tmp/gone/app", branch: "gone")
        let later = try await fixture.worktree("tmp/later/app", branch: "later")
        // Point one entry at a volume that isn't mounted, as if its drive were unplugged.
        let link = fixture.common.appending(path: "worktrees/app/gitdir")
        try Data("/Volumes/MUTX-absent-\(UUID().uuidString)/app/.git\n".utf8).write(to: link)
        try FileManager.default.removeItem(at: external)
        try FileManager.default.removeItem(at: gone)

        let context = fixture.context()
        let finding = try #require(try await fixture.findings(fixture.prune, context).first)
        #expect(finding.action.arguments == [fixture.common.path, "app1"])
        try await fixture.prune.revalidate(finding, in: context)
        try FileManager.default.removeItem(at: later)
        await #expect(throws: Failure.self) { try await fixture.prune.revalidate(finding, in: context) }
    }

    @Test func ignoredFilesGitWouldDeleteKeepTheWorktree() async throws {
        let fixture = try await Fixture()
        try fixture.write(".claude/\n.env\nnode_modules/\n.build/\n", to: ".gitignore", in: fixture.main)
        try await fixture.commit(fixture.main, "Ignore")
        try await fixture.repo.text("push", "-q", "origin", "main")
        let tree = try await fixture.worktree("home/.codex/worktrees/outer/app", branch: "codex/outer")
        let package = tree.appending(path: "node_modules/left-pad", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try fixture.write("module.exports = 1\n", to: "index.js", in: package)
        let clone = tree.appending(path: ".build/checkouts/dependency/.git", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: clone, withIntermediateDirectories: true)

        let context = fixture.context()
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

        // A linked worktree hidden in build output is refused too, but SwiftPM's own clones are not.
        try FileManager.default.removeItem(at: tree.appending(path: ".env"))
        try fixture.write("gitdir: /elsewhere\n", to: ".git", in: package)
        #expect(
            IgnoredFiles.precious(["node_modules/", ".build/"], in: tree, deadline: .distantFuture)
                == ["node_modules/"])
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

    // MARK: - Ignored files

    @Test func ignoredFileTableSplitsRebuildableFromPrecious() throws {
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
        let rebuildable = [
            "node_modules/", ".venv/", "venv/", ".build/", "target/", "dist/", "build/", "out/", ".next/",
            ".nuxt/",
            ".turbo/", ".svelte-kit/", "site/.astro/", ".parcel-cache/", ".vite/", "coverage/", ".nyc_output/",
            "pkg/__pycache__/", "pkg/module.pyc", "platform/archon.egg-info/", ".eggs/", ".mypy_cache/",
            ".ruff_cache/0.15.22/", "platform/.ruff_cache/.gitignore", ".pytest_cache/", ".tox/",
            ".hypothesis/",
            ".gradle/", "DerivedData/", ".swiftpm/", "ios/Pods/", ".dart_tool/", ".cache/",
            "tsconfig.tsbuildinfo",
            ".eslintcache", ".DS_Store", "docs/.DS_Store", "gen/Radura.xcodeproj/", "tuist/App.xcworkspace/",
            "Apps/Studio/Studio.xcodeproj/project.xcworkspace/xcuserdata/", "platform/tests/ui/node_modules",
            ".venv",
        ]
        let precious = [
            ".env", ".env.local", "web/.env.production", "config.local", ".context", ".context/",
            "certs/server.pem",
            "deploy.key", "id_ed25519", "data.sqlite", "app.db", "notes.md", "NOTES/", "unknown.bin",
            ".claude/settings.local.json", ".codex/hooks.json", "Radura.xcodeproj/", "Apps/Other.xcodeproj/",
        ]
        let sorted = IgnoredFiles.classify(rebuildable + precious, in: root, deadline: .distantFuture)
        #expect(sorted.rebuildable == rebuildable)
        #expect(sorted.precious == precious)
    }

    @Test func preciousIgnoredFilesKeepAWorktreeAndRebuildableOnesAreReported() async throws {
        let fixture = try await Fixture()
        try fixture.write(".context/\n*.egg-info/\n.astro/\n.ruff_cache/\n", to: ".gitignore", in: fixture.main)
        try await fixture.commit(fixture.main, "Ignore")
        try await fixture.repo.text("push", "-q", "origin", "main")
        let tree = try await fixture.worktree("home/.codex/worktrees/research/app", branch: "codex/research")
        for folder in [".context", "platform/archon.egg-info", "site/.astro", ".ruff_cache/0.15.22"] {
            try FileManager.default.createDirectory(
                at: tree.appending(path: folder), withIntermediateDirectories: true)
        }
        try fixture.write("findings\n", to: "notes.md", in: tree.appending(path: ".context"))
        try fixture.write(
            "Name: archon\n", to: "PKG-INFO", in: tree.appending(path: "platform/archon.egg-info"))
        try fixture.write("{}\n", to: "types.json", in: tree.appending(path: "site/.astro"))
        try fixture.write("*\n", to: ".gitignore", in: tree.appending(path: ".ruff_cache"))

        let context = fixture.context()
        let record = try await fixture.record(tree, context)
        #expect(record.precious == [".context/"])
        #expect(Set(record.rebuildable) == [".ruff_cache/", "platform/archon.egg-info/", "site/.astro/"])
        #expect(try await fixture.findings(fixture.landed, context).isEmpty)
        let report = try #require(try await fixture.findings(fixture.report, context).first)
        #expect(report.detail == "Kept: Ignored files: .context/. Created by Codex.")
        #expect(report.action.arguments == ["precious-ignored"])

        try FileManager.default.removeItem(at: tree.appending(path: ".context"))
        let later = fixture.context(days: 31)
        let finding = try #require(try await fixture.findings(fixture.landed, later).first)
        #expect(finding.detail.contains("also deletes rebuildable .ruff_cache/, platform/archon.egg-info/"))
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
