import Darwin
import Foundation
import Testing

@testable import MUTXCore

private final class ToolchainFixture: Sendable {
    let root: URL
    /// The survey clock. TreeStats counts ctime, which only the real clock sets, so tests age items by running
    /// surveys 90 days ahead: everything a test creates is idle unless it's touched to this time. It keeps ticking
    /// because rules share one survey's census by its `now`.
    var now: Date { Date().addingTimeInterval(90 * 86_400) }
    /// Idle by `now`, yet later than any ctime a test leaves, so an item aged to it reads as this date.
    var old: Date { now.addingTimeInterval(-60 * 86_400) }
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

    func link(_ path: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(at: url(path), withDestinationURL: url(target))
    }

    func environment(_ path: String) throws {
        try write(path + "/pyvenv.cfg")
        try write(path + "/bin/activate")
        try write(path + "/lib/python3.13/site-packages/package.py")
    }

    func executable(_ path: String, _ script: String = "#!/bin/sh\nexit 1\n") throws {
        try write(path, script)
        try #require(chmod(url(path).path, 0o755) == 0)
    }

    func git(_ arguments: String...) async throws {
        _ = try await Git(at: repo).run(arguments, timeout: 5)
    }

    /// A committed checkout with tracked files. A nil value is written but left untracked.
    func checkout(
        ignore: String = "node_modules/\n",
        files: [String: String] = ["package.json": "{}", "package-lock.json": "{}"]
    )
        async throws
    {
        try write("projects/app/.gitignore", ignore)
        for (name, text) in files { try write("projects/app/" + name, text) }
        try await git("init", "-q")
        try await git(["add", "--", ".gitignore"] + files.keys.sorted())
        try await git("commit", "-qm", "Fixture")
    }

    func git(_ arguments: [String]) async throws {
        _ = try await Git(at: repo).run(arguments, timeout: 5)
    }

    /// Ages every item below `path`, deepest first and without following links, so folder times stay old too.
    func age(_ path: String = "", to date: Date? = nil) throws {
        let start = path.isEmpty ? root : url(path)
        let items =
            (FileManager.default.enumerator(at: start, includingPropertiesForKeys: nil)?.allObjects as? [URL])
            ?? []
        for item in items.sorted(by: { $0.path.count > $1.path.count }) + [start] {
            try Self.stamp(item, date ?? old)
        }
    }

    /// Marks each path as changed at the survey clock, as a write at `now` would.
    func touch(_ paths: String...) throws {
        for path in paths { try Self.stamp(url(path), now) }
    }

    private static func stamp(_ item: URL, _ date: Date) throws {
        let time = timeval(tv_sec: Int(date.timeIntervalSince1970), tv_usec: 0)
        try #require(lutimes(item.path, [time, time]) == 0)
    }

    func context(
        holders: [Liveness.Holder] = [], programs: Set<String> = [], now: Date? = nil
    ) -> TidyContext {
        TidyContext(
            home: home, temporary: root, now: now ?? self.now,
            liveness: Liveness(holders: holders, programs: programs, complete: true),
            policy: TidyPolicy(), projectFolders: [projects])
    }
}

/// The command shapes the engine's executor allows. After tidy/engine lands, assert `TidyExecutor.allowed` instead.
private func allowlisted(_ action: TidyAction, home: URL) -> Bool {
    guard action.kind == .command, let executable = action.arguments.first else { return false }
    let arguments = Array(action.arguments.dropFirst())
    switch executable {
    case Toolchain.xcrun:
        return arguments.count == 3 && arguments.prefix(2) == ["simctl", "delete"]
            && SimulatorDevice.isUDID(arguments[2])
    case _ where DockerBuildCacheRule.executables.contains(executable):
        return arguments == DockerBuildCacheRule.arguments
    default:
        return CacheTool.all.contains {
            $0.executables(home: home).contains(executable) && $0.arguments == arguments
        }
    }
}

@Suite(.attended) struct ToolchainRulesTests {
    let dependencies = IdleDependenciesRule()
    let outputs = IdleBuildOutputsRule()

    @Test func ignoredUntrackedIdleNodeModulesIsFoundOnceAndRevalidates() async throws {
        let f = try ToolchainFixture()
        try await f.checkout()
        try f.write("projects/app/node_modules/left-pad/index.js")
        try f.write("projects/app/node_modules/left-pad/node_modules/inner/index.js")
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
        try f.touch("projects/app/package.json")
        await #expect(throws: Failure.self) { try await dependencies.revalidate(finding, in: context) }
    }

    @Test(arguments: [
        "projects/app", "projects/app/node_modules", "projects/app/node_modules/.vite/deps",
        "projects/app/package.json", "projects/app/package-lock.json",
    ])
    func recentDependencyEvidenceIsRejectedBeforeGit(_ path: String) async throws {
        // No Git checkout. Reaching rev-parse would return the wrong reason.
        let f = try ToolchainFixture()
        try f.write("projects/app/package.json")
        try f.write("projects/app/package-lock.json")
        try f.write("projects/app/node_modules/.vite/deps/cache.js")
        try f.touch(path)
        do {
            _ = try await dependencies.evaluate(
                f.repo.appending(path: "node_modules"), context: f.context(), discovery: DependencyDiscovery())
            Issue.record("The recent install was offered.")
        } catch let failure as Failure {
            #expect(failure.errorDescription == "The checkout changed in the last 336 hours.")
        }
    }

    @Test func aRecentCheckoutIndexPrecedesIgnoreAndTreeChecks() async throws {
        let f = try ToolchainFixture()
        // A nested marker requires a tree walk. A marker on node_modules itself is an immediate veto.
        try await f.checkout(ignore: "")
        try f.write("projects/app/node_modules/lib/.mutx-keep")
        try f.touch("projects/app/.git/index")
        do {
            _ = try await dependencies.evaluate(
                f.repo.appending(path: "node_modules"), context: f.context(), discovery: DependencyDiscovery())
            Issue.record("The active checkout was offered.")
        } catch let failure as Failure {
            #expect(failure.errorDescription == "The checkout changed in the last 336 hours.")
        }
    }

    @Test func aKeepMarkerOnTheDependencyFolderIsAnImmediateVeto() async throws {
        let f = try ToolchainFixture()
        try await f.checkout(ignore: "")
        try f.write("projects/app/node_modules/.mutx-keep")
        try f.touch("projects/app/.git/index")
        do {
            _ = try await dependencies.evaluate(
                f.repo.appending(path: "node_modules"), context: f.context(), discovery: DependencyDiscovery())
            Issue.record("A protected dependency folder was offered.")
        } catch let failure as Failure {
            #expect(failure.errorDescription == "It’s protected.")
        }
    }

    @Test func onlyOneDependencySurveyCanReuseTheCheckoutEditList() async throws {
        let f = try ToolchainFixture()
        try await f.checkout(files: [
            "package-lock.json": "{}", "packages/a/package.json": "{}", "packages/b/package.json": "{}",
            "src/main.js": "initial",
        ])
        for package in ["a", "b"] {
            try f.write("projects/app/packages/\(package)/node_modules/lib/index.js")
        }
        let context = f.context()
        let findings = try await dependencies.findings(in: context)
        try #require(findings.count == 2)

        let edits = CheckoutEdits()
        let first = try await Checkout(containing: f.repo.appending(path: "packages/a"))
        let second = try await Checkout(containing: f.repo.appending(path: "packages/b"))
        #expect(try await edits.date(in: first) == nil)
        // Neither the root, Git index nor an install changes when an editor saves a tracked file in place.
        try f.write("projects/app/src/main.js", "changed by an editor")
        try f.touch("projects/app/src/main.js")
        #expect(try await edits.date(in: second) == nil)
        #expect(try await dependencies.findings(in: context).isEmpty)
        for finding in findings {
            await #expect(throws: Failure.self) { try await dependencies.revalidate(finding, in: context) }
        }
    }

    @Test func trackedFileInsideKeepsNodeModules() async throws {
        let f = try ToolchainFixture()
        try await f.checkout()
        try f.write("projects/app/node_modules/patched/index.js")
        try await f.git("add", "-f", "--", "node_modules/patched/index.js")
        try await f.git("commit", "-qm", "Vendor")
        #expect(try await dependencies.findings(in: f.context()).isEmpty)
    }

    @Test func unignoredOrUnlockedNodeModulesIsKept() async throws {
        let f = try ToolchainFixture()
        try await f.checkout(ignore: "")
        try f.write("projects/app/node_modules/left-pad/index.js")
        #expect(try await dependencies.findings(in: f.context()).isEmpty)

        try f.write("projects/app/.gitignore", "node_modules/\n")
        #expect(try await dependencies.findings(in: f.context()).count == 1)

        try FileManager.default.removeItem(at: f.repo.appending(path: "package-lock.json"))
        #expect(try await dependencies.findings(in: f.context()).isEmpty)
    }

    @Test func editsAndToolCachesKeepTheCheckoutActive() async throws {
        let f = try ToolchainFixture()
        try await f.checkout(files: ["package.json": "{}", "package-lock.json": "{}", "src/index.js": "a"])
        try f.write("projects/app/node_modules/left-pad/index.js")
        #expect(try await dependencies.findings(in: f.context()).count == 1)

        // An editor saves a tracked file in place. No Git command runs and no stamped folder changes.
        try f.write("projects/app/src/index.js", "b")
        try f.touch("projects/app/src/index.js")
        #expect(try await dependencies.findings(in: f.context()).isEmpty)
        try f.age()
        #expect(try await dependencies.findings(in: f.context()).count == 1)

        try f.write("projects/app/src/new.js")
        try f.touch("projects/app/src/new.js")
        #expect(try await dependencies.findings(in: f.context()).isEmpty)
        try f.age()

        // A dev server writes its cache below node_modules, not to node_modules itself.
        try f.write("projects/app/node_modules/.vite/deps/old.js")
        #expect(try await dependencies.findings(in: f.context()).count == 1)
        try f.write("projects/app/node_modules/.vite/deps/react.js")
        try f.touch("projects/app/node_modules/.vite/deps/react.js", "projects/app/node_modules/.vite/deps")
        #expect(try await dependencies.findings(in: f.context()).isEmpty)
        try f.age()
        try f.write("projects/app/node_modules/.package-lock.json")
        try f.touch("projects/app/node_modules/.package-lock.json")
        #expect(try await dependencies.findings(in: f.context()).isEmpty)
    }

    @Test func lockfileAtTheCheckoutTopCounts() async throws {
        let f = try ToolchainFixture()
        try await f.checkout(files: [
            "package.json": "{}", "pnpm-lock.yaml": "", "packages/web/package.json": "{}",
        ])
        try f.write("projects/app/packages/web/node_modules/react/index.js")
        let findings = try await dependencies.findings(in: f.context())
        #expect(findings.map(\.path) == [f.repo.appending(path: "packages/web/node_modules").path])
        #expect(findings.first?.title == "node_modules in app/packages/web")
        #expect(findings.first?.detail.contains("pnpm install --frozen-lockfile") == true)
    }

    @Test(arguments: [
        (".venv", "pyproject.toml", "uv.lock", "uv sync"),
        ("venv", "requirements.txt", "requirements.txt", "pip install -r requirements.txt"),
        (".build", "Package.swift", "", "swift build"),
        ("target", "Cargo.toml", "", "cargo build"),
        ("Pods", "Podfile.lock", "", "pod install"),
        (".gradle", "build.gradle", "", "./gradlew build"),
        (".next", "package.json", "", "next build"),
        (".pytest_cache", "pyproject.toml", "", "pytest"),
        (".dart_tool", "pubspec.yaml", "pubspec.lock", "dart pub get"),
        (".terraform", "main.tf", ".terraform.lock.hcl", "terraform init"),
        ("dist-newstyle", "app.cabal", "", "cabal build"),
    ])
    func otherKinds(folder: String, manifest: String, lock: String, rebuild: String) async throws {
        let f = try ToolchainFixture()
        var files = [manifest: ""]
        if !lock.isEmpty { files[lock] = "" }
        try await f.checkout(ignore: folder + "/\n", files: files)
        let root = "projects/app/\(folder)"
        if folder == ".venv" || folder == "venv" { try f.environment(root) }
        let file = root + "/lib/file"
        try f.write(file)
        let kind = try #require(DependencyKind.named(folder))
        let (rule, other): (any DependencyFolderRule, any DependencyFolderRule) =
            kind.builds ? (outputs, dependencies) : (dependencies, outputs)
        let findings = try await rule.findings(in: f.context())
        #expect(findings.map(\.path) == [f.repo.appending(path: folder).path])
        let restore = kind.builds ? "The next build recreates it (\(rebuild))." : "Restore it with \(rebuild)."
        #expect(findings.first?.detail.contains(restore) == true)
        #expect(try await other.findings(in: f.context()).isEmpty)
        #expect(rule.territory(in: f.context()).map(\.path) == [f.repo.appending(path: folder).path])
        #expect(other.territory(in: f.context()).isEmpty)

        // Build output counts its own newest write; installed packages don't.
        try f.write(file, "new")
        try f.touch(file)
        #expect(try await rule.findings(in: f.context()).isEmpty == kind.builds)
    }

    @Test func ignoredBuildFolderKeepsAnIndependentCheckoutOnScanAndRevalidation() async throws {
        let f = try ToolchainFixture()
        try await f.checkout(ignore: ".build/\n", files: ["Package.swift": ""])
        try f.write("projects/app/.build/checkouts/package/source.swift")
        try f.age()
        let finding = try #require(try await outputs.findings(in: f.context()).first)
        let package = f.url("projects/app/.build/checkouts/package")
        _ = try await Git(at: package).run(["init", "-q"])
        try f.age()
        #expect(try await outputs.findings(in: f.context()).isEmpty)
        await #expect(throws: Failure.self) {
            try await outputs.revalidate(finding, in: f.context())
        }
        #expect(FileManager.default.fileExists(atPath: package.appending(path: "source.swift").path))
    }

    @Test func buildOutputIsRegenerableAndGoesAfterThreeIdleDays() async throws {
        #expect(
            outputs.safety == .regenerable && outputs.defaultMode == .automatic && outputs.defaultHours == 72)
        #expect(dependencies.safety == .recoverable && dependencies.defaultMode == .review)
        #expect(outputs.graceHours == nil && dependencies.graceHours == nil)
        #expect(
            DependencyKind.all.filter(\.builds).map(\.name).sorted() == [
                ".angular", ".build", ".dart_tool", ".gradle", ".mypy_cache", ".next", ".nox", ".nuxt",
                ".parcel-cache", ".pytest_cache", ".ruff_cache", ".stack-work", ".svelte-kit", ".tox", ".turbo",
                ".zig-cache", "DerivedData", "dist-newstyle", "target", "zig-cache",
            ])
        let f = try ToolchainFixture()
        try await f.checkout(
            ignore: "node_modules/\n.build/\n",
            files: ["package.json": "{}", "package-lock.json": "{}", "Package.swift": ""])
        try f.write("projects/app/node_modules/left-pad/index.js")
        try f.write("projects/app/.build/debug/app.o")
        let build = f.repo.appending(path: ".build").path

        // Four idle days: build output qualifies, dependencies wait for two weeks.
        try f.age(to: f.now.addingTimeInterval(-4 * 86_400))
        let context = f.context()
        let found = try await outputs.findings(in: context)
        #expect(found.map(\.path) == [build])
        #expect(try await dependencies.findings(in: context).isEmpty)
        let finding = try #require(found.first)
        #expect(finding.action == .trash && finding.owner == "SwiftPM" && finding.bytes > 0)
        #expect(finding.fingerprint == (try Fingerprint.of(URL(filePath: build))))
        try await outputs.revalidate(finding, in: context)

        // Two idle days are too few, and a process in the checkout keeps it.
        try f.age(to: f.now.addingTimeInterval(-2 * 86_400))
        #expect(try await outputs.findings(in: f.context()).isEmpty)
        try f.age()
        let held = f.context(holders: [Liveness.Holder(pid: 3, name: "swift-build", path: f.repo.path)])
        #expect(try await outputs.findings(in: held).isEmpty)
        await #expect(throws: Failure.self) { try await outputs.revalidate(finding, in: held) }

        // A tree MUTX can't read completely has no trustworthy newest write.
        let locked = f.url("projects/app/.build/locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try #require(chmod(locked.path, 0) == 0)
        defer { chmod(locked.path, 0o755) }
        #expect(try await outputs.findings(in: f.context()).isEmpty)
        try #require(chmod(locked.path, 0o755) == 0)
        try f.age()
        #expect(try await outputs.findings(in: f.context()).map(\.path) == [build])

        // The manifest must be tracked.
        try await f.git("rm", "-q", "--cached", "--", "Package.swift")
        try await f.git("commit", "-qm", "Untrack")
        try f.age()
        #expect(try await outputs.findings(in: f.context()).isEmpty)
    }

    @Test func virtualEnvironmentNeedsALockfile() async throws {
        let f = try ToolchainFixture()
        try await f.checkout(ignore: ".venv/\n", files: ["pyproject.toml": ""])
        try f.environment("projects/app/.venv")
        #expect(try await dependencies.findings(in: f.context()).isEmpty)
    }

    @Test func protectsHiddenPersonalFilesInsideRebuildableTreesEvenAfterPlanning() async throws {
        let f = try ToolchainFixture()
        try await f.checkout(
            ignore: "node_modules/\n.build/\n.venv/\n",
            files: [
                "package.json": "{}", "package-lock.json": "{}", "Package.swift": "",
                "pyproject.toml": "", "uv.lock": "",
            ])
        try f.write("projects/app/node_modules/lib/.hidden/.env.example")
        try f.write("projects/app/.build/debug/build.db")
        try f.environment("projects/app/.venv")
        let context = f.context()
        let installs = try await dependencies.findings(in: context)
        try #require(installs.count == 2)
        let build = try #require(try await outputs.findings(in: context).first)

        try f.write("projects/app/node_modules/lib/.hidden/.env.production")
        try f.write("projects/app/.build/debug/signing.p12")
        try f.write("projects/app/.venv/lib/python3.13/site-packages/.envrc")
        for finding in installs {
            try Fingerprint.verify(try #require(finding.url), finding.fingerprint)
            await #expect(throws: Failure.self) { try await dependencies.revalidate(finding, in: context) }
        }
        await #expect(throws: Failure.self) { try await outputs.revalidate(build, in: context) }
        #expect(try await dependencies.findings(in: f.context()).isEmpty)
        #expect(try await outputs.findings(in: f.context()).isEmpty)
    }

    @Test func aToolOwnedCacheIsRecheckedEvenWithoutAnIdleCutoff() async throws {
        let f = try ToolchainFixture()
        try f.executable("home/.local/bin/uv")
        try f.write("home/.cache/uv/archive/cache.data")
        let rule = CacheToolRule.packageManagers
        let finding = try #require(try await rule.findings(in: f.context()).first)
        #expect(finding.action.kind == .command)
        try await rule.revalidate(finding, in: f.context())
        try f.write("home/.cache/uv/archive/credentials.json")
        try Fingerprint.verify(try #require(finding.url), finding.fingerprint)
        await #expect(throws: Failure.self) { try await rule.revalidate(finding, in: f.context()) }
        #expect(try await rule.findings(in: f.context()).isEmpty)
    }

    @Test(arguments: [".venv", "venv"])
    func keepsEvidenceBesideInstalledPythonPackages(_ name: String) async throws {
        let f = try ToolchainFixture()
        try await f.checkout(ignore: "\(name)/\n", files: ["platform/pyproject.toml": "", "uv.lock": ""])
        let root = "projects/app/platform/\(name)"
        try f.environment(root)
        for file in [".gitignore", ".lock", "CACHEDIR.TAG", "include/header.h", "share/man/tool.1"] {
            try f.write(root + "/" + file)
        }
        try f.link(root + "/lib64", to: root + "/lib")
        let context = f.context()
        let finding = try #require(try await dependencies.findings(in: context).first)
        try await dependencies.revalidate(finding, in: context)

        try f.write(root + "/ui-evidence/screen.png")
        #expect(try await dependencies.findings(in: context).isEmpty)
        await #expect(throws: Failure.self) { try await dependencies.revalidate(finding, in: context) }

        // Even a plan from an earlier version with the current fingerprint must be refused.
        let legacy = TidyFinding(
            rule: finding.rule, path: finding.path, title: finding.title, detail: finding.detail,
            bytes: finding.bytes, lastActivity: finding.lastActivity, owner: finding.owner,
            action: finding.action, fingerprint: try Fingerprint.of(f.url(root)))
        await #expect(throws: Failure.self) { try await dependencies.revalidate(legacy, in: context) }
    }

    @Test func virtualEnvironmentRequiresAnUnambiguousLayout() throws {
        let f = try ToolchainFixture()
        try f.environment("venv")
        let folder = f.url("venv")
        #expect(PythonEnvironment.isStandard(folder))
        try f.link(".venv", to: "venv")
        #expect(!PythonEnvironment.isStandard(f.url(".venv")))
        for extra in ["replay/result.json", ".private", "notes.md", "CACHEDIR.TAG/notes"] {
            try f.write("venv/" + extra)
            #expect(!PythonEnvironment.isStandard(folder), "\(extra)")
            let first = try #require(extra.split(separator: "/").first)
            try FileManager.default.removeItem(at: folder.appending(path: String(first)))
        }
        try FileManager.default.removeItem(at: folder.appending(path: "pyvenv.cfg"))
        #expect(!PythonEnvironment.isStandard(folder))
        try f.link("venv/pyvenv.cfg", to: "venv/bin/activate")
        #expect(!PythonEnvironment.isStandard(folder))
    }

    @Test func mixedCaseEnvironmentAlsoProtectsNestedBuildsAndCaches() async throws {
        let f = try ToolchainFixture()
        try await f.checkout(ignore: ".next/\n", files: [".Venv/replay/package.json": "{}"])
        let project = "projects/app/.Venv/replay"
        let cache = project + "/.next/cache/webpack"
        try f.write(cache + "/client-production/index.pack.gz")
        try f.age(to: Date().addingTimeInterval(-60 * 86_400))
        #expect(DependencyScan.walk([f.projects]).folders.isEmpty)
        #expect(DependencyScan.walk([f.url(project)]).folders.isEmpty)
        await #expect(throws: Failure.self) {
            try await outputs.evaluate(
                f.url(project + "/.next"), context: f.context(), discovery: DependencyDiscovery())
        }
        await #expect(throws: Failure.self) {
            try await BuildCachesRule().evaluate(f.url(cache), context: f.context())
        }
    }

    @Test func linkedWorktreesAreSearchedAndLinkedFoldersCountTheirUsers() async throws {
        let f = try ToolchainFixture()
        try await f.checkout(
            ignore: "node_modules\n.build/\n",
            files: ["package.json": "{}", "package-lock.json": "{}", "Package.swift": ""])
        let worktree = f.url("tmp/wt")
        try await f.git("worktree", "add", "-q", "--detach", worktree.path)
        try f.write("projects/app/node_modules/left-pad/index.js")
        try f.write("tmp/wt/.build/debug/app.o")
        try f.link("tmp/wt/node_modules", to: "projects/app/node_modules")

        #expect(
            try await dependencies.findings(in: f.context()).map(\.path) == [
                f.repo.appending(path: "node_modules").path
            ])
        #expect(
            try await outputs.findings(in: f.context()).map(\.path) == [worktree.appending(path: ".build").path]
        )

        let held = f.context(holders: [Liveness.Holder(pid: 7, name: "node", path: worktree.path)])
        #expect(try await dependencies.findings(in: held).isEmpty)
        #expect(try await outputs.findings(in: held).isEmpty)

        try f.write("tmp/wt/notes.md")
        try f.touch("tmp/wt/notes.md")
        #expect(try await dependencies.findings(in: f.context()).isEmpty)
    }

    @Test func discoveryReportsWhereItStopped() throws {
        let f = try ToolchainFixture()
        for name in ["a", "b", "c", "d"] { try f.write("projects/\(name)/x/file") }
        try f.link("projects/a/node_modules", to: "projects/b")
        let full = DependencyScan.walk([f.projects])
        #expect(full.stopped == nil)
        #expect(full.links(to: f.url("projects/b")).map(\.lastPathComponent) == ["node_modules"])
        #expect(full.folders.isEmpty)
        #expect(DependencyScan.walk([f.projects], budget: 3).stopped != nil)
    }

    @Test func threadedDiscoveryFindsWhatTheOrderedWalkFindsInItsOrder() throws {
        let f = try ToolchainFixture()
        for index in 0..<40 {
            let project = "projects/group\(index % 5)/app\(index)"
            try f.write(project + "/package.json", "{}")
            try f.write(project + "/node_modules/left-pad/index.js")
            try f.write(project + "/src/one/two/three/four/five/file")
            if index % 3 == 0 { try f.environment(project + "/.venv") }
            if index % 4 == 0 {
                try f.write(project + "/vendor/keep")
                try f.link(project + "/vendor/node_modules", to: "projects/group0/app0/node_modules")
            }
        }
        // A linked worktree outside the roots, found through its checkout's Git directory.
        try f.write("elsewhere/feature/node_modules/pkg/index.js")
        try f.write("projects/group1/app1/.git/worktrees/feature/gitdir", f.url("elsewhere/feature/.git").path)
        let roots = [f.projects, f.url("projects/group2")]
        let threaded = DependencyScan.walk(roots)
        let ordered = DependencyScan.ordered(roots)
        #expect(threaded.stopped == nil)
        #expect(threaded.folders.count == 55)
        #expect(threaded.folders == ordered.folders)
        #expect(threaded.links == ordered.links)
        for budget in [1, 20, 120, 400] {
            let short = DependencyScan.walk(roots, budget: budget)
            let expected = DependencyScan.ordered(roots, budget: budget)
            #expect(short.stopped == expected.stopped)
            #expect(short.folders == expected.folders)
            #expect(short.links == expected.links)
        }
    }

    @Test func buildCachesWrapBuildReview() async throws {
        let f = try ToolchainFixture()
        try await f.checkout(ignore: ".next/\n")
        try f.write("projects/app/.next/cache/webpack/client-production/index.pack.gz")
        // BuildReview reads only mtime and judges it by the real clock, so this survey runs on that clock.
        let now = Date()
        try f.age(to: now.addingTimeInterval(-60 * 86_400))
        let rule = BuildCachesRule()
        let findings = try await rule.findings(in: f.context(now: now))
        #expect(findings.map(\.path) == [f.repo.appending(path: ".next/cache/webpack").path])
        #expect(findings.first?.detail.contains("60 days") == true)
        try await rule.revalidate(try #require(findings.first), in: f.context(now: now))

        let sandbox = try TidyFixture()
        let context = f.context()
        let plan = TidyPlan(findings: findings, created: context.now)
        var elsewhere = rule
        elsewhere.roots = { _ in [sandbox.home] }
        var excluded = sandbox.executor([elsewhere])
        excluded.clock = { context.now }
        let refused = await excluded.apply(plan, trigger: .manual, context: context)
        #expect(refused.entries.isEmpty && refused.skipped.first?.reason.contains("outside") == true)

        var executor = sandbox.executor([rule])
        executor.clock = { context.now }
        let run = await executor.apply(plan, trigger: .manual, context: context)
        #expect(run.skipped.isEmpty && run.entries.map(\.state) == [.trashed])
        let target = try #require(run.entries.first?.trashed)
        #expect(target.hasPrefix(sandbox.trash.path + "/"))
        #expect(FileManager.default.fileExists(atPath: target + "/client-production/index.pack.gz"))
        #expect(!FileManager.default.fileExists(atPath: f.repo.appending(path: ".next/cache/webpack").path))
        #expect(FileManager.default.fileExists(atPath: f.repo.appending(path: "package.json").path))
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
        let rule = PlaywrightBrowsersRule()
        let names = { try await rule.findings(in: f.context()).compactMap { $0.url?.lastPathComponent } }
        #expect(try await names() == ["chromium-9000", "ffmpeg-9011"])

        try f.write(
            "elsewhere/playwright-core/browsers.json",
            #"{"browsers":[{"name":"ffmpeg","revision":"9013","revisionOverrides":{"mac14":"9011"}}]}"#)
        try f.write(cache + ".links/abc", f.url("elsewhere/playwright-core").path + "\n")
        #expect(try await names() == ["chromium-9000"])

        try f.write(
            "home/.bun/install/global/node_modules/playwright-core/browsers.json",
            #"{"browsers":[{"name":"chromium","revision":"9000"}]}"#)
        #expect(try await names().isEmpty)

        try f.write("projects/app/node_modules/playwright-core/browsers.json", "not json")
        await #expect(throws: Failure.self) { try await rule.findings(in: f.context()) }
    }

    @Test func puppeteerKeepsPinnedAndNewestBuilds() async throws {
        let f = try ToolchainFixture()
        let cache = "home/.cache/puppeteer/"
        for name in [
            "chrome/mac_arm-120.0.1", "chrome/mac_arm-121.0.2", "chrome/mac_arm-122.0.3",
            "chrome-headless-shell/mac_arm-119.0.1", "chrome-headless-shell/mac_arm-121.0.2",
        ] {
            try f.write(cache + name + "/chrome")
        }
        let revisions = "projects/app/node_modules/puppeteer-core/lib/cjs/puppeteer/revisions.js"
        try f.write(
            revisions,
            "exports.PUPPETEER_REVISIONS = Object.freeze({ chrome: '120.0.1', 'chrome-headless-shell': '121.0.2', firefox: 'stable_1' });"
        )
        let rule = PuppeteerBrowsersRule()
        let found = try await rule.findings(in: f.context())
        #expect(
            found.compactMap(\.path) == [
                f.url(cache + "chrome/mac_arm-121.0.2").path,
                f.url(cache + "chrome-headless-shell/mac_arm-119.0.1").path,
            ])
        try await rule.revalidate(try #require(found.first), in: f.context())

        try f.write(revisions, "module.exports = {}")
        await #expect(throws: Failure.self) { try await rule.findings(in: f.context()) }
    }

    @Test func derivedDataWaitsForXcodeBuilds() async throws {
        let f = try ToolchainFixture()
        let root = "home/Library/Developer/Xcode/DerivedData/"
        try f.write(root + "App-abcdefghijklmnopqrstuvwxyzab/Build/Products/app.o")
        try f.write(root + "ModuleCache.noindex/x.pcm")
        let rule = XcodeDerivedDataRule()
        let found = try await rule.findings(in: f.context())
        #expect(found.map(\.title) == ["DerivedData for App"])
        let finding = try #require(found.first)
        try await rule.revalidate(finding, in: f.context())
        for builder in ["xcodebuild", "XCBBuildService", "SWBBuildService"] {
            let building = f.context(programs: [builder])
            #expect(try await rule.findings(in: building).isEmpty)
            await #expect(throws: Failure.self) { try await rule.revalidate(finding, in: building) }
        }
        let path = try #require(finding.path)
        let held = f.context(holders: [Liveness.Holder(pid: 9, name: "SourceKitService", path: path)])
        #expect(try await rule.findings(in: held).isEmpty)
    }

    @Test func deviceSupportKeepsTheNewestTwoVersions() async throws {
        let f = try ToolchainFixture()
        let platform = "home/Library/Developer/Xcode/iOS DeviceSupport/"
        let versions = [
            "iPhone16,2 17.0 (21A1)", "iPhone16,2 18.0 (22A1)", "19.0 (23A1)", "iPhone16,2 20.0 (24A1) arm64e",
        ]
        // The oldest version was copied last, as when an old test device connects.
        for (offset, version) in versions.enumerated() {
            try f.write(platform + version + "/Symbols/dyld")
            try f.age(platform + version, to: f.old.addingTimeInterval(-Double(offset) * 3600))
        }
        let rule = XcodeDeviceSupportRule()
        let names = {
            try await rule.findings(in: f.context()).compactMap { $0.url?.lastPathComponent }.sorted()
        }
        #expect(try await names() == Array(versions.prefix(2)))

        // Without readable versions, the most recently copied folders stay.
        try f.write(platform + "Unknown/Symbols/dyld")
        try f.age(platform + "Unknown", to: f.old.addingTimeInterval(-86_400))
        #expect(try await names() == [versions[2], "Unknown", versions[3]])
    }

    static let simctl = Data(
        #"""
        {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[
          {"udid":"A37CF0A6-A86D-4875-8729-81D17BA7C2B3","name":"Booted","state":"Booted","isAvailable":true,"lastUsedAt":"2026-01-01T00:00:00Z"},
          {"udid":"A0DDC522-4FDB-4C4D-922D-969AA40CABEF","name":"Old","state":"Shutdown","isAvailable":true,"lastBootedAt":"2026-01-01T00:00:00Z"},
          {"udid":"F5460FB2-D039-4933-B203-E19958D09F13","name":"Recent","state":"Shutdown","isAvailable":true,"lastUsedAt":"2099-01-01T00:00:00.250Z"},
          {"udid":"0D3E3C2A-5C4B-4B0B-9E55-0A9B4C1E2F30","name":"Odd date","state":"Shutdown","isAvailable":true,"lastUsedAt":"yesterday"},
          {"udid":"246F9ECD-6D3C-404D-A01B-F1FD1014E3C0","name":"Fresh iPad","state":"Shutdown","isAvailable":true},
          {"udid":"931B94CA-26F1-40E1-8411-A1DCBC048DB7","name":"Orphan","state":"Shutdown","isAvailable":false},
          {"udid":"../../escape","name":"Bad","state":"Shutdown","isAvailable":false},
          {"udid":"11111111-2222-3333-4444-555555555555","name":"Unknown","state":"Shutdown"}
        ]}}
        """#.utf8)

    @Test func simctlDevicesParseAndQualify() async throws {
        let devices = try SimulatorDevice.parse(Self.simctl)
        #expect(devices.count == 5)
        #expect(!devices.contains { $0.name == "Odd date" })
        let old = try #require(devices.first { $0.name == "Old" })
        #expect(old.runtime == "com.apple.CoreSimulator.SimRuntime.iOS-27-0")
        #expect(old.lastUsed == (try Date("2026-01-01T00:00:00Z", strategy: .iso8601)))
        #expect(devices.first { $0.name == "Recent" }?.lastUsed != nil)
        #expect(devices.first { $0.name == "Fresh iPad" }?.lastUsed == nil)

        let f = try ToolchainFixture()
        for device in devices {
            try f.write("home/Library/Developer/CoreSimulator/Devices/\(device.udid)/device.plist")
        }
        let data = Self.simctl
        let unused = SimulatorRule(unavailable: false, list: { _ in data })
        let unavailable = SimulatorRule(unavailable: true, list: { _ in data })
        let context = f.context()
        let found = try await unused.findings(in: context)
        #expect(found.map(\.title).sorted() == ["Fresh iPad (iOS-27-0)", "Old (iOS-27-0)"])
        var policy = TidyPolicy()
        policy.automatic = true
        for rule in [unused, unavailable] {
            policy.modes[rule.id] = .automatic
            policy.consented.append(rule.id)
            #expect(rule.safety == .irreplaceable)
            #expect(policy.unattendedMode(for: rule) == .review)
        }
        let orphan = try await unavailable.findings(in: context)
        #expect(
            orphan.map(\.action.arguments) == [
                [Toolchain.xcrun, "simctl", "delete", "931B94CA-26F1-40E1-8411-A1DCBC048DB7"]
            ])
        for finding in found + orphan {
            #expect(allowlisted(finding.action, home: f.home))
            #expect(finding.detail.contains("can’t be undone"))
            try await (finding.rule == unused.id ? unused : unavailable).revalidate(finding, in: context)
        }
        #expect(try await SimulatorRule(unavailable: false, list: { _ in nil }).findings(in: context).isEmpty)
    }

    @Test func commandFindingsUseOnlyAllowlistedExecutables() async throws {
        let f = try ToolchainFixture()
        try f.executable("home/.local/bin/uv")
        try f.write("home/.cache/uv/wheels/a.whl")
        let findings = try await CacheToolRule.packageManagers.findings(in: f.context())
        let uv = try #require(findings.first { $0.owner == "uv" })
        #expect(uv.action.arguments.dropFirst().elementsEqual(["cache", "prune"]))
        #expect(uv.bytes > 0)
        for finding in findings { #expect(allowlisted(finding.action, home: f.home)) }
        try await CacheToolRule.packageManagers.revalidate(uv, in: f.context())

        #expect(!allowlisted(TidyAction(.command, ["/bin/rm", "-rf", "/"]), home: f.home))
        #expect(!allowlisted(TidyAction(.command, [Toolchain.xcrun, "simctl", "delete", "all"]), home: f.home))
        #expect(
            !allowlisted(
                TidyAction(.command, [f.url("home/.local/bin/uv").path, "cache", "clean"]), home: f.home))
        #expect(
            allowlisted(
                TidyAction(.command, ["/opt/homebrew/bin/docker"] + DockerBuildCacheRule.arguments),
                home: f.home))
        #expect(try await DockerBuildCacheRule(candidates: []).findings(in: f.context()).isEmpty)
    }

    @Test func everyCacheToolNamesOnlyItsOwnCache() {
        let home = URL(filePath: "/Users/me", directoryHint: .isDirectory)
        for tool in CacheTool.all {
            let cache = CacheTool.expand("~/" + tool.cache, home: home)
            var environment = tool.environment
            if tool.owner == "npm" {
                let base = environment.removeValue(forKey: "npm_config_cache") ?? ""
                #expect(CacheTool.expand(base, home: home) + "/_cacache" == cache)
            }
            if tool.owner == "uv" { #expect(environment["UV_CACHE_DIR"] == "~/" + tool.cache) }
            for argument in tool.arguments + Array(environment.values) where argument.hasPrefix("~/") {
                #expect(CacheTool.expand(argument, home: home) == cache, "\(tool.owner)")
            }
            #expect(tool.candidates.isEmpty == tool.arguments.isEmpty, "\(tool.owner)")
            #expect(tool.candidates.allSatisfy { $0.hasPrefix("/") || $0.hasPrefix("~/") })
            for executable in tool.executables(home: home) {
                let command = [executable] + tool.arguments.map { CacheTool.expand($0, home: home) }
                #expect(TidyExecutor.allowed(command, home: home.path), "\(command)")
                #expect(CacheTool.matching(command, home: home)?.owner == tool.owner)
            }
            #expect(tool.owner == "uv" || tool.owner == "npm" || !tool.users.isEmpty, "\(tool.owner)")
        }
        let owners = CacheTool.all.map(\.owner)
        #expect(Set(owners).count == owners.count)
        // The idle area rules no longer claim the folders these tools clear.
        let areas = (IdleCacheRule.appCaches.areas + IdleCacheRule.downloadCaches.areas).map(\.path)
        #expect(Set(areas).isDisjoint(with: CacheTool.all.map(\.cache)))
    }

    @Test func idleToolCachesUseTheirCommandOrTrashAndWaitForTheirUsers() async throws {
        let f = try ToolchainFixture()
        try f.executable("home/bin/pip3")
        let pip = CacheTool(
            owner: "pip", title: "Purge the pip cache", cache: "Library/Caches/pip", candidates: ["~/bin/pip3"],
            arguments: ["--cache-dir", "~/Library/Caches/pip", "cache", "purge"], detail: "", users: ["pip"])
        let rule = CacheToolRule(
            id: "test-caches", title: "", summary: "", safety: .recoverable, defaultHours: 720,
            tools: [pip] + CacheTool.downloads.filter { $0.candidates.isEmpty })
        try f.write("home/Library/Caches/pip/http-v2/a/b")
        try f.write("home/.bun/install/cache/left-pad@1.0.0/index.js")
        try f.write("home/.gradle/caches/modules-2/files-2.1/a.jar")
        let context = f.context()
        let found = try await rule.findings(in: context)
        #expect(found.compactMap(\.owner).sorted() == ["Bun", "Gradle", "pip"])
        let purge = try #require(found.first { $0.owner == "pip" })
        #expect(
            purge.action.arguments == [
                f.url("home/bin/pip3").path, "--cache-dir", f.url("home/Library/Caches/pip").path, "cache",
                "purge",
            ])
        #expect(found.filter { $0.owner != "pip" }.allSatisfy { $0.action == .trash && $0.bytes > 0 })
        for finding in found { try await rule.revalidate(finding, in: context) }

        // A Gradle daemon runs as java; the census names it by its main class.
        let daemon = Liveness.programs(name: "java") {
            [
                "-Xmx512m", "-cp", "/x/gradle-daemon-main-8.10.jar",
                "org.gradle.launcher.daemon.bootstrap.GradleDaemon",
            ]
        }
        let pip3 = Liveness.programs(name: "Python") { ["/opt/homebrew/bin/pip3", "install", "x"] }
        let busy = f.context(programs: daemon.union(pip3))
        #expect(try await rule.findings(in: busy).compactMap(\.owner) == ["Bun"])
        let gradle = try #require(found.first { $0.owner == "Gradle" })
        await #expect(throws: Failure.self) { try await rule.revalidate(gradle, in: busy) }

        // Used within the month: kept.
        try f.touch("home/.bun/install/cache/left-pad@1.0.0/index.js")
        #expect(try await rule.findings(in: f.context()).compactMap(\.owner).sorted() == ["Gradle", "pip"])
    }

    @Test func sharedBuildCachesAreRegenerableAndWaitForTheSimulator() async throws {
        let rule = CacheToolRule.builds
        #expect(rule.safety == .regenerable && rule.defaultMode == .automatic && rule.defaultHours == 168)
        #expect(
            CacheToolRule.downloads.safety == .recoverable && CacheToolRule.downloads.defaultMode == .review)
        let f = try ToolchainFixture()
        try f.write("home/Library/Developer/CoreSimulator/Caches/dyld/24A1/dyld_sim_shared_cache_arm64e")
        let simulator = try #require(try await rule.findings(in: f.context()).first { $0.owner == "Simulator" })
        #expect(simulator.action == .trash)
        for program in ["launchd_sim", "Simulator"] {
            #expect(
                try await rule.findings(in: f.context(programs: [program])).allSatisfy {
                    $0.owner != "Simulator"
                })
        }
        let go = try #require(CacheTool.builds.first { $0.owner == "Go" })
        #expect(go.environment == ["GOCACHE": "~/Library/Caches/go-build", "GOTOOLCHAIN": "local"])
    }

    @Test func dockerReportsItsImageWhenTheDaemonIsDown() async throws {
        let f = try ToolchainFixture()
        try f.executable("bin/docker")
        let rule = DockerBuildCacheRule(candidates: [f.url("bin/docker").path])
        #expect(try await rule.findings(in: f.context()).isEmpty)

        try f.write("home/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw")
        let findings = try await rule.findings(in: f.context())
        #expect(findings.count == 1)
        #expect(findings.first?.action == .report)
        #expect(findings.first?.bytes ?? 0 > 0)
        await #expect(throws: Failure.self) {
            try await rule.revalidate(try #require(findings.first), in: f.context())
        }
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

    @Test func homebrewDatesDownloadsByArrivalNotServerTime() async throws {
        let f = try ToolchainFixture()
        let downloads = "home/Library/Caches/Homebrew/downloads/"
        try f.write(downloads + "abc--jq-1.7.bottle.tar.gz")
        try f.write(downloads + "def--yq-4.0.bottle.tar.gz.incomplete")
        try f.write(downloads + "123--gh-2.0.bottle.tar.gz")
        try f.age(downloads + "123--gh-2.0.bottle.tar.gz", to: f.now.addingTimeInterval(-86_400))
        let rule = HomebrewCacheRule()
        #expect(try await rule.findings(in: f.context()).map(\.title) == ["jq-1.7.bottle.tar.gz"])
        #expect(try await rule.findings(in: f.context(programs: ["brew"])).isEmpty)

        // curl --remote-time sets an old modification date on a file that just arrived, judged by the real clock.
        let now = Date()
        try f.age(downloads, to: now.addingTimeInterval(-60 * 86_400))
        #expect(try await rule.findings(in: f.context(now: now)).isEmpty)
    }
}
