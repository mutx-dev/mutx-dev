import Foundation
import Testing

@testable import MUTXCore

struct BrowserCacheTests {
    private let rule = BrowserCacheRule()
    private let base = "home/Library/Caches/"
    private let chrome = "Google/Chrome/Profile 2/"
    private let firefox = "Firefox/Profiles/ab12cd34.Work Profile/"
    private let web = "Cache/Cache_Data/0123456789abcdef_0"
    private let code = "Code Cache/js/1234567890abcdef_1"
    private let entry = "cache2/entries/" + String(repeating: "A", count: 40)

    private func context(
        _ f: TidyFixture, programs: Set<String> = [], held: URL? = nil, complete: Bool = true,
        bollardProblem: String? = nil, policy: TidyPolicy? = nil
    ) -> TidyContext {
        let holders = held.map { [Liveness.Holder(pid: 42, name: "holder", path: $0.path)] } ?? []
        return TidyContext(
            home: f.home, temporary: f.root, now: Date().addingTimeInterval(48 * 3600),
            liveness: Liveness(
                holders: holders, programs: programs, complete: complete, bollardProblem: bollardProblem),
            policy: policy ?? f.policy, projectFolders: [])
    }

    @Test func onlyRecognizedWebAndCodeCacheTreesQualifyPerProfile() async throws {
        let f = try TidyFixture()
        let expected = [
            "Google/Chrome/Default/Cache", chrome + "Cache", chrome + "Code Cache",
            "BraveSoftware/Brave-Browser/Profile 12/Code Cache", "Microsoft Edge/Default/Cache",
            firefox + "cache2", "Firefox/Profiles/z012w345.default-release/cache2",
        ]
        for relative in [
            "Google/Chrome/Default/" + web, chrome + web, chrome + code,
            chrome + "Cache/Cache_Data/index", chrome + "Cache/Cache_Data/index-dir/the-real-index",
            chrome + "Cache/No_Vary_Search/journal.baj", chrome + "Cache/No_Vary_Search/snapshot.baf",
            chrome + "Code Cache/wasm/abcdef0123456789_0", chrome + "Code Cache/js/index-dir/the-real-index",
            "BraveSoftware/Brave-Browser/Profile 12/" + code, "Microsoft Edge/Default/" + web,
            firefox + entry, firefox + "cache2/index", "Firefox/Profiles/z012w345.default-release/" + entry,
            "Google/Chrome/Guest Profile/" + web, "Google/Chrome/Profile 02/" + web,
            "Google/Chrome/Profile 2 extra/" + web, "Google/Chrome/Backup/Default/" + web,
            "Other Browser/Default/" + web, "Firefox/Profiles/not-a-profile/" + entry,
            chrome + "Service Worker/CacheStorage/" + web, chrome + "Local Extension Settings/extension",
            chrome + "Cookies", chrome + "History", chrome + "Login Data", firefox + "sessionstore.jsonlz4",
            firefox + "storage/default/data.sqlite",
        ] {
            _ = try f.file(base + relative)
        }
        _ = try f.file("home/Library/Application Support/" + chrome + web)
        let found = try await rule.findings(in: context(f))
        #expect(
            found.compactMap(\.path).sorted()
                == expected.map { f.root.appending(path: base + $0).path }.sorted())
        #expect(found.allSatisfy { $0.action.kind == .trash && $0.bytes > 0 && $0.lastActivity != nil })
        for item in found {
            try await rule.revalidate(item, in: context(f))
            #expect(DeveloperSweep.cacheRecovery(try #require(item.path)) == item.detail)
        }
        #expect(DeveloperSweep.cacheRecovery("/home/user/Library/Caches/" + chrome + "Service Worker") == nil)
        #expect(
            DeveloperSweep.cacheRecovery("/home/user/Library/Caches/Chromium/Default/Cache")?.contains(
                "web assets") == true)
    }

    @Test func mixedContentsLinksAndUnrecognizedLayoutsKeepTheWholeCache() async throws {
        let f = try TidyFixture()
        for (index, extra) in [
            ".mutx-keep", "cookies.sqlite", "Login Data", ".git/config", "private.txt",
            "Service Worker/CacheStorage/state", "Cache_Data/.env", "Cache_Data/notes", "Cache_Data/.mutx-keep",
            "Cache_Data/index-dir/session.json", "Cache_Data/UNREAD",
        ].enumerated() {
            let profile = base + "Chromium/Profile \(index + 1)/"
            _ = try f.file(profile + web)
            _ = try f.file(profile + "Cache/" + extra)
        }
        _ = try f.file(base + chrome + "Cache/Cache_Data/index")
        _ = try f.file(base + firefox + entry)
        _ = try f.file(base + firefox + "cache2/entries/family.jpg")
        let manager = FileManager.default
        let source = try f.file("home/outside/" + web)
        let chromeRoot = try f.folder(base + "Google/Chrome")
        try manager.createSymbolicLink(
            at: chromeRoot.appending(path: "Profile 3"), withDestinationURL: f.home.appending(path: "outside"))
        let js = try f.folder(base + chrome + "Code Cache/js")
        try manager.createSymbolicLink(at: js.appending(path: "0123456789abcdef_0"), withDestinationURL: source)
        let data = try f.folder(base + "Google/Chrome/Default/Cache/Cache_Data")
        try manager.linkItem(at: source, to: data.appending(path: "0123456789abcdef_1"))
        #expect(try await rule.findings(in: context(f)).isEmpty)
        let wrong = try f.finding(source.deletingLastPathComponent().deletingLastPathComponent(), rule: rule.id)
        await #expect(throws: Failure.self) { try await rule.revalidate(wrong, in: context(f)) }
        #expect(manager.fileExists(atPath: source.path))
    }

    @Test func waitingProtectionAndActivityAreCheckedAgainAtReview() async throws {
        let f = try TidyFixture()
        let blob = try f.file(base + chrome + web)
        let root = blob.deletingLastPathComponent().deletingLastPathComponent()
        let item = try #require(try await rule.findings(in: context(f)).first)
        var pinned = f.policy
        pinned.protect(blob)
        var longer = f.policy
        longer.hours[rule.id] = 72
        var disabled = f.policy
        disabled.modes[rule.id] = .off
        for blocked in [
            f.context(), context(f, programs: ["Google Chrome"]),
            context(f, programs: ["Google Chrome Helper (GPU)"]),
            context(f, held: blob), context(f, held: root.deletingLastPathComponent()),
            context(f, complete: false), context(f, bollardProblem: "Unavailable"),
            context(f, policy: pinned), context(f, policy: longer), context(f, policy: disabled),
        ] {
            #expect(try await rule.findings(in: blocked).isEmpty)
            await #expect(throws: Failure.self) { try await rule.revalidate(item, in: blocked) }
        }
        _ = try f.file(base + firefox + entry)
        let idle = try await rule.findings(in: context(f, programs: ["firefox"]))
        #expect(idle == [item])
        _ = try f.file(base + chrome + ".mutx-keep")
        await #expect(throws: Failure.self) { try await rule.revalidate(item, in: context(f)) }
    }

    @Test func nestedEditsAndReplacementInvalidateAReviewedCacheEvenWhenStillOldEnough() async throws {
        let f = try TidyFixture()
        let file = try f.file(base + chrome + code)
        let root = file.deletingLastPathComponent().deletingLastPathComponent()
        let ctx = context(f)
        let original = try #require(try await rule.findings(in: ctx).first)
        try Data("an edited cache entry".utf8).write(to: file)
        #expect(try Fingerprint.of(root) == original.fingerprint)
        await #expect(throws: Failure.self) { try await rule.revalidate(original, in: ctx) }
        let current = try #require(try await rule.findings(in: ctx).first)
        try FileManager.default.moveItem(at: root, to: f.root.appending(path: "saved"))
        _ = try f.file(base + chrome + code)
        await #expect(throws: Failure.self) { try await rule.revalidate(current, in: ctx) }
    }

    @Test func onlyReviewInDeepOrMOABMovesOneCacheAndUndoRestoresIt() async throws {
        let f = try TidyFixture()
        let selected = try f.file(base + chrome + web)
        let sibling = try f.file(base + chrome + code)
        let otherProfile = try f.file(base + "Google/Chrome/Default/" + web)
        let history = try f.file(base + chrome + "History")
        let ctx = context(f)
        let rules = NukeLevel.extraRules.filter { $0.id == rule.id }
        #expect(rules.count == 1 && rule.defaultMode == .review && rule.defaultHours == 24)
        #expect(TidyEngine.rule(rule.id) == nil && TidyExecutor.manualActions[rule.id] == .trash)
        let survey = await TidyEngine.survey(ctx, rules: rules, seconds: 5)
        #expect(NukePlan(level: .sweep, survey: survey, policy: ctx.policy).findings.isEmpty)
        let plan = NukePlan(level: .moab, survey: survey, policy: ctx.policy)
        #expect(plan.findings.count == 3)
        let deep = await NukeLevel.deepSurvey(
            TidySurvey(date: ctx.now, outcomes: [], liveness: ctx.liveness.summary), in: ctx, keeping: [])
        let deepPlan = NukePlan(level: .deep, survey: deep.survey, policy: ctx.policy)
        #expect(deepPlan.findings == plan.findings)
        #expect(deepPlan.findings.allSatisfy { $0.rule == "browser-caches" })
        let target = selected.deletingLastPathComponent().deletingLastPathComponent()
        let choice = try #require(plan.findings.first { $0.path == target.path })
        var executor = f.executor(rules)
        executor.clock = { ctx.now }
        let empty = await plan.apply([], in: ctx, executor: executor)
        #expect(empty.entries.isEmpty)
        var busy = executor
        busy.census = { _ in Liveness(holders: [], programs: ["Google Chrome"], complete: true) }
        let refused = await plan.apply([choice.id], in: ctx, executor: busy)
        #expect(refused.entries.isEmpty && refused.skipped.count == 1)
        let run = await plan.apply([choice.id], in: ctx, executor: executor)
        #expect(run.entries.map(\.original) == [target.path], "\(run.skipped)")
        #expect(!FileManager.default.fileExists(atPath: selected.path))
        for kept in [sibling, otherProfile, history] {
            #expect(FileManager.default.fileExists(atPath: kept.path))
        }
        #expect(await executor.restore(run.entries).isEmpty)
        #expect(FileManager.default.fileExists(atPath: selected.path))
    }
}
