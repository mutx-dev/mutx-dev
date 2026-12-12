import Foundation
import Testing
@testable import MUTXCore

struct GitHubTests {
    private let repo = GitHubRepo(fullName: "Studio/Soundcheck", isPrivate: true, archived: false)

    private func catalog(_ script: String) async throws -> [GitHubRepo] {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let cli = scratch.url.appendingPathComponent("fake gh")
        try Data("#!/bin/sh\nset -eu\n\(script)\n".utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        return try await GitHub.repositories(using: cli.path)
    }

    @Test func listsAccessibleRepositoriesWithoutPromptsOrDuplicateIDs() async throws {
        let results = try await catalog(
            #"""
            test "$1 $2 $3 $4 $5" = "api --hostname github.com --paginate --jq"
            test "$7" = 'user/repos?per_page=100&sort=full_name'
            test "$GH_PROMPT_DISABLED" = 1
            test "$GH_TELEMETRY" = 0
            test -z "${GH_TOKEN-}${GITHUB_TOKEN-}"
            printf 'Studio/Soundcheck\ttrue\tfalse\n'
            printf 'studio/soundcheck\ttrue\tfalse\n'
            printf 'art-ist/.github\tfalse\ttrue\n'
            """#)
        #expect(results == [repo, GitHubRepo(fullName: "art-ist/.github", isPrivate: false, archived: true)])
        #expect(results.map(\.id) == ["studio/soundcheck", "art-ist/.github"])
    }

    @Test func rejectsIncompleteListsAndKeepsDiagnosticsPrivate() async throws {
        for (command, hint) in [
            ("echo private-text >&2; exit 4", "gh auth login"),
            ("echo 'private-text (HTTP 401)' >&2; exit 1", "gh auth login"),
            ("echo private-text >&2; exit 1", "connection"),
            (#"printf 'Studio/Soundcheck\ttrue\tfalse\nprivate-text'"#, "complete"),
            ("/usr/bin/head -c 2097153 /dev/zero", "complete"),
        ] {
            do {
                _ = try await catalog(command)
                Issue.record("Expected a catalog error")
            } catch {
                #expect(error.localizedDescription.contains(hint))
                #expect(!error.localizedDescription.contains("private-text"))
            }
        }
    }

    @Test func publishesARealCheckoutAndNeverReusesAnExistingDestination() async throws {
        let scratch = try Scratch()
        let example = try await Example()
        defer { withExtendedLifetime((scratch, example)) {} }
        let root = scratch.url.resolvingSymlinksInPath()
        let folder = try await GitHub.checkout(repo, into: root) { temporary in
            var git = Git(at: temporary)
            git.extra["GIT_ALLOW_PROTOCOL"] = "file"
            try await git.text(
                "clone", "--quiet", "--template=", "--no-local", "--", example.folder.path, "checkout")
        }
        #expect(folder.path == root.appendingPathComponent(repo.fullName).path)
        let head = try await Git(at: example.folder).text("rev-parse", "HEAD")
        #expect(try await Git(at: folder).text("rev-parse", "HEAD") == head)
        let local = folder.appendingPathComponent("notes")
        try Data("keep".utf8).write(to: local)
        await #expect(throws: Failure.self) {
            try await GitHub.checkout(repo, into: root) { _ in Issue.record("Tried to clone again") }
        }
        #expect(try Data(contentsOf: local) == Data("keep".utf8))
    }

    @Test func refusesUnsafeNamesAndSymbolicLinksBeforeCloning() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let root = scratch.url.resolvingSymlinksInPath()
        for name in ["../repo", "a/..", "a/.Git", "a/b/c", "a/%2F", "a/b\u{0}c", "a//b", "a/$(pwd)"] {
            let bad = GitHubRepo(fullName: name, isPrivate: false, archived: false)
            await #expect(throws: Failure.self) {
                try await GitHub.checkout(bad, into: root) { _ in Issue.record("Accepted an unsafe name") }
            }
        }
        let files = FileManager.default
        let owner = root.appendingPathComponent("Studio")
        try files.createSymbolicLink(at: owner, withDestinationURL: root)
        for directory in [root, owner] {
            await #expect(throws: Failure.self) {
                try await GitHub.checkout(repo, into: directory) { _ in Issue.record("Followed a symlink") }
            }
        }
        try files.removeItem(at: owner)
        try files.createDirectory(at: owner, withIntermediateDirectories: false)
        let target = root.appendingPathComponent(repo.fullName)
        let missing = root.appendingPathComponent("missing")
        try files.createSymbolicLink(at: target, withDestinationURL: missing)
        await #expect(throws: Failure.self) {
            try await GitHub.checkout(repo, into: root) { _ in Issue.record("Replaced a dangling symlink") }
        }
        #expect(try files.destinationOfSymbolicLink(atPath: target.path) == missing.path)
    }

    @Test func handlesCancellationAndADestinationCreatedDuringClone() async throws {
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let root = scratch.url.resolvingSymlinksInPath()
        let files = FileManager.default
        let target = root.appendingPathComponent(repo.fullName)
        await #expect(throws: CancellationError.self) {
            try await GitHub.checkout(repo, into: root) { _ in throw CancellationError() }
        }
        #expect(!files.fileExists(atPath: target.path))
        await #expect(throws: Failure.self) {
            try await GitHub.checkout(repo, into: root) { temporary in
                let staged = temporary.appendingPathComponent("checkout")
                try files.createDirectory(at: staged, withIntermediateDirectories: false)
                try Data().write(to: staged.appendingPathComponent("should-not-appear"))
                try files.createDirectory(at: target, withIntermediateDirectories: true)
            }
        }
        #expect(try files.contentsOfDirectory(atPath: target.path).isEmpty)
    }
}
