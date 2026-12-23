import Foundation
import Testing

@testable import MUTXCore

@Suite(.attended) struct TreeWalkIdleTests {
    private let idle = TreeWalk.IdleSurvey(
        cutoff: Date.distantFuture.timeIntervalSince1970, refusesCheckouts: true)

    @Test(arguments: [".mutx-keep", ".VeNv", ".git", "tèst.env"])
    func aProtectedFolderStopsDiscoveryBeforeDescent(_ name: String) throws {
        let root = try TestScratch.folder()
        defer { TestScratch.remove(root) }
        let nested = root.appending(path: name + "/nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data([1]).write(to: nested.appending(path: "data"))
        let partial = TreeWalk.of(root, idle: idle)
        #expect(!partial.complete && partial.entries == 2 && partial.files == 0)
        let full = TreeWalk.of(root)
        #expect(full.complete && full.files == 1)
        if name == ".git" {
            #expect(partial.checkout && full.checkout)
            let permitted = TreeWalk.IdleSurvey(cutoff: idle.cutoff, refusesCheckouts: false)
            #expect(TreeWalk.of(root, idle: permitted).stats == full.stats)
        } else {
            #expect(partial.kept && full.kept)
        }
    }

    @Test func anIdleTreeKeepsItsWholeSecondBoundaryAndHardLinkAccounting() throws {
        let base = try TestScratch.folder()
        defer { TestScratch.remove(base) }
        let tree = base.appending(path: "tree")
        let nested = tree.appending(path: "café")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let file = nested.appending(path: "original")
        try Data(repeating: 3, count: 16_384).write(to: file)
        try FileManager.default.linkItem(at: file, to: tree.appending(path: "second"))
        try Data().write(to: base.appending(path: ".mutx-keep"))
        try FileManager.default.createSymbolicLink(at: tree.appending(path: "link"), withDestinationURL: base)
        let full = TreeWalk.of(tree)
        let newest = try #require(full.newestSeconds)
        let allowed = TreeWalk.IdleSurvey(cutoff: Double(newest), refusesCheckouts: true)
        let checked = TreeWalk.of(tree, idle: allowed)
        #expect(checked.complete && !checked.kept && checked.files == 1 && checked.links.count == 1)
        #expect(checked.stats == full.stats && checked.links == full.links && checked.entries == full.entries)
        #expect(!TreeWalk.of(tree, limit: 1, idle: allowed).complete)
    }

    @Test func aBackdatedFileStillCountsItsStatusChange() throws {
        let base = try TestScratch.folder()
        defer { TestScratch.remove(base) }
        let file = base.appending(path: "data")
        try Data([0]).write(to: file)
        let cutoff = Date.now.addingTimeInterval(-3600)
        try FileManager.default.setAttributes(
            [.modificationDate: cutoff.addingTimeInterval(-3600)], ofItemAtPath: file.path)
        let check = TreeWalk.IdleSurvey(cutoff: cutoff.timeIntervalSince1970, refusesCheckouts: false)
        #expect(!TreeWalk.of(file, idle: check).complete)
        #expect(TreeWalk.of(file).complete)
    }

    @Test func actingStillCompletesTheWalkAndIdentifiesTheProtection() async throws {
        let base = try TestScratch.folder()
        defer { TestScratch.remove(base) }
        let tree = base.appending(path: "tree")
        let child = tree.appending(path: "nested")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let rule = AgentRule(
            id: "idle-test", title: "Test", summary: "Test", group: .temporary, safety: .regenerable,
            hours: 1, roots: { _ in [base] }, scan: { _ in [tree] },
            evidence: { _, _ in AgentEvidence(owner: nil, reason: "Test.") })
        let context = TidyContext(
            home: base, temporary: base, now: Date.now.addingTimeInterval(86_400),
            liveness: Liveness(holders: [], programs: [], complete: true), policy: TidyPolicy(),
            projectFolders: [])
        let finding = try #require(try await rule.findings(in: context).first)
        try Data().write(to: child.appending(path: ".mutx-keep"))
        try Fingerprint.verify(tree, finding.fingerprint)
        #expect(try await rule.findings(in: context).isEmpty)
        do {
            try await rule.revalidate(finding, in: context)
            Issue.record("A new protection was ignored.")
        } catch let failure as Failure {
            #expect(failure.errorDescription == "Something inside it is protected.")
        }
    }
}

// SurveyCache allows one session per process. Keep this in the existing serialized suite.
extension SurveyCacheTests {
    @Test func aRecentNestedFolderStopsDiscoveryWithoutCachingThePartialWalk() throws {
        let root = try TestScratch.folder()
        defer { TestScratch.remove(root) }
        let tree = root.appending(path: "tree")
        let recent = tree.appending(path: "recent")
        try FileManager.default.createDirectory(at: recent, withIntermediateDirectories: true)
        try Data([1]).write(to: recent.appending(path: "payload"))
        try FileManager.default.setAttributes(
            [.modificationDate: Date.now.addingTimeInterval(86_400)], ofItemAtPath: recent.path)
        let cache = try #require(SurveyCache.begin(in: root.appending(path: "support"), home: root))
        defer { cache.end() }
        let key = SurveyCache.fold(tree.path)
        let idle = TreeWalk.IdleSurvey(cutoff: Date.now.timeIntervalSince1970 + 3600, refusesCheckouts: false)
        SurveyCache.$current.withValue(cache) {
            let partial = TreeWalk.of(tree, idle: idle)
            #expect(!partial.complete && partial.entries == 2 && partial.files == 0)
            #expect(cache.walk(key) == nil)
            let full = TreeWalk.of(tree)
            #expect(full.complete && full.files == 1)
            #expect(cache.walk(key)?.entries == full.entries)
            #expect(TreeWalk.of(tree, idle: idle).stats == full.stats)
        }
    }
}
