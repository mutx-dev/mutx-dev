import Darwin
import Foundation
import Testing

@testable import MUTXCore

@Suite(.attended) struct AreaRulesTests {
    /// A disposable home and temporary folder under `$TMPDIR/mutx-tests`, removed even when a test fails.
    private final class Fixture {
        let base: URL
        var home: URL { base.appending(path: "home", directoryHint: .isDirectory) }

        init() throws {
            base = try TestScratch.folder()
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: base.appending(path: "T"), withIntermediateDirectories: true)
        }

        deinit { TestScratch.remove(base) }

        /// Writes `size` bytes, or `text`, at a path relative to home.
        @discardableResult
        func file(_ path: String, size: Int = 4_096, text: String? = nil) throws -> URL {
            let url = home.appending(path: path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (text.map { Data($0.utf8) } ?? Data(repeating: 7, count: size)).write(to: url)
            return url
        }

        func url(_ path: String) -> URL { home.appending(path: path) }

        /// `days` after now, so files written by the test look that old.
        func context(days: Double, programs: Set<String> = []) -> TidyContext {
            TidyContext(
                home: home, temporary: base.appending(path: "T"), now: Date().addingTimeInterval(days * 86_400),
                liveness: Liveness(holders: [], programs: programs, complete: true), policy: TidyPolicy(),
                projectFolders: [])
        }
    }

    @Test func idleAppCachesQualifyOnlyWhileTheAppIsClosed() async throws {
        let f = try Fixture()
        try f.file("Library/Application Support/Codex/Code Cache/js/a", size: 50_000)
        try f.file("Library/Application Support/Codex/Local Storage/leveldb/b")
        try f.file("Library/Caches/typescript/5.9/node_modules/x")
        let code = f.url("Library/Application Support/Codex/Code Cache").path
        let typescript = f.url("Library/Caches/typescript").path
        let rule = IdleCacheRule.appCaches
        #expect(rule.safety == .regenerable && rule.defaultMode == .automatic)
        let territory = rule.territory(in: f.context(days: 0)).map(\.path)
        #expect(territory.contains(code) && !territory.contains { $0.hasSuffix("/Local Storage") })

        #expect(try await rule.findings(in: f.context(days: 0)).isEmpty)
        let later = f.context(days: 8)
        let found = try await rule.findings(in: later)
        #expect(Set(found.compactMap(\.path)) == [code, typescript])
        #expect(found.allSatisfy { $0.action == .trash && $0.bytes > 0 })
        let open = try await rule.findings(in: f.context(days: 8, programs: ["Codex"]))
        #expect(open.compactMap(\.path) == [typescript])

        let finding = try #require(found.first { $0.path == code })
        try await rule.revalidate(finding, in: later)
        try f.file("Library/Application Support/Codex/Code Cache/new")
        await #expect(throws: Failure.self) { try await rule.revalidate(finding, in: later) }
    }

    @Test func downloadCachesWaitAMonthAndNeedReview() async throws {
        let f = try Fixture()
        try f.file("Library/Caches/pipx/a/b", size: 20_000)
        let rule = IdleCacheRule.downloadCaches
        #expect(rule.safety == .recoverable && rule.defaultMode == .review)
        #expect(try await rule.findings(in: f.context(days: 10)).isEmpty)
        let found = try await rule.findings(in: f.context(days: 31))
        #expect(found.compactMap(\.path) == [f.url("Library/Caches/pipx").path])
        #expect(found.first?.owner == "pipx")
    }

    @Test func eachEntryOfAProjectContextFolderIsItsOwnTrashItem() async throws {
        let f = try Fixture()
        try f.file("Repos/archon/.context/research/notes.bin", size: 2 << 20)
        try f.file("Repos/archon/.context/handoff.mp4", size: 2 << 20)
        try f.file("Repos/archon/.context/tiny.md")
        try f.file("Repos/archon/src/big.bin", size: 2 << 20)
        let base = f.context(days: 0)
        let context = TidyContext(
            home: base.home, temporary: base.temporary, now: base.now, liveness: base.liveness,
            policy: base.policy,
            projectFolders: [f.home.appending(path: "Repos/archon")])
        let rule = ProjectContextRule()
        let found = try await rule.findings(in: context)
        #expect(found.map(\.title).sorted() == ["archon: handoff.mp4", "archon: research"])
        #expect(found.allSatisfy { $0.action == .trash && $0.owner == "archon" })
        for item in found { try await rule.revalidate(item, in: context) }
        var outside = try #require(found.first)
        outside = TidyFinding(
            rule: outside.rule, path: f.home.appending(path: "Repos/archon/src/big.bin").path, title: "x",
            detail: "", bytes: 1, lastActivity: nil, owner: nil, action: .trash,
            fingerprint: outside.fingerprint)
        await #expect(throws: Failure.self) { try await rule.revalidate(outside, in: context) }
    }

    @Test func oldRendersAreOfferedOnlyWhenNamedIdleAndOutsideGit() async throws {
        let f = try Fixture()
        let mb = 1 << 20
        let frames = try f.file("Repos/film/scratch/cut/frames/0001.png", size: 2 * mb)
        try f.file("Repos/film/scratch/cut/assemble.py", text: "print(1)")
        let draft = try f.file("Repos/film/Archive/Screening/v1.mov", size: 2 * mb)
        try f.file("Repos/film/footage/camera.mov", size: 2 * mb)
        try f.file("Repos/film/scratch/tiny/a.mov")
        try f.file("Repos/film/scratch/final-16x9/film.mov", size: 2 * mb)
        try f.file("Repos/film/output/Film master.mov", size: 2 * mb)
        // A linked worktree's files are the worktree rules' business.
        try f.file("Repos/film/other/.git", text: "gitdir: elsewhere")
        try f.file("Repos/film/other/renders/a.mov", size: 2 * mb)
        try f.file("Repos/film/scratch/app/package.json", text: "{}")
        let own = try f.file("Repos/film/scratch/app/demo.mov", size: 2 * mb)
        func context(_ days: Double) -> TidyContext {
            let base = f.context(days: days)
            return TidyContext(
                home: base.home, temporary: base.temporary, now: base.now, liveness: base.liveness,
                policy: base.policy, projectFolders: [f.url("Repos/film")])
        }
        let nested = TidyContext(
            home: f.home, temporary: f.home, now: Date(), liveness: context(4).liveness, policy: TidyPolicy(),
            projectFolders: ["Repos/film/scratch", "Repos/film-two", "Repos/film", "Repos/film"].map(f.url))
        #expect(
            ProjectRendersRule.roots(in: nested).map(\.path) == [
                StorageLocation.physical(f.url("Repos/film-two")).path,
                StorageLocation.physical(f.url("Repos/film")).path,
            ])
        let rule = ProjectRendersRule(minimumBytes: Int64(mb))
        #expect(try await rule.findings(in: context(1)).isEmpty)
        let found = try await rule.findings(in: context(4))
        #expect(
            Set(found.compactMap(\.path)) == [
                frames.deletingLastPathComponent().path,
                draft.deletingLastPathComponent().deletingLastPathComponent().path, own.path,
            ])
        #expect(found.allSatisfy { $0.action == .trash })
        #expect(rule.safety == .irreplaceable && rule.defaultMode == .review)
        #expect(NukeLevel.moab.includes(rule.id) && !NukeLevel.deep.includes(rule.id))
        for item in found { try await rule.revalidate(item, in: context(4)) }

        // Git's own files stay: only what the checkout ignores is a leftover.
        let repository = f.url("Repos/film")
        _ = try await Git(at: repository).run(["init", "-q"], timeout: 20)
        _ = try await Git(at: repository).run(
            [
                "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "--allow-empty",
                "-m",
                "start",
            ], timeout: 20)
        #expect(try await rule.findings(in: context(4)).isEmpty)
        try f.file("Repos/film/.gitignore", text: "scratch/\n")
        let ignored = try await rule.findings(in: context(4))
        #expect(ignored.compactMap(\.path) == [frames.deletingLastPathComponent().path])
    }

    @Test func modelsAndOldToolchainsCanBeReviewedForTheTrash() async throws {
        let f = try Fixture()
        let model = try f.file(".lmstudio/models/pub/model-a/weights.gguf", size: 2 << 20)
        try f.file(".lmstudio/models/pub/model-b/weights.gguf", size: 1_000)
        try f.file(".rustup/settings.toml", text: "version = \"12\"\ndefault_toolchain = \"stable-aarch64\"\n")
        try f.file(".rustup/toolchains/stable-aarch64/lib/a", size: 2 << 20)
        let old = try f.file(".rustup/toolchains/1.80.0-aarch64/lib/a", size: 2 << 20)
        let context = f.context(days: 1)

        let models = try await AreaReportRule.localModels.findings(in: context)
        #expect(models.compactMap(\.path) == [model.deletingLastPathComponent().path])
        #expect(models.allSatisfy { $0.action == .trash && $0.bytes >= AreaReportRule.minimum })
        #expect(
            AreaReportRule.localModels.territory(in: context).map(\.path).contains(
                f.url(".lmstudio/models").path))
        // Models download again, so a reviewed cleanup may move one to the Trash.
        try await AreaReportRule.localModels.revalidate(models[0], in: context)

        let toolchains = try await AreaReportRule.toolchains.findings(in: context)
        let rust = toolchains.filter { $0.owner == "rustup" }.compactMap(\.path)
        #expect(rust == [old.deletingLastPathComponent().deletingLastPathComponent().path])
        #expect(AreaReportRule.toolchains.safety == .recoverable)
        #expect(AreaReportRule.agentData.safety == .irreplaceable)
        #expect(
            AreaReportRule.virtualMachines.territory(in: context).map(\.path).contains(f.url(".orbstack").path))
    }

    @Test func agentAppLogsTakeCodexDaysAndClaudeLogFiles() async throws {
        let f = try Fixture()
        try f.file("Library/Logs/com.openai.codex/2026/11/29/codex.log", size: 10_000)
        try f.file("Library/Logs/com.openai.codex/2026/11/notes/x.log")
        try f.file("Library/Logs/Claude/main.log")
        try f.file("Library/Logs/Claude/main1.log")
        try f.file("Library/Logs/Claude/state.json")
        let rule = AgentRule.agentAppLogs
        #expect(try await rule.findings(in: f.context(days: 1)).isEmpty)
        let found = try await rule.findings(in: f.context(days: 20))
        #expect(
            Set(found.compactMap(\.path)) == [
                f.url("Library/Logs/com.openai.codex/2026/11/29").path,
                f.url("Library/Logs/Claude/main.log").path,
                f.url("Library/Logs/Claude/main1.log").path,
            ])
        #expect(found.allSatisfy { $0.action == .trash })
    }

    @Test func temporaryToolPatternsKnowInstrumentsAndTsx() {
        #expect(AgentRule.toolOwner("instrumentsyCREsU.ktrace") == "Instruments")
        #expect(AgentRule.toolOwner("tsx-501") == "tsx")
        #expect(AgentRule.toolOwner("tsx-config") == nil)
    }

    @Test func everyShippedRuleHasAUniqueId() {
        let ids = TidyEngine.rules.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(
            Set(["app-caches", "download-caches", "agent-app-logs", "local-models", "vm-disks"]).isSubset(
                of: Set(ids)))
    }
}
