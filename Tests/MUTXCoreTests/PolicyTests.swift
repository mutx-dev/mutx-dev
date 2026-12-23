import Foundation
import Testing

@testable import MUTXCore

@Suite(.attended) struct PolicyTests {
    @Test func builtInsProtectPersonalSyncedAndSecretPlaces() throws {
        let fixture = try TidyFixture()
        let policy = fixture.policy
        let home = fixture.home.path
        for path in [
            "Desktop/report.pdf", "documents/notes", "Library/Mobile Documents/com~apple~CloudDocs/a",
            "Library/CloudStorage/Dropbox", ".ssh", ".gnupg/keys", "Library/Keychains/login.keychain-db",
            "Library", "Developer/Archives-Offline/2025", "Developer/UNREAD-papers/a.pdf",
            "Library/Application Support/dev.mutx.desktop/journal.jsonl",
        ] {
            #expect(policy.protects(URL(filePath: home + "/" + path)), "\(path)")
        }
        #expect(policy.protects(fixture.home))
        #expect(policy.protects(fixture.root))
        #expect(policy.protects(URL(filePath: "/")))
        #expect(policy.protects(URL(filePath: "/Volumes/Backup/Backups.backupdb/Mac")))
        #expect(policy.protects(URL(filePath: "/private/tmp/../etc")))
        #expect(!policy.protects(URL(filePath: home + "/Developer/app/node_modules")))
        #expect(!policy.protects(URL(filePath: home + "/Desktop-old")))
        #expect(!policy.protects(URL(filePath: home + "/Developer/unreadable-name")))
    }

    @Test func aKeepMarkerProtectsItsFolderAndEverythingBelow() throws {
        let fixture = try TidyFixture()
        let kept = try fixture.folder("home/Developer/kept/deep")
        let sibling = try fixture.folder("home/Developer/other")
        let policy = fixture.policy
        #expect(!policy.protects(kept))
        try Data().write(to: fixture.home.appending(path: "Developer/kept/.mutx-keep"))
        // One survey remembers its lookups; acting starts fresh so a marker added since still counts.
        #expect(!policy.protects(kept))
        let fresh = policy.fresh()
        #expect(fresh.protects(kept))
        #expect(fresh.protects(kept.deletingLastPathComponent()))
        #expect(!fresh.protects(sibling))
    }

    @Test func protectAddsOnceAndCoversInside() throws {
        let fixture = try TidyFixture()
        var policy = fixture.policy
        let folder = fixture.home.appending(path: "Developer/research")
        policy.protect(folder)
        policy.protect(folder.appending(path: "inside"))
        #expect(policy.protected == [folder.path])
        #expect(policy.protects(folder.appending(path: "inside/a.txt")))
        #expect(policy.protects(fixture.home.appending(path: "Developer")))
        #expect(!policy.protects(fixture.home.appending(path: "Developer/research-2")))
    }

    @Test func pinningAProjectWithAnExistingProtectedChildProtectsSiblings() throws {
        let f = try TidyFixture()
        let folder = try f.folder("home/Projects/Keep")
        let sibling = try f.folder("home/Projects/Keep/output")
        var policy = f.policy
        policy.protect(folder.appending(path: "notes"))
        #expect(policy.protects(folder))
        #expect(!policy.protects(sibling))
        policy.protect(folder)
        #expect(policy.protects(sibling))
        #expect(policy.protected.contains(folder.path))
    }

    @Test func protectFollowsSymbolicLinksToTheRealFolder() throws {
        let fixture = try TidyFixture()
        let real = try fixture.folder("home/Developer/Code/X")
        let link = fixture.home.appending(path: "Shortcut")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: fixture.home.appending(path: "Developer"))
        var policy = fixture.policy
        policy.protect(link.appending(path: "Code/X"))
        #expect(policy.protected == [real.path])
        #expect(policy.protects(real.appending(path: "node_modules")))

        let file = fixture.root.appending(path: "policy.json")
        try Data(#"{"protected": ["\#(link.path)/Code/X"]}"#.utf8).write(to: file)
        #expect(TidyPolicy.load(from: file).protected == [real.path, link.path + "/Code/X"])
    }

    @Test func loadingKeepsUnknownRulesDropsInvalidModesAndClamps() throws {
        let fixture = try TidyFixture()
        let file = fixture.root.appending(path: "policy.json")
        try Data(
            """
            {"automatic": true, "modes": {"future-rule": "automatic", "pytest": "sometimes"},
             "hours": {"future-rule": 0, "pytest": 999999}, "graceHours": 99999,
             "protected": ["/tmp/keep", "relative/path", "/a/../b"]}
            """.utf8
        ).write(to: file)
        let (policy, problem) = TidyPolicy.read(from: file)
        #expect(problem == nil)
        #expect(policy.automatic)
        #expect(policy.modes == ["future-rule": .automatic])
        // A mode this build can't read never widens what the rule does, and saving keeps it as written.
        #expect(policy.mode(for: StubRule(id: "pytest")) == .review)
        #expect(policy.hours == ["future-rule": 1, "pytest": 24 * 365])
        #expect(policy.graceHours == 24 * 30)
        #expect(policy.protected == ["/private/tmp/keep"])

        try policy.save(to: file)
        #expect(TidyPolicy.load(from: file) == policy)
        let saved = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect((saved["modes"] as? [String: String])?["pytest"] == "sometimes")

        let missing = TidyPolicy.read(from: fixture.root.appending(path: "missing.json"))
        #expect(missing.problem == nil && missing.policy == TidyPolicy())

        try Data("{ not json".utf8).write(to: file)
        let corrupt = TidyPolicy.read(from: file)
        #expect(corrupt.problem != nil && corrupt.policy == TidyPolicy())
        #expect(try String(contentsOf: file, encoding: .utf8) == "{ not json")
    }

    @Test func onlyValuesThatDifferFromTheDefaultsAreWrittenSortedAndPretty() throws {
        let fixture = try TidyFixture()
        let file = fixture.root.appending(path: "policy.json")
        #expect(String(decoding: try JSONEncoder().encode(TidyPolicy()), as: UTF8.self) == "{}")
        try TidyPolicy.update(at: file) {
            $0.automatic = true
            $0.hours["b-rule"] = 12
            $0.consented = ["b-rule", "a-rule", "a-rule"]
        }
        #expect(
            try String(contentsOf: file, encoding: .utf8) == """
                {
                  "automatic" : true,
                  "consented" : [
                    "a-rule",
                    "b-rule"
                  ],
                  "hours" : {
                    "b-rule" : 12
                  }
                }
                """)
        try TidyPolicy.update(at: file) {
            $0.automatic = false
            $0.hours = [:]
            $0.consented = []
            $0.graceHours = 72
        }
        #expect(try String(contentsOf: file, encoding: .utf8) == "{\n\n}")
    }

    @Test func aCorruptPolicyStaysInPlaceReadOnlyUntilReset() throws {
        let fixture = try TidyFixture()
        let file = fixture.root.appending(path: "policy.json")
        for broken in [#"{"protected": "/Users/me/keep"}"#, #"{"automatic": "yes"}"#, "[]", "{ not json"] {
            try Data(broken.utf8).write(to: file)
            let (policy, problem) = TidyPolicy.read(from: file)
            #expect(problem != nil, "\(broken)")
            #expect(policy == TidyPolicy())
            #expect(throws: Failure.self) { try TidyPolicy.update(at: file) { $0.automatic = true } }
            #expect(throws: Failure.self) { try TidyPolicy().save(to: file) }
            #expect(try String(contentsOf: file, encoding: .utf8) == broken)
        }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let kept = try #require(try TidyPolicy.reset(at: file, now: now))
        #expect(kept.lastPathComponent.hasPrefix("policy.invalid-2027"))
        #expect(try String(contentsOf: kept, encoding: .utf8) == "{ not json")
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(TidyPolicy.read(from: file).problem == nil)
        try TidyPolicy.update(at: file) { $0.automatic = true }
        #expect(TidyPolicy.load(from: file).automatic)
        // A readable policy is never reset.
        #expect(try TidyPolicy.reset(at: file, now: now) == nil)
        #expect(TidyPolicy.load(from: file).automatic)
    }

    @Test func unattendedRunsNeedConsentForRulesAutomaticOnlyByDefault() {
        var policy = TidyPolicy()
        let cache = StubRule(id: "cache")
        let chosen = StubRule(id: "chosen")
        let deps = StubRule(id: "deps", safety: .recoverable)
        policy.modes = ["chosen": .automatic, "deps": .automatic]
        #expect(policy.mode(for: cache) == .automatic)
        #expect(policy.unattendedMode(for: cache) == .review)
        #expect(policy.unattendedMode(for: chosen) == .automatic)
        #expect(policy.unattendedMode(for: deps) == .automatic)
        policy.consented = ["cache"]
        #expect(policy.unattendedMode(for: cache) == .automatic)
        policy.modes["cache"] = .off
        #expect(policy.unattendedMode(for: cache) == .off)
    }

    @Test func safetyCapsTheMode() {
        var policy = TidyPolicy()
        let history = StubRule(id: "history", safety: .irreplaceable)
        let cache = StubRule(id: "cache", safety: .regenerable)
        let worktree = StubRule(id: "worktree", safety: .recoverable)
        #expect(policy.mode(for: history) == .review)
        #expect(policy.mode(for: cache) == .automatic)
        #expect(policy.mode(for: worktree) == .review)
        policy.modes = ["history": .automatic, "cache": .off, "worktree": .automatic]
        #expect(policy.mode(for: history) == .review)
        #expect(policy.mode(for: cache) == .off)
        #expect(policy.mode(for: worktree) == .automatic)
    }
}
