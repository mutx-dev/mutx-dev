import Foundation
import Testing
@testable import MUTXCore

@Suite(.serialized, .attended) struct GitHubTests {
    @Test func validatesOwnerAndRepositoryNames() throws {
        for name in ["Owner/one.two", "art-ist/.github", "owner/repo_name"] {
            let repo = try #require(GitHubRepo.components(of: name))
            #expect(repo.owner + "/" + repo.name == name)
        }
        for name in ["../repo", "a/..", "a/.Git", "a/b/c", "a/%2F", "a/b\u{0}c", "a//b", "a/$(pwd)"] {
            #expect(GitHubRepo.components(of: name) == nil)
        }
    }

    @Test func readsOnlySupportedGitHubOriginsFromLocalConfiguration() async throws {
        let fixture = try await AuditFixture()
        for origin in [
            "git@github.com:Owner/one.two.git", "ssh://git@github.com/Owner/one.two",
            "https://github.com/Owner/one.two.git",
        ] {
            try await fixture.git.text("remote", "set-url", "origin", origin)
            let audit = try await RepositoryAudit.inspect(fixture.root)
            #expect(audit.owner == "Owner")
            #expect(audit.name == "one.two")
        }
        for origin in [
            "ssh://git@github.com:22/Owner/Repo.git", "https://user:private-marker@github.com/Owner/Repo.git",
            "https://github.com.evil.example/Owner/Repo.git", "https://github.com/Owner/Repo/extra",
            "git@internal.example:Owner/Repo.git", "https://github.com/Owner/.git.git",
        ] {
            try await fixture.git.text("remote", "set-url", "origin", origin)
            try await fixture.refuses()
        }
    }

    @Test(arguments: [40, 64])
    func malformedObjectIDsInvalidateTheWholeAdvertisement(_ length: Int) throws {
        let tip = String(repeating: "a", count: length)
        let required = ["refs/heads/main": tip]
        let main = "\(tip)\trefs/heads/main\n"
        try GitHub.verifyReferences(required, in: main)
        for malformed in [String(tip.dropLast()), "x" + tip.dropFirst()] {
            #expect(throws: Failure.self) {
                try GitHub.verifyReferences(required, in: main + "\(malformed)\trefs/heads/other\n")
            }
        }
    }

    @Test func refusesLinksAndDanglingLinksInTheCheckout() async throws {
        let fixture = try await AuditFixture()
        let link = fixture.root.appending(path: "linked")
        for destination in [fixture.files.root, fixture.files.root.appending(path: "missing")] {
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: destination.path)
            try await fixture.refuses()
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == destination.path)
            try FileManager.default.removeItem(at: link)
        }
    }
}
