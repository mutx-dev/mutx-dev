import Darwin
import Foundation
import Testing

@testable import MUTXCore

@Suite(.attended) struct MacAppReviewTests {
    private let rule = MacAppRule()
    private let appID = "org.example.Sketchpad"
    private let appPath = "home/Applications/Sketchpad.app"
    private let cachePath = "home/Library/Caches/org.example.Sketchpad"
    private let uuid = "3150169E-12D4-45DC-9B22-DA3A88831B93"

    private func context(
        _ f: TidyFixture, programs: Set<String> = [], held: URL? = nil, complete: Bool = true,
        bollardProblem: String? = nil, policy: TidyPolicy? = nil, projects: [URL] = []
    ) -> TidyContext {
        let holders = held.map { [Liveness.Holder(pid: 8, name: "Working", path: $0.path)] } ?? []
        return TidyContext(
            home: f.home, temporary: f.root, now: Date().addingTimeInterval(48 * 3600),
            liveness: Liveness(
                holders: holders, programs: programs, complete: complete, bollardProblem: bollardProblem),
            policy: policy ?? f.policy, projectFolders: projects)
    }

    /// The stub is inert text. An app review must never launch a binary or ask Launch Services for an app.
    @discardableResult
    private func app(
        _ f: TidyFixture, path: String? = nil, id: String? = nil, fields: [String: Any] = [:]
    ) throws -> URL {
        let base = path ?? appPath
        let bundle = try f.folder(base)
        let plist = try f.file(base + "/Contents/Info.plist")
        var properties: [String: Any] = [
            "CFBundleIdentifier": id ?? appID, "CFBundlePackageType": "APPL", "CFBundleExecutable": "Canvas",
        ]
        properties.merge(fields) { _, value in value }
        try PropertyListSerialization.data(fromPropertyList: properties, format: .binary, options: 0).write(
            to: plist)
        let binary = try f.file(base + "/Contents/MacOS/Canvas", "Inert fixture")
        try #require(chmod(binary.path, 0o700) == 0)
        _ = try f.file(base + "/Contents/_CodeSignature/CodeResources")
        _ = try f.file(base + "/Contents/Resources/Assets.car")
        return bundle
    }

    @discardableResult
    private func cache(_ f: TidyFixture, path: String? = nil) throws -> URL {
        let base = path ?? cachePath
        _ = try f.file(base + "/Cache.db")
        let blob = try f.file(base + "/fsCachedData/" + uuid)
        return blob.deletingLastPathComponent()
    }

    @Test func bundlesAndRebuildableResponsesAreSeparateManualChoices() async throws {
        let f = try TidyFixture()
        let bundle = try app(f)
        let responses = try cache(f)
        _ = try f.file(cachePath + "/sessions/state.json")
        _ = try f.file("home/Library/Preferences/" + appID + ".plist")
        _ = try f.file("home/Library/Application Support/" + appID + "/Cache.db")
        _ = try f.file("home/Library/Logs/" + appID + "/private.log")
        let ctx = context(f)
        let review = await SpaceReview.apps(ctx)
        #expect(review.problems.isEmpty)
        #expect(review.items.count == 2 && review.items.allSatisfy { $0.groups.isEmpty && $0.finding != nil })
        #expect(review.items.map(\.bytes) == review.items.map(\.bytes).sorted(by: >))
        #expect(Set(review.findings.compactMap(\.path)) == [bundle.path, responses.path])
        for item in review.findings {
            #expect(item.rule == rule.id && item.owner == "Sketchpad" && item.action.kind == .trash)
            #expect(item.bytes > 0 && item.lastActivity != nil && item.action.arguments.count == 1)
            #expect(!item.action.arguments[0].contains(f.home.path))
            try await rule.revalidate(item, in: ctx)
        }
        #expect(rule.safety == .irreplaceable && rule.defaultMode == .review && !rule.permitsAutomatic)
        #expect(try await rule.findings(in: ctx).isEmpty)
        #expect(TidyEngine.rule(rule.id) == nil && !NukeLevel.extraRules.contains { $0.id == rule.id })
        #expect(TidyExecutor.manualActions[rule.id] == .trash)
        #expect(rule.territory(in: ctx).allSatisfy { $0.path.hasPrefix(f.home.path + "/") })
    }

    @Test func appleBrowsersHelpersAndInvalidBundlesAreSizeOnly() async throws {
        let f = try TidyFixture()
        let cases: [(String, [String: Any])] = [
            ("com.apple.CopiedApp", [:]), ("dev.mutx.desktop", [:]), ("org.example.Helper", [:]),
            ("com.google.Chrome", [:]), ("org.example.Menu", ["LSUIElement": true]),
            ("org.example.Agent", ["LSBackgroundOnly": "1"]),
            ("org.example.WWW", ["CFBundleURLTypes": [["CFBundleURLSchemes": ["https"]]]]),
            ("org.example.Wrong", ["CFBundlePackageType": "BNDL"]),
            ("org.example.Path", ["CFBundleExecutable": "../../outside"]),
            ("org.example.Missing", ["CFBundleExecutable": "Absent"]), ("not/an/id", [:]),
        ]
        for (index, record) in cases.enumerated() {
            try app(f, path: "home/Applications/App\(index).app", id: record.0, fields: record.1)
        }
        try app(f, path: "home/Applications/Subfolder/Nested.app")
        try app(f, path: "home/Downloads/Outside.app")
        _ = try f.file("home/Applications/NoMetadata.app/Contents/Info.plist", "ordinary text")
        let review = await SpaceReview.apps(context(f))
        #expect(review.items.count == cases.count + 1)
        #expect(review.items.allSatisfy { $0.bytes > 0 && $0.finding == nil })
        #expect(review.findings.isEmpty)
    }

    @Test func incompleteActivityRunningHelpersProjectsAndProtectionsBlockFreshAndSavedChoices() async throws {
        let f = try TidyFixture()
        let bundle = try app(f)
        let responses = try cache(f)
        let binary = bundle.appending(path: "Contents/MacOS/Canvas")
        let original = await SpaceReview.apps(context(f))
        try #require(original.findings.count == 2)
        var pinned = f.policy
        pinned.protect(binary)
        var waiting = f.policy
        waiting.hours[rule.id] = 72
        var disabled = f.policy
        disabled.modes[rule.id] = .off
        for blocked in [
            f.context(), context(f, complete: false), context(f, bollardProblem: "Unavailable"),
            context(f, held: binary), context(f, held: responses.appending(path: uuid)),
            context(f, programs: ["Canvas"]), context(f, programs: ["Sketchpad Helper (GPU)"]),
            context(f, programs: ["CanvasHelper"]),
            context(f, projects: [bundle.appending(path: "Contents")]), context(f, policy: pinned),
            context(f, policy: waiting), context(f, policy: disabled),
        ] {
            #expect(await SpaceReview.apps(blocked).findings.isEmpty)
            for item in original.findings {
                await #expect(throws: Failure.self) { try await rule.revalidate(item, in: blocked) }
            }
        }
        _ = try f.file(appPath + "/Contents/Resources/.mutx-keep")
        #expect(await SpaceReview.apps(context(f)).findings.isEmpty)
        for item in original.findings {
            await #expect(throws: Failure.self) { try await rule.revalidate(item, in: context(f)) }
        }
    }

    @Test func changedAssetsInvalidateTheBundleAndItsCacheEvenWhenTheBundleFingerprintIsUnchanged() async throws
    {
        let f = try TidyFixture()
        let bundle = try app(f)
        try cache(f)
        let ctx = context(f)
        let original = await SpaceReview.apps(ctx)
        let choice = try #require(original.findings.first { $0.path == bundle.path })
        try Data("changed".utf8).write(
            to: bundle.appending(path: "Contents/Resources/Assets.car"), options: .atomic)
        #expect(try Fingerprint.of(bundle) == choice.fingerprint)
        for item in original.findings {
            await #expect(throws: Failure.self) { try await rule.revalidate(item, in: ctx) }
        }
        let current = await SpaceReview.apps(ctx)
        let cached = try #require(current.findings.first { $0.url?.lastPathComponent == "fsCachedData" })
        try FileManager.default.moveItem(at: bundle, to: f.root.appending(path: "Elsewhere.app"))
        await #expect(throws: Failure.self) { try await rule.revalidate(cached, in: ctx) }
        let remaining = await SpaceReview.apps(ctx, minimumResidueBytes: 1)
        #expect(remaining.findings.isEmpty && remaining.items.count == 1)
        #expect(remaining.items.first?.detail.contains("elsewhere") == true)
        #expect(remaining.items.first?.bytes ?? 0 > 0)
        #expect(await SpaceReview.apps(ctx).items.isEmpty)
    }

    @Test func unknownDataAmbiguousOwnersAndDatabaseChangesKeepResponses() async throws {
        let f = try TidyFixture()
        let bundle = try app(f)
        let responses = try cache(f)
        let ctx = context(f)
        let original = await SpaceReview.apps(ctx)
        let choice = try #require(original.findings.first { $0.path == responses.path })
        let database = f.root.appending(path: cachePath + "/Cache.db")
        try Data("changed".utf8).write(to: database, options: .atomic)
        await #expect(throws: Failure.self) { try await rule.revalidate(choice, in: ctx) }
        for name in ["notes.txt", "sessions/private", "Library/Cache.db", ".git/HEAD", ".mutx-keep"] {
            let path = cachePath + "/fsCachedData/"
            _ = try f.file(path + name)
            let result = await SpaceReview.apps(ctx)
            #expect(result.findings.compactMap(\.path) == [bundle.path])
            try FileManager.default.removeItem(
                at: responses.appending(path: String(name.split(separator: "/")[0])))
        }
        try app(f, path: "home/Applications/Another.app", id: appID.lowercased())
        let ambiguous = await SpaceReview.apps(ctx, minimumResidueBytes: 1)
        #expect(ambiguous.findings.count == 2)
        #expect(ambiguous.findings.allSatisfy { $0.url?.pathExtension == "app" })
        #expect(ambiguous.items.contains { $0.finding == nil && $0.url.lastPathComponent == appID })
    }

    @Test func linkedTreesUnexpectedBundleContentsAndForgedPathsNeverQualify() async throws {
        let f = try TidyFixture()
        let bundle = try app(f)
        let responses = try cache(f)
        let other = try app(f, path: "home/Other/Outside.app")
        let manager = FileManager.default
        let original = await SpaceReview.apps(context(f))
        let item = try #require(original.findings.first { $0.path == bundle.path })
        for path in [
            other.path, bundle.appending(path: "Contents").path, responses.deletingLastPathComponent().path,
            f.home.appending(path: "Library/Caches").path, bundle.path + "/../Sketchpad.app",
        ] {
            let forged = TidyFinding(
                rule: rule.id, path: path, title: item.title, detail: item.detail, bytes: item.bytes,
                lastActivity: item.lastActivity, owner: item.owner, action: item.action,
                fingerprint: item.fingerprint)
            await #expect(throws: Failure.self) { try await rule.revalidate(forged, in: context(f)) }
        }
        try manager.createSymbolicLink(
            at: f.home.appending(path: "Applications/Linked.app"), withDestinationURL: other)
        let outside = try f.file("home/Other/Documents.md")
        let link = responses.appending(path: UUID().uuidString)
        try manager.linkItem(at: outside, to: link)
        #expect(await SpaceReview.apps(context(f)).findings.compactMap(\.path) == [bundle.path])
        try manager.removeItem(at: link)
        let assets = bundle.appending(path: "Contents/Resources/Assets.car")
        try manager.removeItem(at: assets)
        try manager.createSymbolicLink(at: assets, withDestinationURL: outside)
        #expect(await SpaceReview.apps(context(f)).findings.isEmpty)
        try manager.removeItem(at: assets)
        _ = try f.file(appPath + "/Contents/Resources/Notes.txt")
        #expect(await SpaceReview.apps(context(f)).findings.isEmpty)
        #expect(manager.fileExists(atPath: outside.path))
    }

    @Test func separateChoicesCanMoveTogetherWithoutRemovingAnyOtherAppData() async throws {
        let f = try TidyFixture()
        let bundle = try app(f)
        let responses = try cache(f)
        let untouched = try [
            cachePath + "/Cache.db", cachePath + "/Sessions/local.json",
            "home/Library/Preferences/" + appID + ".plist",
            "home/Library/Application Support/" + appID + "/private.db",
        ].map { try f.file($0) }
        let ctx = context(f)
        let review = await SpaceReview.apps(ctx)
        try #require(review.findings.count == 2)
        var executor = f.executor([rule])
        executor.clock = { ctx.now }
        let selected = Set(review.findings.map(\.id))
        let run = await review.apply(selected, created: ctx.now, in: ctx, executor: executor)
        #expect(run.skipped.isEmpty)
        #expect(run.entries.map(\.original) == [responses.path, bundle.path])
        #expect(
            run.entries.allSatisfy { $0.state == .trashed && $0.trashed?.hasPrefix(f.trash.path + "/") == true }
        )
        #expect(untouched.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        #expect(await executor.journal.undoable(run.entries) == Set(run.entries.map(\.id)))
        #expect(await executor.restore(run.entries).isEmpty)
        #expect(FileManager.default.fileExists(atPath: bundle.path))
        #expect(FileManager.default.fileExists(atPath: responses.appending(path: uuid).path))
    }

    @Test func linkedRootsCancellationAndNewProjectsNeverYieldActions() async throws {
        let f = try TidyFixture()
        let bundle = try app(f)
        try cache(f)
        let ctx = context(f)
        let original = await SpaceReview.apps(ctx)
        try #require(original.findings.count == 2)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await SpaceReview.apps(ctx)
        }
        let stopped = await cancelled.value
        #expect(stopped.findings.isEmpty)
        let marker = try f.file("home/Applications/.git/HEAD")
        #expect(await SpaceReview.apps(ctx).findings.isEmpty)
        try FileManager.default.removeItem(at: marker.deletingLastPathComponent())
        let folder = bundle.deletingLastPathComponent()
        let elsewhere = f.root.appending(path: "Moved")
        try FileManager.default.moveItem(at: folder, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: elsewhere)
        let linked = await SpaceReview.apps(ctx)
        #expect(linked.findings.isEmpty && !linked.problems.isEmpty)
        for choice in original.findings {
            await #expect(throws: Failure.self) { try await rule.revalidate(choice, in: ctx) }
        }
    }
}
