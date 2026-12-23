import Foundation
import Testing

@testable import MUTXCore

/// Learning from the person: what they put back or protect makes a rule ask first, deterministically.
@Suite(.attended) struct CorrectionTests {
    private func finding(_ rule: String, _ path: String, action: TidyAction = .trash) -> TidyFinding {
        TidyFinding(
            rule: rule, path: path, title: (path as NSString).lastPathComponent, detail: "Fixture.",
            bytes: 4096,
            lastActivity: nil, owner: nil, action: action, fingerprint: "1:2:3:4")
    }

    /// A policy that tidies the stub rule unattended, saved where the fixture's executor records corrections.
    private func automatic(_ fixture: TidyFixture) throws -> URL {
        let file = fixture.support.appending(path: "policy.json")
        try TidyPolicy.update(at: file) {
            $0.automatic = true
            $0.consented = ["stub"]
        }
        return file
    }

    private func policy(_ file: URL, _ fixture: TidyFixture) -> TidyPolicy {
        var policy = TidyPolicy.load(from: file)
        policy.home = fixture.home.path
        return policy
    }

    @Test func undoingARemovalStopsTheRuleActingOnThatItemAlone() async throws {
        let fixture = try TidyFixture()
        let file = try automatic(fixture)
        let item = try fixture.file("cache/old/a.txt").deletingLastPathComponent()
        var rule = StubRule(id: "stub")
        rule.found = [try fixture.finding(item, rule: "stub")]
        let executor = fixture.executor([rule])
        let (_, run) = await executor.tidy(
            trigger: .scheduled, context: fixture.context(policy: policy(file, fixture)))
        let entry = try #require(run.entries.first)

        #expect(await executor.restore([entry]).isEmpty)
        let corrected = policy(file, fixture)
        let correction = try #require(corrected.corrections["stub"]?.first)
        #expect(correction.kind == .restored && correction.path == item.path)
        #expect(correction.scope == item.deletingLastPathComponent().path)

        // Found again, it waits for a person, with the evidence why.
        let again = try fixture.finding(item, rule: "stub")
        #expect(corrected.held(again)?.hasPrefix("You restored this on ") == true)
        let unattended = await executor.apply(
            TidyPlan(findings: [again], created: Date()), trigger: .scheduled,
            context: fixture.context(policy: corrected))
        #expect(unattended.entries.isEmpty)
        #expect(unattended.skipped.first?.reason.hasPrefix("You restored this on ") == true)
        #expect(FileManager.default.fileExists(atPath: item.path))
        rule.found = [again]
        let (_, tidied) = await fixture.executor([rule]).tidy(
            trigger: .scheduled, context: fixture.context(policy: corrected))
        #expect(tidied.entries.isEmpty && FileManager.default.fileExists(atPath: item.path))

        // A person may still choose to remove it, and Redo takes the correction back.
        let reviewed = await executor.apply(
            TidyPlan(findings: [again], created: Date()), trigger: .manual,
            context: fixture.context(policy: corrected))
        #expect(reviewed.entries.count == 1)
        let back = try #require(reviewed.entries.first)
        #expect(await executor.restore([back]).isEmpty)
        #expect(policy(file, fixture).corrections["stub"]?.count == 1)
        let redone = await executor.redo([back], context: fixture.context(policy: policy(file, fixture)))
        #expect(redone.entries.count == 1)
        #expect(policy(file, fixture).corrections.isEmpty)
    }

    @Test func twoCorrectionsInOneFolderMakeTheRuleAskFirstThere() async throws {
        var policy = TidyPolicy()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        policy.correct("stub", .restored, path: "/work/a/x", scope: "/work/a", date: date)
        #expect(policy.demotions.isEmpty)
        #expect(policy.held(finding("stub", "/work/a/z")) == nil)
        // The same item corrected twice is still one correction.
        policy.correct(
            "stub", .restored, path: "/work/a/x", scope: "/work/a", date: date.addingTimeInterval(60))
        #expect(policy.corrections["stub"]?.count == 1 && policy.demotions.isEmpty)

        policy.correct("stub", .protected, path: "/work/a/y", scope: "/work/a", date: date)
        #expect(policy.demotions == [.init(rule: "stub", scope: "/work/a", corrections: 2)])
        #expect(
            policy.held(finding("stub", "/work/a/z"))
                == "You corrected this rule 2 times in /work/a, so it asks first there.")
        #expect(policy.held(finding("stub", "/work/b/z")) == nil)
        #expect(policy.held(finding("other", "/work/a/z")) == nil)
        // The rule's mode is unchanged: only that scope asks first.
        #expect(policy.mode(for: StubRule(id: "stub")) == .automatic)

        // Worktree rules add up per repository, wherever the worktrees live.
        let common = "/work/repo/.git"
        let remove = TidyAction(.removeWorktree, [common])
        for path in ["/tmp/agent-1", "/Users/me/.codex/worktrees/2"] {
            let removed = finding("worktrees", path, action: remove)
            policy.correct(
                "worktrees", .restored, path: path, scope: try #require(TidyPolicy.scope(of: removed)),
                date: date)
        }
        #expect(TidyPolicy.scope(of: finding("worktrees", "/tmp/agent-3", action: remove)) == common)
        let third = finding("worktrees", "/Users/me/.cursor/worktrees/3", action: remove)
        #expect(policy.held(third)?.contains("in /work/repo,") == true)
        #expect(policy.demotions.count == 2)
    }

    @Test func aDemotedScopeIsSkippedByUnattendedRunsAndCountedInStatus() async throws {
        let fixture = try TidyFixture()
        let file = try automatic(fixture)
        let folder = try fixture.folder("cache")
        try TidyPolicy.update(at: file) { policy in
            for name in ["x", "y"] {
                policy.correct(
                    "stub", .restored, path: folder.appending(path: name).path, scope: folder.path, date: Date()
                )
            }
        }
        let inside = try fixture.file("cache/z/a.txt").deletingLastPathComponent()
        let elsewhere = try fixture.file("other/z/a.txt").deletingLastPathComponent()
        var rule = StubRule(id: "stub")
        rule.found = [try fixture.finding(inside, rule: "stub"), try fixture.finding(elsewhere, rule: "stub")]
        let executor = fixture.executor([rule])

        let (_, run) = await executor.tidy(
            trigger: .scheduled, context: fixture.context(policy: policy(file, fixture)))

        #expect(run.entries.map(\.original) == [elsewhere.path])
        #expect(FileManager.default.fileExists(atPath: inside.path))
        let status = try #require(TidyStatus.read(from: fixture.support))
        #expect(status.demotedScopes == 1)
        #expect(status.pending.reviewItems == 1 && status.pending.automaticBytes == 0)
    }

    @Test func protectingWhatARuleFoundCorrectsIt() {
        var policy = TidyPolicy()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let findings = [
            finding("stub", "/work/a/x"), finding("deps", "/work/a/x/node_modules"),
            finding("models", "/work/a/x/model.bin", action: .report), finding("stub", "/work/b/y"),
        ]
        // Protecting a part of a finding, or a folder holding findings, both correct their rules.
        policy.correct(protecting: "/work/a/x/notes", findings: findings, date: date)
        #expect(policy.corrections.keys.sorted() == ["stub"])
        policy.correct(protecting: "/work/a", findings: findings, date: date)
        #expect(policy.corrections.keys.sorted() == ["deps", "stub"])
        #expect(policy.corrections["deps"]?.first?.kind == .protected)
        #expect(policy.corrections["deps"]?.first?.scope == "/work/a/x")
        policy.correct(protecting: "/elsewhere", findings: findings, date: date)
        #expect(policy.corrections.values.reduce(0) { $0 + $1.count } == 2)
        #expect(policy.corrections(near: "/work/a/x").map(\.rule) == ["deps", "stub"])
        #expect(policy.corrections(near: "/work/b").isEmpty)
    }

    @Test func correctionsCanBeForgottenPerRuleOrAll() {
        var policy = TidyPolicy()
        for rule in ["a", "b"] {
            for path in ["/w/x", "/w/y"] {
                policy.correct(rule, .restored, path: path, scope: "/w", date: Date())
            }
        }
        #expect(policy.demotions.count == 2)
        #expect(policy.forgetCorrections(of: "a") == 2)
        #expect(policy.forgetCorrections(of: "a") == 0)
        #expect(policy.demotions.map(\.rule) == ["b"])
        #expect(policy.forgetCorrections() == 2)
        #expect(policy.corrections.isEmpty && policy.held(finding("b", "/w/z")) == nil)
    }

    @Test func oldAndPartlyUnreadablePolicyFilesStillLoad() throws {
        let old = Data(#"{"automatic":true,"protected":["/kept"]}"#.utf8)
        let loaded = try JSONDecoder().decode(TidyPolicy.self, from: old)
        #expect(loaded.automatic && loaded.corrections.isEmpty)
        #expect(
            String(decoding: try JSONEncoder().encode(loaded), as: UTF8.self).contains("corrections") == false)

        let mixed = Data(
            #"""
            {"protected":["/kept"],"corrections":{
              "stub":[{"kind":"restored","path":"/w/x","scope":"/w","date":"2026-12-12T10:00:00Z"},
                      {"kind":"forgotten","path":"/w/y","scope":"/w","date":"2026-12-12T10:00:00Z"},
                      {"kind":"protected","path":"relative","scope":"/w","date":"2026-12-12T10:00:00Z"},
                      {"kind":"protected","path":"/w/z","scope":"/w","date":"yesterday","extra":1}],
              "gone":[{"path":"/w/q"}]}}
            """#.utf8)
        let partial = try JSONDecoder().decode(TidyPolicy.self, from: mixed)
        #expect(partial.protected == ["/kept"])
        #expect(partial.corrections.keys.sorted() == ["stub"])
        #expect(partial.corrections["stub"]?.map(\.path) == ["/w/x"])
        #expect(partial.corrections["stub"]?.first?.date == Date(timeIntervalSince1970: 1_797_069_600))

        // A wrong shape drops only the corrections, never the protections.
        let wrong = try JSONDecoder().decode(
            TidyPolicy.self, from: Data(#"{"protected":["/kept"],"corrections":"none"}"#.utf8))
        #expect(wrong.protected == ["/kept"] && wrong.corrections.isEmpty)

        // Saved and read back, a correction keeps its fields and an ISO 8601 date.
        let encoded = try JSONEncoder().encode(partial)
        #expect(String(decoding: encoded, as: UTF8.self).contains(#""date":"2026-12-12T10:00:00Z""#))
        #expect(try JSONDecoder().decode(TidyPolicy.self, from: encoded) == partial)
    }
}
