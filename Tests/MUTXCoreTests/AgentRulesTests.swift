import Darwin
import Foundation
import Testing

@testable import MUTXCore

private final class AgentFixture {
    let directory: URL
    let home: URL
    let temporary: URL
    let shared: URL
    let now = Date()
    var old: Date { now.addingTimeInterval(-100 * 86_400) }
    private let manager = FileManager.default

    init() throws {
        let physical = try #require(realpath(manager.temporaryDirectory.path, nil))
        defer { free(physical) }
        directory = URL(filePath: String(cString: physical), directoryHint: .isDirectory)
            .appending(path: "agent-rules-" + UUID().uuidString)
        home = directory.appending(path: "home")
        temporary = directory.appending(path: "T")
        shared = directory.appending(path: "tmp")
        for url in [home, temporary, shared] {
            try manager.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    deinit { try? manager.removeItem(at: directory) }

    func context(_ holders: [Liveness.Holder] = [], complete: Bool = true, policy: TidyPolicy = TidyPolicy())
        -> TidyContext
    {
        TidyContext(
            home: home, temporary: temporary, now: now,
            liveness: Liveness(holders: holders, programs: [], complete: complete), policy: policy,
            projectFolders: [])
    }

    @discardableResult
    func folder(_ url: URL, _ path: String, time: Date? = nil) throws -> URL {
        let folder = url.appending(path: path)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try age(folder, time ?? old)
        try ageParents(of: folder, time ?? old)
        return folder
    }

    @discardableResult
    func file(_ url: URL, _ path: String, _ text: String = "x", time: Date? = nil) throws -> URL {
        let file = url.appending(path: path)
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        try age(file, time ?? old)
        try ageParents(of: file, time ?? old)
        return file
    }

    /// Creating an item touches its folders; put them back so only the items' own times count.
    private func ageParents(of url: URL, _ time: Date) throws {
        var parent = url.deletingLastPathComponent()
        while parent.path.hasPrefix(directory.path + "/") {
            try manager.setAttributes([.modificationDate: time], ofItemAtPath: parent.path)
            parent = parent.deletingLastPathComponent()
        }
    }

    /// Sets the modification time of `url` and everything inside it.
    func age(_ url: URL, _ time: Date) throws {
        var info = stat()
        if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR {
            for name in try manager.contentsOfDirectory(atPath: url.path) {
                try age(url.appending(path: name), time)
            }
        }
        try manager.setAttributes([.modificationDate: time], ofItemAtPath: url.path)
    }

    func link(_ url: URL, to target: String) throws {
        try manager.createSymbolicLink(atPath: url.path, withDestinationPath: target)
    }

    func names(_ rule: some TidyRule, _ context: TidyContext? = nil) async throws -> [String] {
        try await rule.findings(in: context ?? self.context()).map { URL(filePath: $0.path!).lastPathComponent }
            .sorted()
    }
}

@Test func pytestKeepsTheNewestThreeAndTheCurrentRun() async throws {
    let f = try AgentFixture()
    let root = try f.folder(f.temporary, "pytest-of-tester")
    for number in 1...6 { try f.file(root, "pytest-\(number)/test_a0/file") }
    try f.file(root, "pytest-x/file")
    try f.link(root.appending(path: "pytest-current"), to: root.appending(path: "pytest-2").path)
    try f.age(root, f.old)
    let rule = AgentRule.pytestBasetemps
    #expect(try await f.names(rule) == ["pytest-1", "pytest-3"])
    #expect(rule.territory(in: f.context()).contains { $0.path == root.path })

    let held = Liveness.Holder(pid: 42, name: "python3", path: root.appending(path: "pytest-3/test_a0").path)
    #expect(try await f.names(rule, f.context([held])) == ["pytest-1"])
    #expect(try await f.names(rule, f.context(complete: false)).isEmpty)

    var policy = TidyPolicy()
    policy.protected = [root.appending(path: "pytest-1").path]
    #expect(try await f.names(rule, f.context(policy: policy)) == ["pytest-3"])

    try FileManager.default.removeItem(at: root.appending(path: "pytest-current"))
    try f.file(root, "pytest-current", "not a link")
    #expect(try await f.names(rule).isEmpty)
}

@Test func pytestBasetempsMustBeIdle() async throws {
    let f = try AgentFixture()
    let root = try f.folder(f.temporary, "pytest-of-tester")
    for number in 1...5 { try f.file(root, "pytest-\(number)/file") }
    try f.file(root, "pytest-1/fresh", time: f.now.addingTimeInterval(-3600))
    #expect(try await f.names(AgentRule.pytestBasetemps) == ["pytest-2"])
}

@Test func revalidateRefusesAfterAChange() async throws {
    let f = try AgentFixture()
    let root = try f.folder(f.temporary, "pytest-of-tester")
    for number in 1...4 { try f.file(root, "pytest-\(number)/file") }
    let rule = AgentRule.pytestBasetemps
    let finding = try #require(try await rule.findings(in: f.context()).first)
    #expect(finding.path == root.appending(path: "pytest-1").path)
    #expect(finding.owner == "pytest" && finding.action == .trash && finding.bytes > 0)
    #expect(finding.detail.contains("Last activity 100 days ago."))
    try await rule.revalidate(finding, in: f.context())

    let held = Liveness.Holder(pid: 7, name: "pytest", path: root.appending(path: "pytest-1").path)
    await #expect(throws: Failure.self) { try await rule.revalidate(finding, in: f.context([held])) }

    try f.file(root, "pytest-1/other")
    try f.age(root.appending(path: "pytest-1"), f.old)
    await #expect(throws: Failure.self) { try await rule.revalidate(finding, in: f.context()) }

    try f.file(root, "pytest-1/new", time: f.now)
    await #expect(throws: Error.self) { try await rule.revalidate(finding, in: f.context()) }
}

@Test func temporaryToolFoldersMatchOnlyKnownPatterns() async throws {
    let f = try AgentFixture()
    for name in [
        "TemporaryDirectory.Ab12Cd", "tmpab12cd_3", "tmp.AbCdEf1234", "playwright_chromiumdev_profile-x1",
        "playwright-artifacts-0A00C5", "puppeteer_dev_chrome_profile-p66ZSy", "swift-generated-sources",
        "tmpshort", "tmpABCDEFGH", "com.apple.foo", "my-project", "TemporaryItems",
    ] {
        try f.file(f.temporary, "\(name)/inner")
    }
    try f.file(f.temporary, "uv-00716ea7b34f9a2f.lock")
    try f.file(f.temporary, "xcrun_db")
    try f.file(f.temporary, "TemporaryDirectory.recent/inner", time: f.now)
    try f.link(f.temporary.appending(path: "TemporaryDirectory.link"), to: f.home.path)
    try f.age(f.temporary.appending(path: "TemporaryDirectory.Ab12Cd"), f.old)
    #expect(
        try await f.names(AgentRule.temporaryToolFolders) == [
            "TemporaryDirectory.Ab12Cd", "playwright-artifacts-0A00C5", "playwright_chromiumdev_profile-x1",
            "puppeteer_dev_chrome_profile-p66ZSy", "swift-generated-sources", "tmp.AbCdEf1234", "tmpab12cd_3",
            "uv-00716ea7b34f9a2f.lock", "xcrun_db",
        ])
    #expect(AgentRule.toolOwner("tmpab12cd_3") == "Python")
}

@Test func nodeCompileCacheWaitsAWeek() async throws {
    let f = try AgentFixture()
    try f.file(f.temporary, "node-compile-cache/v24.18.0-arm64-cf738c9d-501/0000786e")
    try f.file(
        f.temporary, "node-compile-cache/v26.13.1-arm64-310b2ce3-501/00013e48",
        time: f.now.addingTimeInterval(-6 * 86_400))
    try f.file(f.temporary, "node-compile-cache/other/file")
    #expect(try await f.names(AgentRule.nodeCompileCache) == ["v24.18.0-arm64-cf738c9d-501"])
    #expect(AgentRule.nodeCompileCache.defaultHours == 168)
}

@Test func automationCapturesNeedTheirPrefixAndAnImage() async throws {
    let f = try AgentFixture()
    try f.file(f.temporary, "codex-screenshot-1.png")
    try f.file(f.temporary, "codex-clipboard-3fbca652.png")
    try f.file(f.temporary, "playwright-capture-a.jpg", time: f.now)
    try f.file(f.temporary, "codex-screenshot-1.txt")
    try f.file(f.temporary, "notes.png")
    try f.folder(f.temporary, "codex-screenshot-folder.png")
    #expect(
        try await f.names(AgentRule.automationCaptures) == [
            "codex-clipboard-3fbca652.png", "codex-screenshot-1.png",
        ])
}

@Test func agentScratchSkipsWorktreesSocketsAndSystemItems() async throws {
    let f = try AgentFixture()
    try f.file(f.shared, "archon-audit.AbC123/node_modules/a/index.js")
    try f.file(f.shared, "ui-polish.patch")
    try f.file(f.shared, "worktree.Xy12Ab/.git", "gitdir: /elsewhere")
    try f.file(f.shared, "claude-\(getuid())/-Users-x/file")
    try f.file(f.shared, "com.openai.sky.CUAService/state")
    try f.file(f.shared, "tmux-501/default")
    try f.file(f.shared, "com.brave.Browser.Sparkle.pid")
    try f.file(f.shared, ".pytest_cache/v")
    try f.file(f.shared, "recent.Ab12Cd/file", time: f.now)
    let sticky = try f.folder(f.shared, "codex-browser-use")
    try #require(chmod(sticky.path, 0o1777) == 0)
    let piped = try f.folder(f.shared, "server.Ab12Cd")
    try #require(mkfifo(piped.appending(path: "pipe").path, 0o600) == 0)
    try #require(mkfifo(f.shared.appending(path: "fifo").path, 0o600) == 0)
    for name in ["server.Ab12Cd", "fifo", "codex-browser-use"] {
        try f.age(f.shared.appending(path: name), f.old)
    }
    try f.link(f.shared.appending(path: "linked"), to: f.home.path)
    let rule = AgentRule.agentScratchWorkspaces(sharedTemporary: f.shared)
    #expect(try await f.names(rule) == ["archon-audit.AbC123", "ui-polish.patch"])
    #expect(rule.territory(in: f.context()) == [f.shared])
    let finding = try #require(try await rule.findings(in: f.context()).first)
    #expect(finding.detail.hasSuffix("Last activity 100 days ago."))
}

@Test func claudeSessionTempTakesSessionsAndEmptyProjects() async throws {
    let f = try AgentFixture()
    let root = f.shared.appending(path: "claude-\(getuid())")
    let old = UUID().uuidString.lowercased()
    let recent = UUID().uuidString.lowercased()
    try f.file(root, "-Users-x/\(old)/scratchpad/notes.md")
    try f.file(root, "-Users-x/\(recent)/scratchpad/notes.md", time: f.now)
    try f.file(root, "-Users-x/not-a-session/file")
    try f.folder(root, "-Users-empty")
    try f.folder(root, "plain/\(UUID().uuidString)")
    try f.file(root, "cache-break-state.json")
    let rule = AgentRule.claudeSessionTemp(sharedTemporary: f.shared)
    #expect(try await f.names(rule) == ["-Users-empty", old])
    let held = Liveness.Holder(pid: 9, name: "claude", path: root.appending(path: "-Users-x/\(old)").path)
    #expect(try await f.names(rule, f.context([held])) == ["-Users-empty"])
}

@Test func agentLogsPortTheReviewEvidence() async throws {
    let f = try AgentFixture()
    let uuid = UUID().uuidString
    try f.file(f.home, ".codex/log/codex-tui.log")
    try f.file(f.home, ".codex/log/codex-tui.log.1")
    try f.file(f.home, ".codex/log/codex-tui.log.x")
    try f.file(f.home, ".claude/debug/\(uuid).txt")
    try f.file(f.home, ".claude/debug/notes.txt")
    try f.file(f.home, ".claude/debug/recent.log", time: f.now)
    try f.file(f.home, ".claude/daemon.log")
    #expect(try await f.names(AgentRule.agentLogs) == ["\(uuid).txt", "codex-tui.log", "codex-tui.log.1"])
}

@Test func codexEmptyWorktreesHoldNoCheckout() async throws {
    let f = try AgentFixture()
    try f.file(f.home, ".codex/worktrees/marked/.codex-worktree-name", "")
    try f.folder(f.home, ".codex/worktrees/empty")
    try f.file(f.home, ".codex/worktrees/checkout/.codex-worktree-name", "")
    try f.file(f.home, ".codex/worktrees/checkout/repo/README.md")
    try f.file(f.home, ".codex/worktrees/fresh/.codex-worktree-name", "", time: f.now)
    try f.folder(f.home, ".codex/worktrees/odd/.codex-worktree-name")
    #expect(try await f.names(AgentRule.codexEmptyWorktrees) == ["empty", "marked"])
}

@Test func npxCacheIsRecoverableAndReviewed() async throws {
    let f = try AgentFixture()
    try f.file(f.home, ".npm/_npx/1a089ac50f181916/package.json")
    try f.file(f.home, ".npm/_npx/32026684e21afda6/package.json", time: f.now)
    try f.file(f.home, ".npm/_npx/notes/package.json")
    let rule = AgentRule.npxCache
    #expect(try await f.names(rule) == ["1a089ac50f181916"])
    #expect(rule.safety == .recoverable && rule.defaultMode == .review && rule.defaultHours == 336)
}

@Test func codexReleasesKeepCurrentAndOneRollback() async throws {
    let f = try AgentFixture()
    let releases = f.home.appending(path: ".codex/packages/standalone/releases")
    for name in [
        "0.9.0-aarch64-apple-darwin", "0.175.0-aarch64-apple-darwin", "0.176.0-aarch64-apple-darwin",
        "0.177.1-aarch64-apple-darwin",
    ] {
        try f.file(releases, "\(name)/codex")
    }
    let current = releases.deletingLastPathComponent().appending(path: "current")
    let rule = AgentRule.codexRuntimeReleases
    #expect(try await f.names(rule).isEmpty)
    try f.link(current, to: releases.appending(path: "0.177.1-aarch64-apple-darwin").path)
    #expect(try await f.names(rule) == ["0.175.0-aarch64-apple-darwin", "0.9.0-aarch64-apple-darwin"])
    try FileManager.default.removeItem(at: current)
    try f.link(current, to: "releases/0.176.0-aarch64-apple-darwin")
    #expect(try await f.names(rule) == ["0.175.0-aarch64-apple-darwin", "0.9.0-aarch64-apple-darwin"])
    try FileManager.default.removeItem(at: current)
    try f.link(current, to: f.home.path)
    #expect(try await f.names(rule).isEmpty)
}

@Test func recordedFoldersReadOnlyTheCwdKeys() {
    let text = """
        {"type":"relocated","relocatedCwd":"/Users/a/moved","sessionId":"s"}
        {"type":"user","message":{"content":"say \\"cwd\\":\\"/nope\\""},"cwd": "/Users/a/q\\"uote\\u00e9"}
        {"cwd":"relative"}
        {"cwd":"/Users/a/trunc
        """
    #expect(AgentRule.recordedFolders(Data(text.utf8)) == ["/Users/a/q\"uoteé", "/Users/a/moved"])
}

@Test func claudeOrphanTranscriptsNeedEveryRecordedFolderGone() async throws {
    let f = try AgentFixture()
    let projects = f.home.appending(path: ".claude/projects")
    let gone = f.directory.appending(path: "deleted-worktree").path
    let here = try f.folder(f.directory, "live-repo").path
    func line(_ cwd: String) -> String {
        #"{"type":"api-request-route","sessionId":"s"}"# + "\n"
            + #"{"parentUuid":null,"type":"user","message":{"content":"hi"},"cwd":"\#(cwd)"}"# + "\n"
    }
    try f.file(projects, "-gone/a.jsonl", line(gone))
    try f.folder(projects, "-gone/a/subagents")
    try f.file(projects, "-here/a.jsonl", line(here))
    try f.file(projects, "-mixed/a.jsonl", line(gone))
    try f.file(projects, "-mixed/b.jsonl", line(here))
    try f.file(projects, "-unknown/a.jsonl", #"{"type":"summary"}"#)
    try f.file(projects, "-late/a.jsonl", String(repeating: " ", count: 70_000) + line(gone))
    try f.file(projects, "-volume/a.jsonl", line("/Volumes/Gone/repo"))
    try f.file(projects, "-recent/a.jsonl", line(gone), time: f.now)
    try f.age(projects, f.old)
    try f.file(projects, "-recent/b.jsonl", line(gone), time: f.now)
    let rule = AgentRule.claudeOrphanTranscripts
    #expect(try await f.names(rule) == ["-gone"])
    #expect(rule.safety == .irreplaceable && rule.defaultMode == .review)
}

@Test func codexSessionRulesStayInsideRollouts() async throws {
    let f = try AgentFixture()
    try f.file(f.home, ".codex/archived_sessions/rollout-2026-09-05T09-01-31-01a0.jsonl.zst")
    try f.file(f.home, ".codex/archived_sessions/rollout-2026-12-01T09-01-31-01a1.jsonl", time: f.now)
    try f.file(f.home, ".codex/archived_sessions/notes.txt")
    #expect(
        try await f.names(AgentRule.codexArchivedSessions) == ["rollout-2026-09-05T09-01-31-01a0.jsonl.zst"])

    try f.file(f.home, ".codex/sessions/2026/01/02/rollout-2026-01-02T10-00-00-01a2.jsonl")
    try f.file(f.home, ".codex/sessions/2026/01/02/rollout-2026-01-02T11-00-00-01a3.jsonl.zst")
    try f.file(f.home, ".codex/sessions/2026/12/01/rollout-2026-12-01T10-00-00-01a4.jsonl", time: f.now)
    try f.file(f.home, ".codex/sessions/2026/01/02/session_index.jsonl")
    try f.file(f.home, ".codex/sessions/misc/rollout-x.jsonl")
    try f.file(f.home, ".codex/session_index.jsonl")
    try f.file(f.home, ".codex/state_5.sqlite")
    let sessions = AgentRule.codexOldSessions
    #expect(sessions.defaultMode == .off && sessions.defaultHours == 1440)
    #expect(
        try await f.names(sessions) == [
            "rollout-2026-01-02T10-00-00-01a2.jsonl", "rollout-2026-01-02T11-00-00-01a3.jsonl.zst",
        ])
}

@Test func screenshotsStayInThePicturesFolder() async throws {
    let f = try AgentFixture()
    try f.file(f.home, "Pictures/Screenshots/Screenshot 2026-11-07 at 15.06.49.png")
    try f.file(f.home, "Pictures/Screenshots/MUTX-2027/panel.jpg")
    try f.file(f.home, "Pictures/Screenshots/MUTX-2027/fresh.png", time: f.now)
    try f.file(f.home, "Pictures/Screenshots/Pasted.webloc")
    try f.file(f.home, "Pictures/Screenshots/.hidden/x.png")
    try f.file(f.home, "Desktop/Screenshot.png")
    try f.link(
        f.home.appending(path: "Pictures/Screenshots/elsewhere"), to: f.home.appending(path: "Desktop").path)
    #expect(
        try await f.names(AgentRule.screenshots) == ["Screenshot 2026-11-07 at 15.06.49.png", "panel.jpg"])
    #expect(AgentRule.screenshots.safety == .irreplaceable)
}

@Test func diagnosticReportsAreOldUserFiles() async throws {
    let f = try AgentFixture()
    try f.file(f.home, "Library/Logs/DiagnosticReports/bash-2026-09-01-101010.ips")
    try f.file(f.home, "Library/Logs/DiagnosticReports/probe-2026-12-11-101010.ips", time: f.now)
    try f.folder(f.home, "Library/Logs/DiagnosticReports/Retired")
    #expect(try await f.names(AgentRule.diagnosticReports) == ["bash-2026-09-01-101010.ips"])
}

@Test func agentRulesAreDistinctAndExplainTheirTerritory() {
    let f = try? AgentFixture()
    let rules = TidyEngine.agentRules
    #expect(Set(rules.map(\.id)).count == rules.count)
    #expect(rules.count == 15)
    for rule in rules {
        #expect(rule.safety.ceiling == .automatic || rule.defaultMode != .automatic)
        if let f { #expect(!rule.territory(in: f.context()).isEmpty) }
    }
}
