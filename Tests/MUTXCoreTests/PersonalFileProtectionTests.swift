import Foundation
import MUTXSystem
import Testing

@testable import MUTXCore

@Suite(.attended) struct PersonalFileProtectionTests {
    @Test func protectsPersonalNamesWithoutOpeningFilesOrMistakingTemplatesForSecrets() throws {
        let fixture = try TidyFixture()
        let root = fixture.home.appending(path: "scratch")
        for name in [
            ".env", ".ENV.production", ".env.example.local", ".envrc", ".envrc.private", "server.env",
            ".aws", ".ssh", "id_ed25519", ".netrc", ".npmrc", ".git-credentials", "credentials.json",
            "service-account-prod.json", "serviceAccountKey.json", "client_secret_123.json",
            "project-firebase-adminsdk-123.json", "google-services.json", "GoogleService-Info.plist",
            "AuthKey_123.p8", "developer.P12", "signing.key", "certificate.pem", "client.crt",
            "release.keystore", "login.keychain-db", "vault.kdbx", "terraform.tfstate.backup",
            "personal.sqlite3", "app.db", "research.sql.gz", "Portfolio.pages", "family.photoslibrary",
            "images-evidence", "app-release-checks", "app-rollback-proof", "account-real-replay",
        ] {
            #expect(TidyPolicy.keeps(name), "\(name)")
            #expect(fixture.policy.protects(root.appending(path: name)), "\(name)")
        }
        for name in [
            ".env.example", ".env.Sample", ".env.production.template", ".envrc.example", "environment",
            "environment.ts", "credentials.py", "auth.ts", "build.db", "Cache.db", "bundle.js", "image.png",
        ] {
            #expect(!TidyPolicy.keeps(name), "\(name)")
        }
    }

    @Test func liveAndIndexedWalksAgreeWhenNestedProtectionAppearsAndDisappears() throws {
        let fixture = try TidyFixture()
        let root = try fixture.folder("home/scratch")
        let folder = "home/scratch/node_modules/package/.hidden"
        let template = try fixture.file(folder + "/.env.example")
        let scope = DiskIndexScope(root: fixture.home, fullDiskAccess: true)
        let index = try DiskIndex.build(scope, volume: "", cursor: 0, created: Date())
        let writer = SharedIndexWriter(directory: fixture.support, scope: scope)
        defer { writer.retire() }
        _ = try writer.publish(index, touched: nil, cursor: 0, uncertain: false)
        func check(_ protected: Bool) throws {
            let shared = try #require(SharedIndex.open(in: fixture.support))
            #expect(TreeStats.measure(root).kept == protected)
            #expect(SystemTree.measure(root.path).kept == protected)
            #expect(index.walk(root, limit: .max)?.kept == protected)
            #expect(shared.walk(root, limit: .max)?.kept == protected)
        }
        try check(false)
        var changes = DiskChanges.Found()
        changes.reportedFolders = [template.deletingLastPathComponent().path]
        for protected in [true, false] {
            let secret = template.deletingLastPathComponent().appending(path: ".env.local")
            if protected {
                try Data().write(to: secret)
            } else {
                try FileManager.default.removeItem(at: secret)
            }
            let applied = try index.apply(changes)
            try #require(!applied.structural && applied.touched.count == 1)
            _ = try writer.publish(index, touched: applied.touched, cursor: protected ? 1 : 2, uncertain: false)
            try check(protected)
        }
    }

    @Test func aWholeBuildDirectoryCannotSwallowAnEnvironmentWithOtherWorkInside() throws {
        let fixture = try TidyFixture()
        let root = try fixture.folder("home/project/.build")
        let path = "home/project/.build/tools/.VeNv"
        _ = try fixture.file(path + "/pyvenv.cfg")
        _ = try fixture.file(path + "/bin/activate")
        _ = try fixture.file(path + "/lib/python/package.py")
        let scope = DiskIndexScope(root: fixture.home, fullDiskAccess: true)
        let index = try DiskIndex.build(scope, volume: "", cursor: 0, created: Date())
        #expect(index.walk(root, limit: .max)?.kept == false)
        #expect(!TreeStats.measure(root).kept)
        let personal = try fixture.file(path + "/notes.md")
        var changes = DiskChanges.Found()
        changes.reportedFolders = [personal.deletingLastPathComponent().path]
        _ = try index.apply(changes)
        #expect(index.walk(root, limit: .max)?.kept == true)
        #expect(TreeStats.measure(root).kept)
        #expect(throws: Failure.self) { try TreeStats.forRemoval(root) }
    }

    @Test func applyingAnOldPlanDoesNotTrustASurveyIndexOrAnUnchangedParent() async throws {
        let fixture = try TidyFixture()
        let root = try fixture.folder("home/scratch")
        _ = try fixture.file("home/scratch/build/.hidden/object.o")
        let scope = DiskIndexScope(root: fixture.home, fullDiskAccess: true)
        let index = try DiskIndex.build(scope, volume: "", cursor: 0, created: Date())
        let rule = StubRule(id: "scratch")
        let finding = try fixture.finding(root, rule: rule.id)
        let secret = try fixture.file("home/scratch/build/.hidden/signing.key", "")
        try Fingerprint.verify(root, finding.fingerprint)
        let plan = TidyPlan(findings: [finding], created: Date())
        let run = await DiskIndex.$current.withValue(index) {
            #expect(!TreeStats.measure(root).kept)
            return await fixture.executor([rule]).apply(plan, trigger: .manual, context: fixture.context())
        }
        #expect(run.entries.isEmpty && run.skipped.first?.reason.contains("protected") == true)
        #expect(FileManager.default.fileExists(atPath: secret.path))
    }

    @Test func unattendedPurgeRechecksWhatWasAddedInTrashAndLeavesUndoAvailable() async throws {
        let fixture = try TidyFixture()
        let root = try fixture.folder("home/scratch")
        _ = try fixture.file("home/scratch/cache/object.o")
        let rule = StubRule(id: "scratch")
        var policy = fixture.policy
        policy.automatic = true
        policy.consented = [rule.id]
        let plan = TidyPlan(findings: [try fixture.finding(root, rule: rule.id)], created: Date())
        let run = await fixture.executor([rule]).apply(
            plan, trigger: .scheduled, context: fixture.context(policy: policy))
        let entry = try #require(run.entries.first)
        let trash = URL(filePath: try #require(entry.trashed))
        try Data().write(to: trash.appending(path: "cache/.env"))
        let journal = TidyJournal(directory: fixture.support)
        #expect(await journal.purge(graceHours: 1, now: entry.date.addingTimeInterval(7200)) == (0, 0))
        try await journal.restore(entry)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "cache/.env").path))
    }

    @Test func purgeKeepsOrdinaryFilesAddedOrEditedAfterTheMove() async throws {
        let fixture = try TidyFixture()
        let unchanged = try fixture.folder("home/unchanged")
        let added = try fixture.folder("home/added")
        let edited = try fixture.folder("home/edited")
        for folder in [unchanged, added, edited] {
            _ = try fixture.file("home/\(folder.lastPathComponent)/cache/output.log")
        }
        let single = try fixture.file("home/single.log")
        let rule = StubRule(id: "scratch")
        var policy = fixture.policy
        policy.automatic = true
        policy.consented = [rule.id]
        let findings = try [unchanged, added, edited, single].map { try fixture.finding($0, rule: rule.id) }
        let run = await fixture.executor([rule]).apply(
            TidyPlan(findings: findings, created: Date()), trigger: .scheduled,
            context: fixture.context(policy: policy))
        try #require(run.entries.count == 4)
        func moved(_ url: URL) throws -> URL {
            URL(filePath: try #require(run.entries.first { $0.original == url.path }?.trashed))
        }
        let untouched = try moved(unchanged)
        let note = try moved(added).appending(path: "cache/notes.md")
        try Data("new work".utf8).write(to: note)
        for file in try [moved(edited).appending(path: "cache/output.log"), moved(single)] {
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(" appended".utf8))
            try handle.close()
            // Copies can preserve an old modification date. The new status change still counts.
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: file.path)
        }
        let journal = TidyJournal(directory: fixture.support)
        let later = Date().addingTimeInterval(7200)
        #expect(await journal.purge(graceHours: 1, now: later, permitted: { false }) == (0, 0))
        #expect(FileManager.default.fileExists(atPath: untouched.path))
        let result = await journal.purge(graceHours: 1, now: later)
        #expect(result.items == 1)
        #expect(!FileManager.default.fileExists(atPath: untouched.path))
        for entry in run.entries where entry.original != unchanged.path {
            try await journal.restore(entry)
        }
        #expect(try String(contentsOf: added.appending(path: "cache/notes.md"), encoding: .utf8) == "new work")
        for file in [edited.appending(path: "cache/output.log"), single] {
            #expect(try String(contentsOf: file, encoding: .utf8) == "fixture appended")
        }
    }

    @Test func emptyingARunDeletesOnlyItsOwnUnchangedItems() async throws {
        let fixture = try TidyFixture()
        let kept = try fixture.file("home/kept.log")
        let replaced = try fixture.file("home/replaced.log")
        let other = try fixture.file("home/other.log")
        let folder = try fixture.file("home/album/track.m4a").deletingLastPathComponent()
        let rule = StubRule(id: "scratch")
        let executor = fixture.executor([rule])
        let first = await executor.apply(
            TidyPlan(
                findings: try [kept, replaced, folder].map { try fixture.finding($0, rule: rule.id) },
                created: Date()),
            trigger: .manual, context: fixture.context())
        let second = await executor.apply(
            TidyPlan(findings: [try fixture.finding(other, rule: rule.id)], created: Date()), trigger: .manual,
            context: fixture.context())
        func trashed(_ run: TidyRun, _ url: URL) throws -> URL {
            URL(filePath: try #require(run.entries.first { $0.original == url.path }?.trashed))
        }
        let gone = try trashed(first, kept)
        let swapped = try trashed(first, replaced)
        try FileManager.default.removeItem(at: swapped)
        try Data("someone else's".utf8).write(to: swapped)
        // An edit inside a moved folder leaves the folder's own identity alone.
        let inner = try trashed(first, folder).appending(path: "track.m4a")
        let handle = try FileHandle(forWritingTo: inner)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(" edited".utf8))
        try handle.close()
        let journal = TidyJournal(directory: fixture.support)
        let result = await journal.empty(run: first.id, now: Date())
        #expect(result.items == 1)
        #expect(result.left == 2)
        #expect(!FileManager.default.fileExists(atPath: gone.path))
        #expect(FileManager.default.fileExists(atPath: swapped.path))
        #expect(FileManager.default.fileExists(atPath: inner.path))
        #expect(FileManager.default.fileExists(atPath: try trashed(second, other).path))
    }

    @Test func purgeRequiresAnExactMoveTimeEvenWhenReadingOlderReceipts() throws {
        let legacy = Data(
            #"{"device":1,"inode":2,"parentDevice":1,"parentInode":3,"trashDevice":1,"trashInode":4}"#.utf8)
        var identity = try JSONDecoder().decode(TidyJournal.Identity.self, from: legacy)
        #expect(!identity.covers(1, 0))
        identity.movedAtNanoseconds = 1_800_000_000_000_000_013
        let saved = try JSONEncoder().encode(identity)
        let reloaded = try JSONDecoder().decode(TidyJournal.Identity.self, from: saved)
        #expect(reloaded.covers(1_800_000_000, 13))
        #expect(!reloaded.covers(1_800_000_000, 14))
    }

    @Test func purgeNeverUsesCrashRecoveryTimeAsTheMoveTime() async throws {
        let fixture = try TidyFixture()
        let journal = TidyJournal(directory: fixture.support)
        let run = TidyRun(id: "interrupted", trigger: .scheduled, started: Date())
        try await journal.begin(run)
        let original = try fixture.folder("home/cache")
        let target: TidyJournal.Spot = try #require(TidyJournal.Spot(original))
        try await journal.intend(
            .init(
                id: "a", run: run.id, finding: "cache", rule: "scratch", unattended: true,
                target: target))
        let moved = fixture.trash.appending(path: "cache")
        try FileManager.default.moveItem(at: original, to: moved)
        try Data("new work".utf8).write(to: moved.appending(path: "notes.md"))
        #expect(await journal.reconcile(trash: { _ in fixture.trash }) == 1)
        let entry = try #require(await journal.runs().first?.entries.first)
        #expect(await journal.purge(graceHours: 1, now: Date().addingTimeInterval(7200)) == (0, 0))
        try await journal.restore(entry)
        #expect(try String(contentsOf: original.appending(path: "notes.md"), encoding: .utf8) == "new work")
    }

    @Test func theSystemHelperChecksForPersonalFilesBeforeHoldingAndPurging() throws {
        let fixture = try SystemHelperTests.Fixture()
        let path = fixture.roots.caches + "/org.example"
        try fixture.file(path + "/.hidden/blob")
        let key = try fixture.file(path + "/.hidden/signing.p12", bytes: 0)
        let gate = fixture.gate()
        func candidate() -> SystemCandidate? {
            gate.candidates(census: SystemHelperTests.idle, deadline: .distantFuture).first { $0.path == path }
        }
        #expect(candidate() == nil)
        try FileManager.default.removeItem(atPath: key)
        let fingerprint = try #require(candidate()?.fingerprint)
        let service = fixture.service()
        let held = try SystemHelperTests.hold(
            service,
            SystemHoldRequest(
                id: UUID().uuidString, run: UUID().uuidString, cleanup: .libraryCache,
                path: path, fingerprint: fingerprint, hours: 720))
        let protected = try fixture.file(held.held + "/.hidden/.envrc", bytes: 0)
        #expect(throws: SystemRefusal.self) {
            _ = try service.store.purge(held.id, graceHours: 24, now: held.date.addingTimeInterval(25 * 3600))
        }
        #expect(FileManager.default.fileExists(atPath: protected))
        #expect(service.store.held().map(\.id) == [held.id])
    }

    @Test func ignoresSavedPreviewsFromBeforeNestedFileProtection() throws {
        let fixture = try TidyFixture()
        let survey = TidySurvey(date: Date(), outcomes: [], liveness: fixture.context().liveness.summary)
        survey.save(in: fixture.support)
        #expect(TidySurvey.saved(in: fixture.support) != nil)
        let file = fixture.support.appending(path: TidySurvey.fileName)
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        json.removeValue(forKey: "version")
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        #expect(TidySurvey.saved(in: fixture.support) == nil)
    }
}
