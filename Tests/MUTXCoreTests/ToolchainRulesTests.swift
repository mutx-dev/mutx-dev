import Darwin
import Foundation
import Testing

@testable import MUTXCore

private final class ToolchainFixture: Sendable {
    let root: URL
    let old = Date().addingTimeInterval(-60 * 86_400)
    var home: URL { url("home") }
    var projects: URL { url("projects") }
    var repo: URL { url("projects/app") }

    init() throws {
        let path = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(path) }
        root = URL(filePath: String(cString: path)).appending(
            path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: root.appending(path: "home"), withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func url(_ path: String) -> URL { root.appending(path: path) }

    func write(_ path: String, _ text: String = "fixture") throws {
        let file = url(path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    func git(_ arguments: String...) async throws {
        _ = try await Git(at: repo).run(arguments, timeout: 5)
    }

    /// A committed checkout with a tracked manifest and lockfile.
    func checkout(ignore: String = "node_modules/\n") async throws {
        try write("projects/app/.gitignore", ignore)
        try write("projects/app/package.json", "{}")
        try write("projects/app/package-lock.json", "{}")
        try await git("init", "-q")
        try await git("add", "--", ".gitignore", "package.json", "package-lock.json")
        try await git("commit", "-qm", "Fixture")
    }

    /// Ages every item below `path`, deepest first, so directory times stay old too.
    func age(_ path: String = "", to date: Date? = nil) throws {
        let start = path.isEmpty ? root : url(path)
        let items =
            (FileManager.default.enumerator(at: start, includingPropertiesForKeys: nil)?.allObjects as? [URL])
            ?? []
        for item in items.sorted(by: { $0.path.count > $1.path.count }) + [start] {
            try FileManager.default.setAttributes([.modificationDate: date ?? old], ofItemAtPath: item.path)
        }
    }

    func context(holders: [Liveness.Holder] = []) -> TidyContext {
        TidyContext(
            home: home, temporary: root, now: Date(),
            liveness: Liveness(holders: holders, programs: [], complete: true),
            policy: TidyPolicy(), projectFolders: [projects])
    }
}

@Suite struct ToolchainRulesTests {
    let dependencies = IdleDependenciesRule(roots: { $0.projectFolders })

    @Test func ignoredUntrackedIdleNodeModulesIsFoundOnceAndRevalidates() async throws {
        let f = try ToolchainFixture()
        try await f.checkout()
        try f.write("projects/app/node_modules/left-pad/index.js")
        try f.write("projects/app/node_modules/left-pad/node_modules/inner/index.js")
        try f.age()
        let context = f.context()
        let findings = try await dependencies.findings(in: context)
        let folder = f.repo.appending(path: "node_modules")
        #expect(findings.map(\.path) == [folder.path])
        let finding = try #require(findings.first)
        #expect(finding.action == .trash)
        #expect(finding.bytes > 0)
        #expect(finding.detail.contains("npm ci"))
        try await dependencies.revalidate(finding, in: context)

        let held = f.context(holders: [Liveness.Holder(pid: 42, name: "node", path: f.repo.path)])
        #expect(try await dependencies.findings(in: held).isEmpty)
        await #expect(throws: Failure.self) { try await dependencies.revalidate(finding, in: held) }

        try f.write("projects/app/package.json", "{\"name\":\"app\"}")
        await #expect(throws: Failure.self) { try await dependencies.revalidate(finding, in: context) }
    }

    @Test func trackedFileInsideKeepsNodeModules() async throws {
        let f = try ToolchainFixture()
        try await f.checkout()
        try f.write("projects/app/node_modules/patched/index.js")
        try await f.git("add", "-f", "--", "node_modules/patched/index.js")
        try await f.git("commit", "-qm", "Vendor")
        try f.age()
        #expect(try await dependencies.findings(in: f.context()).isEmpty)
    }

    @Test func unignoredOrRecentOrUnlockedNodeModulesIsKept() async throws {
        let f = try ToolchainFixture()
        try await f.checkout(ignore: "")
        try f.write("projects/app/node_modules/left-pad/index.js")
        try f.age()
        #expect(try await dependencies.findings(in: f.context()).isEmpty)

        try f.write("projects/app/.gitignore", "node_modules/\n")
        try f.age()
        #expect(try await dependencies.findings(in: f.context()).count == 1)
        try f.write("projects/app/node_modules/.package-lock.json")
        #expect(try await dependencies.findings(in: f.context()).isEmpty)

        try FileManager.default.removeItem(at: f.repo.appending(path: "package-lock.json"))
        try f.age()
        #expect(try await dependencies.findings(in: f.context()).isEmpty)
    }

    @Test func buildCachesWrapBuildReview() async throws {
        let f = try ToolchainFixture()
        try await f.checkout(ignore: ".next/\n")
        try f.write("projects/app/.next/cache/webpack/client-production/index.pack.gz")
        try f.age()
        let rule = BuildCachesRule(roots: { $0.projectFolders })
        let findings = try await rule.findings(in: f.context())
        #expect(findings.map(\.path) == [f.repo.appending(path: ".next/cache/webpack").path])
        try await rule.revalidate(try #require(findings.first), in: f.context())
    }

    @Test func playwrightKeepsReferencedAndNewestRevisions() async throws {
        let f = try ToolchainFixture()
        let cache = "home/Library/Caches/ms-playwright/"
        for name in [
            "chromium-9000", "chromium-9100", "chromium-9200", "chromium_headless_shell-9100", "ffmpeg-9011",
            "ffmpeg-9013", "mcp-chrome-abc",
        ] {
            try f.write(cache + name + "/INSTALLATION_COMPLETE")
        }
        try f.write(
            "projects/app/node_modules/playwright-core/browsers.json",
            #"{"browsers":[{"name":"chromium","revision":"9100"},{"name":"chromium-headless-shell","revision":"9100"}]}"#
        )
        try f.age()
        let rule = PlaywrightBrowsersRule(roots: { $0.projectFolders })
        let names = { try await rule.findings(in: f.context()).compactMap { $0.url?.lastPathComponent } }
        #expect(try await names() == ["chromium-9000", "ffmpeg-9011"])

        try f.write(
            "elsewhere/playwright-core/browsers.json",
            #"{"browsers":[{"name":"ffmpeg","revision":"9013","revisionOverrides":{"mac14":"9011"}}]}"#)
        try f.write(cache + ".links/abc", f.url("elsewhere/playwright-core").path + "\n")
        try f.age()
        #expect(try await names() == ["chromium-9000"])

        try f.write("projects/app/node_modules/playwright-core/browsers.json", "not json")
        await #expect(throws: Failure.self) { try await rule.findings(in: f.context()) }
    }

    @Test func deviceSupportKeepsTheNewestTwo() async throws {
        let f = try ToolchainFixture()
        let platform = "home/Library/Developer/Xcode/iOS DeviceSupport/"
        let versions = [
            "iPhone16,2 17.0 (21A1)", "iPhone16,2 18.0 (22A1)", "iPhone16,2 19.0 (23A1)",
            "iPhone16,2 20.0 (24A1)",
        ]
        for (offset, version) in versions.enumerated() {
            try f.write(platform + version + "/Symbols/dyld")
            try f.age(platform + version, to: f.old.addingTimeInterval(Double(offset) * 3600))
        }
        let findings = try await XcodeDeviceSupportRule().findings(in: f.context())
        #expect(findings.compactMap { $0.url?.lastPathComponent }.sorted() == Array(versions.prefix(2)))
    }

    static let simctl = Data(
        #"""
        {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[
          {"udid":"A37CF0A6-A86D-4875-8729-81D17BA7C2B3","name":"Booted","state":"Booted","isAvailable":true,"lastUsedAt":"2026-01-01T00:00:00Z"},
          {"udid":"A0DDC522-4FDB-4C4D-922D-969AA40CABEF","name":"Old","state":"Shutdown","isAvailable":true,"lastBootedAt":"2026-01-01T00:00:00Z"},
          {"udid":"F5460FB2-D039-4933-B203-E19958D09F13","name":"Recent","state":"Shutdown","isAvailable":true,"lastUsedAt":"2099-01-01T00:00:00Z"},
          {"udid":"246F9ECD-6D3C-404D-A01B-F1FD1014E3C0","name":"Fresh iPad","state":"Shutdown","isAvailable":true},
          {"udid":"931B94CA-26F1-40E1-8411-A1DCBC048DB7","name":"Orphan","state":"Shutdown","isAvailable":false},
          {"udid":"../../escape","name":"Bad","state":"Shutdown","isAvailable":false},
          {"udid":"11111111-2222-3333-4444-555555555555","name":"Unknown","state":"Shutdown"}
        ]}}
        """#.utf8)

    @Test func simctlDevicesParseAndQualify() async throws {
        let devices = try SimulatorDevice.parse(Self.simctl)
        #expect(devices.count == 5)
        let old = try #require(devices.first { $0.name == "Old" })
        #expect(old.runtime == "com.apple.CoreSimulator.SimRuntime.iOS-27-0")
        #expect(old.lastUsed == (try Date("2026-01-01T00:00:00Z", strategy: .iso8601)))
        #expect(devices.first { $0.name == "Fresh iPad" }?.lastUsed == nil)

        let f = try ToolchainFixture()
        for device in devices {
            try f.write("home/Library/Developer/CoreSimulator/Devices/\(device.udid)/device.plist")
        }
        try f.age()
        let data = Self.simctl
        let unused = SimulatorRule(unavailable: false, list: { _ in data })
        let unavailable = SimulatorRule(unavailable: true, list: { _ in data })
        let context = f.context()
        let found = try await unused.findings(in: context)
        #expect(found.map(\.title).sorted() == ["Fresh iPad (iOS-27-0)", "Old (iOS-27-0)"])
        let orphan = try await unavailable.findings(in: context)
        #expect(
            orphan.map(\.action.arguments) == [
                [Toolchain.xcrun, "simctl", "delete", "931B94CA-26F1-40E1-8411-A1DCBC048DB7"]
            ])
        for finding in found + orphan {
            #expect(Toolchain.allowlisted(finding.action, home: f.home))
            try await (finding.rule == unused.id ? unused : unavailable).revalidate(finding, in: context)
        }
        #expect(try await SimulatorRule(unavailable: false, list: { _ in nil }).findings(in: context).isEmpty)
    }

    @Test func commandFindingsUseOnlyAllowlistedExecutables() async throws {
        let f = try ToolchainFixture()
        try f.write("home/.local/bin/uv", "#!/bin/sh\nexit 1\n")
        try #require(chmod(f.url("home/.local/bin/uv").path, 0o755) == 0)
        try f.write("home/.cache/uv/wheels/a.whl")
        let findings = try await PackageManagerCachesRule().findings(in: f.context())
        let uv = try #require(findings.first { $0.owner == "uv" })
        #expect(uv.action.arguments.dropFirst().elementsEqual(["cache", "prune"]))
        #expect(uv.bytes > 0)
        for finding in findings { #expect(Toolchain.allowlisted(finding.action, home: f.home)) }
        try await PackageManagerCachesRule().revalidate(uv, in: f.context())

        #expect(!Toolchain.allowlisted(TidyAction(.command, ["/bin/rm", "-rf", "/"]), home: f.home))
        #expect(
            !Toolchain.allowlisted(
                TidyAction(.command, [Toolchain.xcrun, "simctl", "delete", "all"]), home: f.home))
        #expect(
            !Toolchain.allowlisted(
                TidyAction(.command, [f.url("home/.local/bin/uv").path, "cache", "clean"]), home: f.home))
        #expect(
            Toolchain.allowlisted(
                TidyAction(.command, ["/opt/homebrew/bin/docker"] + DockerBuildCacheRule.arguments),
                home: f.home))
        #expect(try await DockerBuildCacheRule(candidates: []).findings(in: f.context()).isEmpty)
    }

    @Test func dockerSizesParse() {
        let output = Data(
            #"""
            {"Active":"1","Reclaimable":"0B","Size":"2.1GB","TotalCount":"3","Type":"Images"}
            {"Active":"0","Reclaimable":"1.5GB","Size":"1.5GB","TotalCount":"40","Type":"Build Cache"}
            """#.utf8)
        #expect(DockerBuildCacheRule.parse(output) == "1.5GB")
        #expect(DockerBuildCacheRule.bytes("1.5GB") == 1_500_000_000)
        #expect(DockerBuildCacheRule.bytes("512kB") == 512_000)
        #expect(DockerBuildCacheRule.bytes("0B") == 0)
    }

    @Test func homebrewKeepsRecentAndIncompleteDownloads() async throws {
        let f = try ToolchainFixture()
        let downloads = "home/Library/Caches/Homebrew/downloads/"
        try f.write(downloads + "abc--jq-1.7.bottle.tar.gz")
        try f.write(downloads + "def--yq-4.0.bottle.tar.gz.incomplete")
        try f.age()
        try f.write(downloads + "123--gh-2.0.bottle.tar.gz")
        let findings = try await HomebrewCacheRule().findings(in: f.context())
        #expect(findings.map(\.title) == ["jq-1.7.bottle.tar.gz"])
    }
}
