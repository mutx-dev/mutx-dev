import Foundation
import Testing

@testable import MUTXCore

@Suite(.attended) struct WorktreeCensusTests {
    private func checkout(_ fixture: TidyFixture) async throws -> Git {
        let git = Git(at: try fixture.folder("projects/app"))
        try await git.text("init", "-q", "--template=", "-b", "main")
        _ = try fixture.file("projects/app/src/main.txt")
        try await git.text("add", "src/main.txt")
        try await git.text("commit", "-qm", "Initial")
        try await git.text("update-ref", "refs/remotes/origin/main", "HEAD")
        return git
    }

    private func addWorktree(_ fixture: TidyFixture, _ git: Git) async throws -> URL {
        let parent = try fixture.folder("home/.codex/worktrees/task")
        let tree = parent.appending(path: "app", directoryHint: .isDirectory)
        try await git.text("worktree", "add", "-q", "-b", "topic", tree.path, "main")
        return tree
    }

    @Test func onlyAnOrdinaryPrimaryWithPositivelyAbsentRecordsCanSkipGit() async throws {
        let fixture = try TidyFixture()
        let git = try await checkout(fixture)
        let shared = try fixture.folder("shared")
        let survey = try await WorktreeCensus.survey(fixture.context(), shared: shared)
        let repository = try #require(survey.repositories.first)
        #expect(repository.needsVerification && repository.checkouts == [git.directory])
        #expect(survey.repositories.count == 1 && survey.skipped == 0 && survey.records.isEmpty)
        #expect(survey.prunable.isEmpty && survey.orphans.isEmpty)
        for marker in ["commondir", "gitdir", "config.worktree"] {
            let file = try fixture.file("projects/app/.git/" + marker)
            #expect(WorktreeCensus.standalone(git.directory) == nil)
            try FileManager.default.removeItem(at: file)
        }
        let admin = try fixture.folder("projects/app/.git/worktrees")
        #expect(WorktreeCensus.standalone(git.directory) == nil)
        try FileManager.default.removeItem(at: admin)
        try FileManager.default.createSymbolicLink(
            at: admin, withDestinationURL: fixture.root.appending(path: "missing"))
        #expect(WorktreeCensus.standalone(git.directory) == nil)
        let invalid = try fixture.folder("projects/incomplete")
        _ = try fixture.folder("projects/incomplete/.git")
        #expect(WorktreeCensus.standalone(invalid) == nil)
    }

    @Test func aPrimaryWithClaudeOrphansStillGetsTheNestedSearch() async throws {
        let fixture = try TidyFixture()
        let git = try await checkout(fixture)
        let shared = try fixture.folder("shared")
        let folder = try fixture.folder("projects/app/.claude/worktrees/leftover")
        _ = try fixture.file(
            "projects/app/.claude/worktrees/leftover/.git",
            "gitdir: \(git.directory.path)/.git/worktrees/missing\n")
        #expect(WorktreeCensus.standalone(git.directory) == nil)
        let survey = try await WorktreeCensus.survey(fixture.context(), shared: shared)
        #expect(survey.orphans.map(\.path) == [folder])
        #expect(survey.repositories.first?.needsVerification == false)
    }

    @Test func temporaryObjectsCheckNewlyLinkedGitUsersBeforeOfferingCleanup() async throws {
        let fixture = try TidyFixture()
        let git = try await checkout(fixture)
        let hint = try #require(WorktreeCensus.standalone(git.directory))
        let shared = try fixture.folder("shared")
        let linked = try await addWorktree(fixture, git)
        #expect(WorktreeCensus.standalone(git.directory) == nil)
        #expect(WorktreeCensus.standalone(linked) == nil)
        let full = try await WorktreeCensus.verified(hint)
        #expect(!full.needsVerification && full.checkouts == [git.directory, linked])
        let held = Liveness.Holder(pid: 8, name: "git", path: linked.path)
        let context = TidyContext(
            home: fixture.home, temporary: fixture.root, now: Date().addingTimeInterval(7200),
            liveness: Liveness(holders: [held], programs: ["git"], complete: true),
            policy: fixture.policy, projectFolders: [])
        #expect(GitTempObjectsRule.git(in: full, context)?.pid == held.pid)
        _ = try fixture.file("projects/app/.git/objects/pack/tmp_pack_incomplete")
        #expect(try await GitTempObjectsRule(shared: shared).findings(in: context).isEmpty)
    }

    @Test func aFailedTemporaryObjectCheckCanOnlyProduceAReport() async throws {
        let fixture = try TidyFixture()
        let git = try await checkout(fixture)
        _ = try fixture.file("projects/app/.git/objects/pack/tmp_pack_unverified")
        _ = try fixture.file("projects/app/.git/config", "[invalid Git configuration\n")
        let hint = try #require(WorktreeCensus.standalone(git.directory))
        await #expect(throws: Failure.self) { try await WorktreeCensus.verified(hint) }
        let rule = GitTempObjectsRule(shared: try fixture.folder("shared"))
        let context = TidyContext(
            home: fixture.home, temporary: fixture.root, now: Date().addingTimeInterval(7200),
            liveness: Liveness(holders: [], programs: [], complete: true),
            policy: fixture.policy, projectFolders: [])
        let findings = try await rule.findings(in: context)
        #expect(findings.count == 1 && findings.first?.action.kind == .report)
        #expect(findings.first?.path == nil)
    }

    @Test func aDetachedRemoteTipHasNoDetachedOrUnpushedCommits() async throws {
        let fixture = try TidyFixture()
        let git = try await checkout(fixture)
        let tree = try fixture.folder("home/.codex/worktrees/task").appending(path: "app")
        try await git.text("worktree", "add", "-q", "--detach", tree.path, "main")
        let record = try await WorktreeCensus.record(at: tree, fixture.context())
        #expect(record.branch == nil && record.unpushed == 0)
        #expect(!record.holds.contains { $0.kind == .detached || $0.kind == .unpushed })
    }

    @Test(arguments: ["sha1", "sha256"])
    func blobIDsMatchGitHashObject(_ format: String) async throws {
        let fixture = try TidyFixture()
        let git = Git(at: try fixture.folder("repo"))
        try await git.text("init", "-q", "--template=", "--object-format=\(format)")
        for text in ["", "line\n", "no newline", String(repeating: "x\n", count: 50_000)] {
            let data = Data(text.utf8)
            let hashed = try await git.run(["hash-object", "--no-filters", "--stdin"], input: data)
            let id = String(decoding: hashed.out, as: UTF8.self).trimmingCharacters(in: .newlines)
            #expect(id.isObjectID && WorktreeCensus.blobID(data, like: id) == id)
        }
    }

    @Test func onlySecretsGitListsAsIgnoredKeepAWorktree() async throws {
        let fixture = try TidyFixture()
        let git = try await checkout(fixture)
        _ = try fixture.file("projects/app/.gitignore", ".build/\nnode_modules/\nbuild/\n.env.production\n")
        _ = try fixture.file("projects/app/src/.env.example", "")
        try await git.text("add", ".gitignore", "src/.env.example")
        try await git.text("commit", "-qm", "Ignore build output")
        let tree = try await addWorktree(fixture, git)
        let context = fixture.context()
        let before = try await WorktreeCensus.record(at: tree, context)
        #expect(!before.holds.contains { $0.kind == .protected })
        let base = "home/.codex/worktrees/task/app/"
        // Packages ship certificates and sample keys; those don't keep the worktree.
        for file in ["node_modules/pkg/.hidden/.env.local", ".build/checkouts/pkg/key.pem"] {
            _ = try fixture.file(base + file, "")
        }
        let packaged = try await WorktreeCensus.record(at: tree, context)
        #expect(!packaged.dirty && packaged.holds.isEmpty)
        // A secret Git lists as ignored keeps it. Inside an ignored folder it goes to the Trash with the folder.
        _ = try fixture.file(base + "build/release.env", "")
        _ = try fixture.file(base + ".env.production", "")
        let held = try await WorktreeCensus.record(at: tree, context)
        #expect(!held.dirty && held.precious == [".env.production"])
        #expect(held.holds.contains { $0.kind == .precious })

        for folder in ["node_modules/", ".build/", "build/", ".env.production"] {
            try FileManager.default.removeItem(at: tree.appending(path: folder))
        }
        // A committed secret is in Git already.
        _ = try fixture.file(base + "src/credentials.json", "")
        try await Git(at: tree).text("add", "--force", "src/credentials.json")
        try await Git(at: tree).text("commit", "-qm", "Fixture")
        let tracked = try await WorktreeCensus.record(at: tree, context)
        #expect(!tracked.dirty && tracked.precious.isEmpty)
        #expect(!tracked.holds.contains { $0.kind == .protected || $0.kind == .precious })
    }

    @Test(arguments: [false, true])
    func surveyUsesTheBoundIndexButRevalidationAlwaysWalksTheDisk(resident: Bool) async throws {
        let fixture = try TidyFixture()
        let git = try await checkout(fixture)
        let tree = try await addWorktree(fixture, git)
        let scope = DiskIndexScope(root: fixture.home, fullDiskAccess: true)
        let index = try DiskIndex.build(scope, volume: "", cursor: 0, created: Date())
        let writer = SharedIndexWriter(directory: fixture.support, scope: scope)
        defer { writer.retire() }
        var snapshot: SharedIndex?
        if resident {
            _ = try writer.publish(index, touched: nil, cursor: 0, uncertain: false)
            snapshot = SharedIndex.open(in: fixture.support)
            try #require(snapshot != nil)
        }

        // Make the two measurements distinguishable without changing the worktree directory's identity.
        let indexed = try #require(index.walk(tree, limit: .max)?.bytes)
        try Data(repeating: 3, count: 160_000).write(to: tree.appending(path: "src/main.txt"))
        let actual = TreeStats.measure(tree).bytes
        try #require(actual > indexed)
        let context = fixture.context()
        let shared = try fixture.folder("shared")
        try await DiskIndex.$current.withValue(resident ? nil : index) {
            try await SharedIndex.$current.withValue(snapshot) {
                let survey = try await WorktreeCensus.survey(context, shared: shared)
                let record = try #require(survey.records.first { $0.path == tree })
                #expect(record.bytes == indexed)
                #expect(record.dirty)
                let fresh = try await WorktreeCensus.record(at: tree, context, shared: shared)
                #expect(fresh.bytes == actual && fresh.dirty)
            }
        }
    }

    @Test(arguments: ["refs/remotes/second", "refs/other/tracking"])
    func keepsDistinctBaseTipsAndChecksNonOriginUpstreams(_ namespace: String) async throws {
        let fixture = try TidyFixture()
        let git = try await checkout(fixture)
        let common = git.directory.appending(path: ".git", directoryHint: .isDirectory)
        #expect(try await WorktreeCensus.load(common).bases.isEmpty)
        let tree = try await addWorktree(fixture, git)
        try await git.text("config", "remote.second.fetch", "+refs/heads/*:\(namespace)/*")
        try await git.text("config", "branch.topic.remote", "second")
        try await git.text("config", "branch.topic.merge", "refs/heads/topic")
        try await git.text("update-ref", "\(namespace)/topic", "HEAD")
        let equal = try await WorktreeCensus.load(common)
        #expect(equal.bases.map(\.name) == ["origin/main"])
        #expect(equal.gone.isEmpty)

        try await git.text("update-ref", "-d", "\(namespace)/topic")
        try await Git(at: tree).text("commit", "-qm", "No change", "--allow-empty")
        let empty = try await WorktreeCensus.record(at: tree, fixture.context())
        #expect(empty.upstreamGone && empty.landed && empty.base == "origin/main")

        try Data("new content".utf8).write(to: tree.appending(path: "src/main.txt"))
        try await Git(at: tree).text("commit", "-qam", "Local change")
        let ahead = try await WorktreeCensus.record(at: tree, fixture.context())
        #expect(!ahead.landed)
        try await git.text("merge", "-q", "--ff-only", "topic")
        let advanced = try await WorktreeCensus.load(common)
        #expect(advanced.bases.map(\.name) == ["origin/main", "main"])
        let landed = try await WorktreeCensus.record(at: tree, fixture.context())
        #expect(landed.landed && landed.base == "main")
    }
}
