import Foundation
import Testing

@testable import MUTXCore

@Suite(.attended) struct GitObjectRulesTests {
    /// A home, a project folder with one repository and the temporary objects a killed fetch would leave.
    private final class Fixture: Sendable {
        let root = StorageLocation.physical(URL.temporaryDirectory).appending(
            path: "MUTX-objects-\(UUID().uuidString)", directoryHint: .isDirectory)
        var main: URL { root.appending(path: "projects/app", directoryHint: .isDirectory) }
        var objects: URL { main.appending(path: ".git/objects", directoryHint: .isDirectory) }
        var quarantine: URL {
            objects.appending(path: "tmp_objdir-incoming-Ab12Cd", directoryHint: .isDirectory)
        }
        var pack: URL { objects.appending(path: "pack/tmp_pack_Xy34Zw") }
        var index: URL { objects.appending(path: "pack/tmp_idx_Xy34Zw") }
        let rule: GitTempObjectsRule

        init() async throws {
            rule = GitTempObjectsRule(shared: root.appending(path: "tmp", directoryHint: .isDirectory))
            for folder in ["home", "tmp", "T", "projects/app"] {
                try FileManager.default.createDirectory(
                    at: root.appending(path: folder), withIntermediateDirectories: true)
            }
            let git = Git(at: root.appending(path: "projects/app"))
            try await git.text("init", "-q", "--template=", "-b", "main")
            try Data("one\n".utf8).write(to: main.appending(path: "notes"))
            try await git.text("add", "-A")
            try await git.text("commit", "-qm", "Initial")
            try FileManager.default.createDirectory(
                at: quarantine.appending(path: "ab"), withIntermediateDirectories: true)
            try Data(count: 8192).write(to: quarantine.appending(path: "ab/cdef"))
            try FileManager.default.createDirectory(
                at: objects.appending(path: "pack"), withIntermediateDirectories: true)
            try Data(count: 65536).write(to: pack)
            try Data(count: 4096).write(to: index)
            // Look-alikes that never count: a real pack, a folder named like a pack and a symbolic link.
            try Data(count: 4096).write(to: objects.appending(path: "pack/pack-0123.pack"))
            try FileManager.default.createDirectory(
                at: objects.appending(path: "pack/tmp_pack_folder"), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                at: objects.appending(path: "pack/tmp_pack_link"), withDestinationURL: pack)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func context(hours: Double = 2, holders: [Liveness.Holder] = []) -> TidyContext {
            TidyContext(
                home: root.appending(path: "home", directoryHint: .isDirectory),
                temporary: root.appending(path: "T"), now: Date().addingTimeInterval(hours * 3600),
                liveness: Liveness(holders: holders, programs: Set(holders.map(\.name)), complete: true),
                policy: TidyPolicy(), projectFolders: [root.appending(path: "projects")])
        }
    }

    @Test func leftoverTemporaryObjectsAreRegenerableAfterAnHour() async throws {
        let fixture = try await Fixture()
        #expect(fixture.rule.safety == .regenerable && fixture.rule.defaultHours == 1)
        #expect(TidyPolicy().mode(for: fixture.rule) == .automatic)
        #expect(TidyEngine.rule("git-temp-objects") != nil)

        let context = fixture.context()
        let findings = try await fixture.rule.findings(in: context)
        #expect(findings.map(\.path) == [fixture.quarantine.path, fixture.index.path, fixture.pack.path])
        #expect(
            findings.map(\.title) == [
                "Quarantine folder in app", "Partial pack index in app", "Partial pack in app",
            ])
        #expect(findings.allSatisfy { $0.action == .trash && $0.owner == "Git" && $0.bytes > 0 })
        #expect(findings[2].bytes >= 65536)
        #expect(Set(fixture.rule.territory(in: context).map(\.path)) == Set(findings.compactMap(\.path)))
        for finding in findings { try await fixture.rule.revalidate(finding, in: context) }

        #expect(try await fixture.rule.findings(in: fixture.context(hours: 0)).isEmpty)
    }

    @Test func aGitProcessInTheRepositoryOrAHolderKeepsThem() async throws {
        let fixture = try await Fixture()
        let fetching = Liveness.Holder(pid: 7, name: "git-remote-https", path: fixture.main.path)
        #expect(try await fixture.rule.findings(in: fixture.context(holders: [fetching])).isEmpty)
        let gc = Liveness.Holder(pid: 8, name: "git", path: fixture.objects.appending(path: "pack").path)
        #expect(try await fixture.rule.findings(in: fixture.context(hours: 3, holders: [gc])).isEmpty)

        // Another program in the checkout doesn't matter; one holding the file itself does.
        let editor = Liveness.Holder(pid: 9, name: "node", path: fixture.main.path)
        let open = Liveness.Holder(pid: 10, name: "node", path: fixture.pack.path)
        let findings = try await fixture.rule.findings(in: fixture.context(hours: 4, holders: [editor, open]))
        #expect(findings.map(\.path) == [fixture.quarantine.path, fixture.index.path])

        let finding = try #require(findings.first)
        let busy = fixture.context(
            hours: 4, holders: [Liveness.Holder(pid: 11, name: "git", path: fixture.main.path)])
        await #expect(throws: Failure.self) { try await fixture.rule.revalidate(finding, in: busy) }
    }

    @Test func revalidateRefusesOnceGitWritesAgain() async throws {
        let fixture = try await Fixture()
        let context = fixture.context()
        let finding = try #require(
            try await fixture.rule.findings(in: context).first { $0.path == fixture.pack.path })
        try await fixture.rule.revalidate(finding, in: context)
        let handle = try FileHandle(forWritingTo: fixture.pack)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(count: 16))
        try handle.close()
        await #expect(throws: Failure.self) { try await fixture.rule.revalidate(finding, in: context) }
    }
}
