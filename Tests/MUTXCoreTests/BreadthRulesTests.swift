import Darwin
import Foundation
import Testing

@testable import MUTXCore

/// Rules for what other Mac and developer cleaners target: Homebrew, Docker, Xcode, simulators, Android, IDEs,
/// Electron apps and device backups.
@Suite(.attended) struct BreadthRulesTests {
    /// A disposable folder under `$TMPDIR/mutx-tests` with a home inside, removed even when a test fails.
    private final class Fixture {
        let base: URL
        var home: URL { base.appending(path: "home", directoryHint: .isDirectory) }

        init() throws {
            base = try TestScratch.folder()
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        }

        deinit { TestScratch.remove(base) }

        /// Writes `text` at a path relative to the base folder.
        @discardableResult
        func write(_ path: String, _ text: String = String(repeating: "x", count: 4_096)) throws -> URL {
            let url = base.appending(path: path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            return url
        }

        func link(_ path: String, to target: String) throws {
            let url = base.appending(path: path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
        }

        func executable(_ path: String) throws -> String {
            let url = try write(path, "#!/bin/sh\nexit 1\n")
            try #require(chmod(url.path, 0o755) == 0)
            return url.path
        }

        func url(_ path: String) -> URL { base.appending(path: path) }

        /// `days` after now, so everything the test wrote looks that old.
        func context(
            days: Double, programs: Set<String> = [], holders: [String] = [], protected: [String] = []
        ) -> TidyContext {
            var policy = TidyPolicy()
            policy.protected = protected
            return TidyContext(
                home: home, temporary: base, now: Date().addingTimeInterval(days * 86_400),
                liveness: Liveness(
                    holders: holders.map { Liveness.Holder(pid: 42, name: "tool", path: $0) },
                    programs: programs,
                    complete: true),
                policy: policy, projectFolders: [])
        }
    }

    // MARK: Homebrew

    @Test func homebrewKeepsTheVersionInUseAndLinkedOrPinnedOnes() async throws {
        let f = try Fixture()
        for version in ["1.6", "1.7", "1.7.1"] { try f.write("brew/Cellar/jq/\(version)/bin/jq") }
        try f.link("brew/opt/jq", to: "../Cellar/jq/1.7.1")
        try f.link("brew/var/homebrew/linked/jq", to: "../../../Cellar/jq/1.7")
        let rule = HomebrewOldVersionsRule(prefixes: [f.url("brew")])
        #expect(rule.safety == .recoverable && rule.defaultMode == .review)
        #expect(rule.territory(in: f.context(days: 0)).map(\.path) == [f.url("brew/Cellar").path])

        #expect(try await rule.findings(in: f.context(days: 1)).isEmpty)
        let later = f.context(days: 30)
        let found = try await rule.findings(in: later)
        #expect(found.compactMap(\.path) == [f.url("brew/Cellar/jq/1.6").path])
        #expect(found.first?.title == "jq 1.6" && found.first?.action == .trash)
        #expect(found.first?.detail.contains("jq 1.7.1") == true)
        try await rule.revalidate(try #require(found.first), in: later)

        #expect(try await rule.findings(in: f.context(days: 30, programs: ["brew"])).isEmpty)
        #expect(
            try await rule.findings(in: f.context(days: 30, protected: [f.url("brew/Cellar/jq").path])).isEmpty)
        #expect(
            try await rule.findings(in: f.context(days: 30, holders: [f.url("brew/Cellar/jq/1.6/bin/jq").path]))
                .isEmpty)

        try f.link("brew/var/homebrew/pinned/jq", to: "../../../Cellar/jq/1.6")
        #expect(try await rule.findings(in: later).isEmpty)
        await #expect(throws: Failure.self) { try await rule.revalidate(try #require(found.first), in: later) }
    }

    @Test func homebrewNeedsTheNewestVersionToBeTheOneInUse() async throws {
        let f = try Fixture()
        for version in ["2.0", "2.1"] { try f.write("brew/Cellar/gh/\(version)/bin/gh") }
        let rule = HomebrewOldVersionsRule(prefixes: [f.url("brew")])
        #expect(try await rule.findings(in: f.context(days: 30)).isEmpty)
        try f.link("brew/opt/gh", to: "../Cellar/gh/2.0")
        #expect(try await rule.findings(in: f.context(days: 30)).isEmpty)
        try FileManager.default.removeItem(at: f.url("brew/opt/gh"))
        try f.link("brew/opt/gh", to: "../Cellar/gh/2.1")
        try f.write("brew/Cellar/gh/2.0/.keepme", "/somewhere")
        #expect(try await rule.findings(in: f.context(days: 30)).isEmpty)
    }

    // MARK: Docker

    private static func dockerLine(_ id: String, created: Date, size: String, name: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return
            #"{"ID":"\#(id)","CreatedAt":"\#(formatter.string(from: created)) UTC","Size":"\#(size)","Names":"\#(name)","Repository":"<none>"}"#
    }

    @Test func dockerPrunesOnlyWhatIsOldEnoughWithTheSameFilter() async throws {
        let f = try Fixture()
        let docker = try f.executable("bin/docker")
        let now = Date()
        let output = [
            Self.dockerLine(
                "sha256:a", created: now.addingTimeInterval(-10 * 86_400), size: "1.5GB", name: "old"),
            Self.dockerLine("sha256:b", created: now.addingTimeInterval(-3_600), size: "2GB", name: "new"),
        ].joined(separator: "\n")
        let rule = DockerPruneRule(kind: .images, candidates: [docker], run: { _, _ in Data(output.utf8) })
        #expect(rule.safety == .recoverable && rule.defaultMode == .review)
        #expect(rule.actions == [.command])

        let context = f.context(days: 0)
        let found = try await rule.findings(in: context)
        let finding = try #require(found.first)
        #expect(found.count == 1 && finding.bytes == 1_500_000_000 && finding.path == nil)
        #expect(
            Array(finding.action.arguments.dropFirst()) == ["image", "prune", "-f", "--filter", "until=168h"])
        #expect(
            TidyExecutor.allowed(
                ["/opt/homebrew/bin/docker"] + finding.action.arguments.dropFirst(), home: f.home.path))
        try await rule.revalidate(finding, in: context)

        // A second image crossing the age limit changes what prune would remove.
        await #expect(throws: Failure.self) { try await rule.revalidate(finding, in: f.context(days: 8)) }
        #expect(try await rule.findings(in: f.context(days: -30)).isEmpty)
        let down = DockerPruneRule(kind: .images, candidates: [docker], run: { _, _ in nil })
        #expect(try await down.findings(in: context).isEmpty)
        let garbled = DockerPruneRule(
            kind: .images, candidates: [docker], run: { _, _ in Data("{\"ID\":1}".utf8) })
        #expect(try await garbled.findings(in: context).isEmpty)
        #expect(try await DockerPruneRule(kind: .images, candidates: []).findings(in: context).isEmpty)
    }

    @Test func stoppedContainersAreIrreplaceableAndVolumesOnlyReported() async throws {
        let f = try Fixture()
        let docker = try f.executable("bin/docker")
        let line = Self.dockerLine(
            "c1", created: Date().addingTimeInterval(-30 * 86_400), size: "12kB (virtual 1.2GB)", name: "db")
        let containers = DockerPruneRule(
            kind: .containers, candidates: [docker], run: { _, _ in Data(line.utf8) })
        #expect(containers.safety == .irreplaceable && containers.defaultMode == .review)
        let found = try await containers.findings(in: f.context(days: 0))
        #expect(found.first?.bytes == 12_000)
        #expect(found.first?.detail.contains("db") == true)
        #expect(found.first?.action.arguments.dropFirst().first == "container")

        let volumes = DockerVolumesRule(
            candidates: [docker],
            run: { _, arguments in
                arguments.first == "volume"
                    ? Data("pgdata\ncache\n".utf8)
                    : Data(#"{"Type":"Local Volumes","Size":"3GB","Reclaimable":"2.5GB (83%)"}"#.utf8)
            })
        let report = try await volumes.findings(in: f.context(days: 0))
        #expect(
            report.count == 1 && report.first?.action.kind == .report && report.first?.bytes == 2_500_000_000)
        #expect(report.first?.title == "2 unused Docker volumes")
        await #expect(throws: Failure.self) {
            try await volumes.revalidate(try #require(report.first), in: f.context(days: 0))
        }
    }

    // MARK: Simulators and Xcode

    @Test func simulatorRuntimesNoDeviceUsesAreReported() async throws {
        let runtimes = Data(
            #"""
            {
              "99C63703-08C7-4A29-93B8-CFB691C7F225": {"identifier":"99C63703-08C7-4A29-93B8-CFB691C7F225","runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.iOS-26-0","version":"26.0","build":"23A1","sizeBytes":8000000000,"deletable":true,"lastUsedAt":"2026-01-01T00:00:00Z"},
              "11111111-2222-3333-4444-555555555555": {"identifier":"11111111-2222-3333-4444-555555555555","runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-0","version":"27.0","build":"24A1","sizeBytes":9000000000,"deletable":true},
              "22222222-2222-3333-4444-555555555555": {"identifier":"22222222-2222-3333-4444-555555555555","runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.watchOS-12-0","version":"12.0","build":"25A1","sizeBytes":5000000000,"deletable":false},
              "33333333-2222-3333-4444-555555555555": {"identifier":"33333333-2222-3333-4444-555555555555","runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.tvOS-27-0","version":"27.0","build":"24A2","sizeBytes":4000000000,"deletable":true,"lastUsedAt":"2099-01-01T00:00:00Z"}
            }
            """#.utf8)
        let devices = Data(
            #"""
            {"devices":{
              "com.apple.CoreSimulator.SimRuntime.iOS-27-0":[{"udid":"F5460FB2-D039-4933-B203-E19958D09F13"}],
              "com.apple.CoreSimulator.SimRuntime.iOS-26-0":[]
            }}
            """#.utf8)
        let f = try Fixture()
        let rule = SimulatorRuntimesRule(runtimes: { runtimes }, devices: { devices })
        let found = try await rule.findings(in: f.context(days: 0))
        #expect(found.map(\.title) == ["iOS 26.0 (23A1)"])
        let finding = try #require(found.first)
        #expect(
            finding.action
                == TidyAction(
                    .command,
                    ["/usr/bin/xcrun", "simctl", "runtime", "delete", "99C63703-08C7-4A29-93B8-CFB691C7F225"]))
        #expect(TidyExecutor.allowed(finding.action.arguments, home: "/Users/me"))
        try await rule.revalidate(finding, in: f.context(days: 0))
        let inUse = Data(
            #"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-26-0":[{"udid":"F5460FB2-D039-4933-B203-E19958D09F13"}]}}"#
                .utf8)
        await #expect(throws: (any Error).self) {
            try await SimulatorRuntimesRule(runtimes: { runtimes }, devices: { inUse }).revalidate(
                finding, in: f.context(days: 0))
        }
        #expect(found.first?.bytes == 8_000_000_000)
        #expect(
            try await SimulatorRuntimesRule(runtimes: { nil }, devices: { devices }).findings(
                in: f.context(days: 0)
            ).isEmpty)
    }

    @Test func xcodeArchivesWaitThreeMonthsAndOnlySuggest() async throws {
        let f = try Fixture()
        let archive = "home/Library/Developer/Xcode/Archives/2026-01-01/App 1-1-26.xcarchive"
        try f.write(archive + "/Info.plist")
        try f.write("home/Library/Developer/Xcode/Archives/2026-01-01/notes.txt")
        let rule = AgentRule.xcodeArchives
        #expect(rule.safety == .irreplaceable && rule.defaultMode == .review)
        #expect(try await rule.findings(in: f.context(days: 30)).isEmpty)
        let found = try await rule.findings(in: f.context(days: 100))
        #expect(found.compactMap(\.path) == [f.url(archive).path])
        #expect(found.first?.detail.contains("crash reports") == true)
        #expect(
            try await rule.findings(in: f.context(days: 100, holders: [f.url(archive + "/Info.plist").path]))
                .isEmpty)
        #expect(try await rule.findings(in: f.context(days: 100, protected: [f.url(archive).path])).isEmpty)
    }

    @Test func deviceBackupsNameTheirDeviceAndOnlySuggest() async throws {
        let f = try Fixture()
        let backup = "home/Library/Application Support/MobileSync/Backup/00008110-001A"
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["Device Name": "Test Phone"], format: .xml, options: 0)
        try f.write(backup + "/Info.plist", String(decoding: plist, as: UTF8.self))
        try f.write(backup + "/ab/abcdef")
        try f.write("home/Library/Application Support/MobileSync/Backup/stray/file")
        let rule = AgentRule.deviceBackups
        #expect(rule.safety == .irreplaceable && rule.defaultMode == .review)
        #expect(try await rule.findings(in: f.context(days: 60)).isEmpty)
        let found = try await rule.findings(in: f.context(days: 100))
        #expect(found.compactMap(\.path) == [f.url(backup).path])
        #expect(found.first?.detail.contains("A backup of Test Phone.") == true)
        #expect(try await rule.findings(in: f.context(days: 100, protected: [f.url(backup).path])).isEmpty)
    }

    private static func xcode(_ f: Fixture, _ name: String, _ version: String, build: String) throws {
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleShortVersionString": version, "ProductBuildVersion": build],
            format: .xml,
            options: 0)
        try f.write("Applications/\(name)/Contents/version.plist", String(decoding: plist, as: UTF8.self))
        try f.write("Applications/\(name)/Contents/MacOS/Xcode")
    }

    @Test func oldXcodeCopiesSkipTheSelectedNewestAndRunningOnes() async throws {
        let f = try Fixture()
        try Self.xcode(f, "Xcode.app", "27.0", build: "18A1")
        try Self.xcode(f, "Xcode-26.app", "26.1", build: "17B5")
        let applications = f.url("Applications")
        let folders: @Sendable (TidyContext) -> [URL] = { _ in [applications] }
        let selectedNewest = f.url("Applications/Xcode.app/Contents/Developer").path
        let rule = OldXcodeAppsRule(folders: folders, selected: { selectedNewest }, programs: { [] })
        #expect(rule.safety == .recoverable && rule.defaultMode == .review)
        #expect(Set(rule.territory(in: f.context(days: 0)).map(\.path)).count == 2)

        #expect(try await rule.findings(in: f.context(days: 5)).isEmpty)
        let later = f.context(days: 40)
        let found = try await rule.findings(in: later)
        #expect(found.compactMap(\.path) == [f.url("Applications/Xcode-26.app").path])
        #expect(found.first?.title == "Xcode 26.1 17B5")
        try await rule.revalidate(try #require(found.first), in: later)

        let selectedOld = f.url("Applications/Xcode-26.app/Contents/Developer").path
        #expect(
            try await OldXcodeAppsRule(folders: folders, selected: { selectedOld }, programs: { [] }).findings(
                in: later
            ).isEmpty)
        let binary = f.url("Applications/Xcode-26.app/Contents/MacOS/Xcode").path
        #expect(
            try await OldXcodeAppsRule(folders: folders, selected: { selectedNewest }, programs: { [binary] })
                .findings(in: later).isEmpty)
        #expect(
            try await OldXcodeAppsRule(folders: folders, selected: { nil }, programs: { [] }).findings(
                in: later
            ).isEmpty)
        await #expect(throws: Failure.self) {
            try await OldXcodeAppsRule(folders: folders, selected: { selectedNewest }, programs: { nil })
                .findings(in: later)
        }
    }

    @Test func xcodeCachesWaitForSimulatorsAndXcodeToClose() async throws {
        let f = try Fixture()
        try f.write("home/Library/Developer/CoreSimulator/Caches/dyld/24A1/cache")
        try f.write("home/Library/Developer/Xcode/DerivedData/ModuleCache.noindex/Swift/a.swiftmodule")
        try f.write("home/Library/Developer/Xcode/DerivedData/App-abcdefghijklmnopqrstuvwxyzab/Build/x")
        let rule = IdleCacheRule.xcodeCaches
        #expect(rule.safety == .regenerable && rule.defaultMode == .automatic)
        #expect(try await rule.findings(in: f.context(days: 2)).isEmpty)
        let found = try await rule.findings(in: f.context(days: 8))
        #expect(
            Set(found.compactMap(\.path)) == [
                f.url("home/Library/Developer/CoreSimulator/Caches").path,
                f.url("home/Library/Developer/Xcode/DerivedData/ModuleCache.noindex").path,
            ])
        let booted = try await rule.findings(in: f.context(days: 8, programs: ["launchd_sim", "xcodebuild"]))
        #expect(booted.isEmpty)
    }

    // MARK: Android

    @Test func androidSystemImagesKeepWhatVirtualDevicesUse() async throws {
        let f = try Fixture()
        let images = "home/Library/Android/sdk/system-images/"
        try f.write(images + "android-34/google_apis/arm64-v8a/system.img")
        try f.write(images + "android-35/google_apis/arm64-v8a/system.img")
        try f.write(
            "home/.android/avd/Pixel.ini",
            "avd.ini.encoding=UTF-8\npath=\(f.url("home/.android/avd/Pixel.avd").path)\n")
        try f.write(
            "home/.android/avd/Pixel.avd/config.ini",
            "hw.lcd.density=420\nimage.sysdir.1=system-images/android-35/google_apis/arm64-v8a/\n")
        let rule = AndroidSystemImagesRule()
        #expect(rule.safety == .recoverable && rule.defaultMode == .review)
        #expect(try await rule.findings(in: f.context(days: 10)).isEmpty)
        let later = f.context(days: 40)
        let found = try await rule.findings(in: later)
        #expect(found.compactMap(\.path) == [f.url(images + "android-34/google_apis/arm64-v8a").path])
        #expect(found.first?.title == "Android android-34 google_apis arm64-v8a")
        try await rule.revalidate(try #require(found.first), in: later)

        // A device whose settings can't be read might use any image.
        try f.write("home/.android/avd/Broken.ini", "path=\(f.url("home/.android/avd/Missing.avd").path)\n")
        await #expect(throws: Failure.self) { try await rule.findings(in: later) }
    }

    // MARK: Editors and IDEs

    @Test func ideCachesWaitForEveryJetBrainsIDEToClose() async throws {
        let f = try Fixture()
        try f.write("home/Library/Caches/JetBrains/IntelliJIdea2025.1/index/a")
        try f.write("home/Library/Caches/Google/AndroidStudio2025.1/caches/b")
        try f.write("home/Library/Caches/Google/Chrome/Default/Cache/c")
        let rule = AgentRule.ideCaches
        #expect(rule.safety == .regenerable && rule.defaultMode == .automatic)
        let territory = rule.territory(in: f.context(days: 0)).map(\.path)
        #expect(!territory.contains { $0.hasSuffix("/Google") || $0.contains("Chrome") })
        #expect(try await rule.findings(in: f.context(days: 5)).isEmpty)
        let found = try await rule.findings(in: f.context(days: 20))
        #expect(
            Set(found.compactMap(\.path)) == [
                f.url("home/Library/Caches/JetBrains/IntelliJIdea2025.1").path,
                f.url("home/Library/Caches/Google/AndroidStudio2025.1").path,
            ])
        #expect(try await rule.findings(in: f.context(days: 20, programs: ["studio"])).isEmpty)
    }

    @Test func devToolLogsTakeEditorSessionsAndToolLogFolders() async throws {
        let f = try Fixture()
        try f.write("home/Library/Application Support/Code/logs/20261101T101010/main.log")
        try f.write("home/Library/Application Support/Code/logs/notes/x.log")
        try f.write("home/Library/Application Support/Cursor/logs/20261102T101010/main.log")
        try f.write("home/Library/Logs/JetBrains/PyCharm2025.1/idea.log")
        try f.write("home/Library/Logs/Homebrew/jq/01.configure")
        let rule = AgentRule.devToolLogs
        #expect(rule.safety == .regenerable)
        #expect(try await rule.findings(in: f.context(days: 5)).isEmpty)
        let found = try await rule.findings(in: f.context(days: 20))
        #expect(
            Set(found.compactMap(\.path)) == [
                f.url("home/Library/Application Support/Code/logs/20261101T101010").path,
                f.url("home/Library/Application Support/Cursor/logs/20261102T101010").path,
                f.url("home/Library/Logs/JetBrains/PyCharm2025.1").path,
                f.url("home/Library/Logs/Homebrew/jq").path,
            ])
        let busy = try await rule.findings(
            in: f.context(
                days: 20, programs: ["pycharm", "brew"],
                holders: [f.url("home/Library/Application Support/Code/logs/20261101T101010/main.log").path]))
        #expect(
            busy.compactMap(\.path) == [
                f.url("home/Library/Application Support/Cursor/logs/20261102T101010").path
            ])
    }

    @Test func electronAppCachesNeedChromiumAndAClosedApp() async throws {
        let f = try Fixture()
        let support = "home/Library/Application Support/"
        try f.write(support + "Slack/Local State", "{}")
        try f.write(support + "Slack/Code Cache/js/a")
        try f.write(support + "Slack/Local Storage/leveldb/b")
        try f.write(support + "Plain/Cache/c")
        try f.write(support + "Codex/Local State", "{}")
        try f.write(support + "Codex/GPUCache/d")
        let rule = AgentRule.electronAppCaches
        #expect(rule.safety == .regenerable && rule.defaultMode == .automatic)
        let code = f.url(support + "Slack/Code Cache").path
        #expect(rule.territory(in: f.context(days: 0)).map(\.path) == [code])
        #expect(try await rule.findings(in: f.context(days: 3)).isEmpty)
        let found = try await rule.findings(in: f.context(days: 8))
        #expect(found.compactMap(\.path) == [code])
        #expect(found.first?.owner == "Slack")
        #expect(try await rule.findings(in: f.context(days: 8, programs: ["Slack Helper (GPU)"])).isEmpty)
    }

    // MARK: Catalog

    @Test func newAreasAndProjectKindsAreKnown() {
        let f = try? Fixture()
        let context = f?.context(days: 0)
        #expect(context != nil)
        guard let context else { return }
        let downloads = IdleCacheRule.downloadCaches.territory(in: context).map(\.path)
        #expect(downloads.contains(context.home.appending(path: ".gradle/wrapper/dists").path))
        #expect(downloads.contains(context.home.appending(path: "miniconda3/pkgs").path))
        #expect(!downloads.contains { $0.hasSuffix("pypoetry/virtualenvs") })
        let apps = IdleCacheRule.appCaches.territory(in: context).map(\.path)
        #expect(apps.contains(context.home.appending(path: ".gradle/daemon").path))
        for name in [".pytest_cache", ".mypy_cache", ".ruff_cache", ".dart_tool", ".terraform", ".zig-cache"] {
            #expect(DependencyKind.named(name) != nil)
        }
        #expect(DependencyKind.named(".terraform")?.locks[".terraform.lock.hcl"] == "terraform init")
    }

    /// The executor refuses any action kind a rule doesn't declare, so every rule that proposes commands or
    /// worktree removal must say so.
    @Test func rulesDeclareTheActionsTheyPropose() {
        let expected: [String: Set<TidyAction.Kind>] = [
            "unavailable-simulators": [.command], "simulators": [.command],
            "package-manager-caches": [.command], "tool-download-caches": [.command, .trash],
            "tool-build-caches": [.command, .trash],
            "docker-build-cache": [.command], "docker-dangling-images": [.command],
            "docker-stopped-containers": [.command], "simulator-runtimes": [.command],
            "prunable-worktrees": [.pruneWorktrees],
            "landed-agent-worktrees": [.removeWorktree], "abandoned-agent-worktrees": [.removeWorktree],
            "dot-worktrees": [.removeWorktree],
            "system-installers": [.system], "system-simulator-caches": [.system],
            "system-simulator-runtimes": [.system], "system-xcode-copies": [.system],
            "system-library-caches": [.system],
        ]
        for rule in TidyEngine.rules {
            let declared = (rule as? any TidyActionKinds)?.actions ?? [.trash]
            #expect(declared == expected[rule.id] ?? [.trash], "\(rule.id)")
        }
        let ids = TidyEngine.rules.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(ids.count == 64)
    }
}
