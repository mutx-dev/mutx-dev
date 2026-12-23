import Foundation
import Testing

@testable import MUTXCore

/// The only transport enabled here is a local clone between two disposable directories.
struct AuditFixture {
    let files: TidyFixture
    let root: URL
    let git: Git

    init() async throws {
        let files = try TidyFixture()
        let source = try files.folder("source")
        let repository = Git(at: source)
        try await repository.text("init", "-q", "--template=", "-b", "release")
        _ = try files.file("source/.gitignore", ".env*\nignored*/\n*.cache\n")
        _ = try files.file("source/nested/kept.txt", "original\n")
        try await repository.text("add", "--all")
        try await repository.text("commit", "-qm", "Initial")
        try await repository.text("branch", "topic")
        try await repository.text("tag", "-a", "v1", "-m", "First release")
        _ = try files.file("source/with spaces.md")
        try await repository.text("add", "--all")
        try await repository.text("commit", "-qm", "Second")

        let root = files.root.appending(path: "checkout")
        var local = Git(at: files.root)
        local.extra["GIT_ALLOW_PROTOCOL"] = "file"
        try await local.text("clone", "-q", "--no-local", "--", source.path, root.path)
        let git = Git(at: root)
        try await git.text("remote", "set-url", "origin", "https://github.com/acme/demo.git")
        self.files = files
        self.git = git
        self.root = root
    }

    func syncHead() async throws {
        try await git.text("update-ref", "refs/remotes/origin/release", "HEAD")
    }

    func refuses() async throws {
        do {
            _ = try await RepositoryAudit.inspect(root)
            Issue.record("Admitted a checkout containing local data.")
        } catch let failure as Failure {
            let reason = try #require(failure.errorDescription)
            #expect(!reason.isEmpty)
            #expect(!reason.contains("private-marker"))
            #expect(!reason.contains(files.root.path))
        }
    }
}

@Suite(.serialized, .attended) struct RepositoryAuditTests {
    @Test func ordinaryCloneRequiresExactBranchAndUnpeeledTagTipsWithoutWriting() async throws {
        let f = try await AuditFixture()
        let head = try await f.git.text("rev-parse", "HEAD")
        let topic = try await f.git.text("rev-parse", "HEAD^")
        let tag = try await f.git.text("rev-parse", "refs/tags/v1")
        let index = f.root.appending(path: ".git/index")
        let before = try Fingerprint.of(index)
        let bytes = try Data(contentsOf: index)
        let proof = try await RepositoryAudit.inspect(f.root)
        #expect(proof.owner == "acme")
        #expect(proof.name == "demo")
        #expect(proof.branch == "release")
        #expect(proof.head == head)
        #expect(
            proof.requiredRefs == [
                "refs/heads/release": head, "refs/heads/topic": topic, "refs/tags/v1": tag,
            ])
        #expect(tag != topic)
        try Fingerprint.verify(index, before)
        #expect(try Data(contentsOf: index) == bytes)
        #expect(!FileManager.default.fileExists(atPath: f.root.appending(path: ".git/index.lock").path))
    }

    @Test func ordinaryFetchAndCommittedMessageAreRedundantButDraftIsPrivate() async throws {
        let f = try await AuditFixture()
        try await f.git.text("remote", "set-url", "origin", "git@github.com:acme/demo.git")
        try await f.git.text("commit", "-qm", "Already on origin", "--allow-empty")
        try await f.syncHead()
        let head = try await f.git.text("rev-parse", "HEAD")
        let topic = try await f.git.text("rev-parse", "origin/topic")
        _ = try f.files.file("checkout/.git/ORIG_HEAD", topic + "\n")
        _ = try f.files.file(
            "checkout/.git/FETCH_HEAD",
            "\(head)\t\tbranch 'release' of github.com:acme/demo\n"
                + "\(topic)\tnot-for-merge\tbranch 'topic' of github.com:acme/demo\n")
        let proof = try await RepositoryAudit.inspect(f.root)
        #expect(proof.head == head)
        _ = try f.files.file("checkout/.git/COMMIT_EDITMSG", "private-marker\n")
        try await f.refuses()
    }

    @Test(arguments: [
        "nested/.env.production", "nested/ignored-folder/.env", "nested/ignored-folder/private-marker",
        "nested/private-marker.cache", "nested/private-marker", "ignored-empty/",
    ])
    func everyUntrackedItemBlocksEvenWhenIgnored(_ name: String) async throws {
        let f = try await AuditFixture()
        if name.hasSuffix("/") {
            _ = try f.files.folder("checkout/" + name)
        } else {
            _ = try f.files.file("checkout/" + name, "private-marker")
        }
        try await f.refuses()
    }

    @Test(arguments: ["edited", "staged", "--assume-unchanged", "--skip-worktree"])
    func detectsChangedFilesAndHiddenIndexFlags(_ change: String) async throws {
        let f = try await AuditFixture()
        let path = "nested/kept.txt"
        if change.hasPrefix("--") { try await f.git.text("update-index", change, "--", path) }
        _ = try f.files.file("checkout/" + path, "replaced\n")
        if change == "staged" { try await f.git.text("add", "--", path) }
        try await f.refuses()
    }

    @Test(arguments: ["extra branch", "spare ref", "stash", "ahead", "reset", "dangling", "missing worktree"])
    func keepsLocalRecoveryData(_ state: String) async throws {
        let f = try await AuditFixture()
        switch state {
        case "extra branch": try await f.git.text("branch", "private-marker")
        case "spare ref": try await f.git.text("update-ref", "refs/notes/private-marker", "HEAD")
        case "stash":
            _ = try f.files.file("checkout/with spaces.md", "local")
            try await f.git.text("stash", "push", "-q")
        case "ahead", "reset":
            try await f.git.text("commit", "-qm", "Unpublished", "--allow-empty")
            if state == "reset" {
                try await f.git.text("reset", "--hard", "HEAD^")
                // Leave only the reflog and unreachable object as evidence.
                for name in ["ORIG_HEAD", "COMMIT_EDITMSG"] {
                    try FileManager.default.removeItem(at: f.root.appending(path: ".git/" + name))
                }
            }
        case "dangling":
            _ = try await f.git.bytes(["hash-object", "-w", "--stdin"], input: Data("local".utf8))
        default:
            let side = f.files.root.appending(path: "side")
            try await f.git.text("worktree", "add", "-q", "--detach", side.path)
            try FileManager.default.removeItem(at: side)
        }
        try await f.refuses()
    }

    @Test(arguments: [
        ".git/hooks/pre-commit", ".git/hooks/pre-commit.sample", ".git/info/exclude", ".git/notes",
        ".git/objects/info/alternates", ".git/shallow", ".git/MERGE_HEAD", ".git/index.lock",
        ".git/FETCH_HEAD", ".git/ORIG_HEAD", ".git/lfs/objects/private-marker",
    ])
    func rejectsLocalMetadataAndIncompleteOperations(_ path: String) async throws {
        let f = try await AuditFixture()
        _ = try f.files.file("checkout/" + path, "private-marker\n")
        try await f.refuses()
    }

    @Test(arguments: [
        "https://private-marker@github.com/acme/demo.git", "https://github.com.evil.invalid/acme/demo.git",
        "https://github.com/acme/demo.git?private-marker", "file:///private-marker",
    ])
    func neverEchoesAnUnsupportedOrCredentialedOrigin(_ remote: String) async throws {
        let f = try await AuditFixture()
        try await f.git.text("remote", "set-url", "origin", remote)
        try await f.refuses()
    }

    @Test(arguments: ["extra remote", "local setting", "alternate upstream", "filter"])
    func doesNotTrustCustomGitConfiguration(_ change: String) async throws {
        let f = try await AuditFixture()
        let marker = f.files.root.appending(path: "filter-ran")
        switch change {
        case "extra remote": try await f.git.text("remote", "add", "other", "https://github.com/acme/demo")
        case "local setting": try await f.git.text("config", "user.name", "private-marker")
        case "alternate upstream":
            try await f.git.text("branch", "--set-upstream-to=origin/topic")
        default:
            try await f.git.text("config", "filter.custom.clean", "touch '\(marker.path)'")
            _ = try f.files.file("checkout/.gitattributes", "*.md filter=custom\n")
        }
        try await f.refuses()
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test(arguments: ["nested/.env.local", ".gitmodules", ".gitattributes", "asset.dat"])
    func refusesPrivateFilesSubmodulesAndLFSInCommittedTree(_ path: String) async throws {
        let f = try await AuditFixture()
        let content =
            path == ".gitattributes"
            ? "*.dat filter=lfs\n"
            : path == "asset.dat" ? "version https://git-lfs.github.com/spec/v1\n" : "private-marker\n"
        _ = try f.files.file("checkout/" + path, content)
        try await f.git.text("add", "--force", "--", path)
        try await f.git.text("commit", "-qm", "Tracked fixture")
        try await f.syncHead()
        try await f.refuses()
    }
}
