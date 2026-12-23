import Foundation
import Testing

@testable import MUTXCore

private struct SweepFixture {
    let files: TidyFixture
    let developer: URL

    init() throws {
        let files = try TidyFixture()
        developer = try files.folder("home/Developer")
        self.files = files
    }

    func context(
        _ roots: [URL]? = nil, policy: TidyPolicy? = nil, hours: Double = 2,
        holder: URL? = nil, complete: Bool = true
    ) -> TidyContext {
        let holders = holder.map { [Liveness.Holder(pid: 17, name: "Builder", path: $0.path)] } ?? []
        return TidyContext(
            home: files.home, temporary: files.root, now: Date().addingTimeInterval(hours * 3600),
            liveness: Liveness(holders: holders, programs: [], complete: complete),
            policy: policy ?? files.policy, projectFolders: roots ?? [developer])
    }

    @discardableResult
    func file(_ path: String) throws -> URL { try files.file("home/Developer/" + path) }

    func cache(_ project: String) throws -> URL {
        try file(project + "/main.py")
        return try file(project + "/__pycache__/main.cpython-313.pyc").deletingLastPathComponent()
    }

    func git(_ project: String) async throws -> Git {
        let url = try files.folder("home/Developer/" + project)
        let git = Git(at: url)
        try await git.text("init", "--template=", "-q", "-b", "main")
        _ = try files.file("home/Developer/" + project + "/.gitignore", "__pycache__/\n.pytest_cache/\n")
        try await git.text("add", ".gitignore")
        try await git.text("commit", "-qm", "Initial")
        return git
    }
}

@Suite(.attended) struct DeveloperSweepTests {
    @Test func deepScratchMonoreposAndOverlappingRootsAreDiscoveredOnce() async throws {
        let f = try SweepFixture()
        let deep = "Scratch/one/two/three/four/five/six/seven/eight"
        let git = try await f.git(deep)
        let nested = try await f.git(deep + "/packages/nested")
        let cache = try f.cache(deep + "/packages/service")
        let scratch = try f.cache("Scratch/local")
        let legacy = try f.cache("Projects/legacy")
        let scan = await DeveloperSweep.scan(f.context([f.developer, f.developer.appending(path: "Scratch")]))
        #expect(scan.problems.isEmpty)
        #expect(scan.repositories.map(\.path).sorted() == [git.directory.path, nested.directory.path].sorted())
        #expect(scan.findings.compactMap(\.path).sorted() == [cache.path, scratch.path, legacy.path].sorted())
        #expect(scan.findings.allSatisfy { $0.action.kind == .trash && $0.bytes > 0 })
        #expect(TidyEngine.rule("developer-outputs") == nil)
        #expect(DeveloperOutputRule().defaultMode == .review)
    }

    @Test func manyProjectsAreEachFoundOnceWhicheverThreadListsThem() async throws {
        let f = try SweepFixture()
        let git = try await f.git("Group0/checkout")
        var caches = [try f.cache("Group0/checkout/packages/app").path]
        for index in 0..<48 {
            caches.append(try f.cache("Group\(index % 4)/project\(index)/one/two").path)
        }
        let first = await DeveloperSweep.scan(f.context())
        let second = await DeveloperSweep.scan(f.context())
        #expect(first.problems.isEmpty)
        #expect(first.repositories.map(\.path) == [git.directory.path])
        #expect(first.findings.compactMap(\.path).sorted() == caches.sorted())
        #expect(second.findings.map(\.id) == first.findings.map(\.id))
        #expect(second.repositories == first.repositories)
    }

    @Test func knownToolSignaturesCarrySpecificRecoverySteps() async throws {
        let f = try SweepFixture()
        let projects: [(String, [String])] = [
            (
                "python/.pytest_cache",
                [
                    "python/pyproject.toml", "python/.pytest_cache/CACHEDIR.TAG",
                    "python/.pytest_cache/v/cache/nodeids",
                ]
            ),
            (
                "python/.mypy_cache",
                ["python/.mypy_cache/CACHEDIR.TAG", "python/.mypy_cache/3.13/core.meta.json"]
            ),
            ("python/.ruff_cache", ["python/.ruff_cache/CACHEDIR.TAG", "python/.ruff_cache/0.8.0/123456"]),
            ("web/.next/cache/webpack", ["web/package.json", "web/.next/cache/webpack/client/0.pack.gz"]),
            ("web/.vite/deps", ["web/.vite/deps/_metadata.json", "web/.vite/deps/react.js"]),
            ("web/.turbo/cache", ["web/turbo.json", "web/.turbo/cache/abcd.tar.zst"]),
            (
                "ios/DerivedData/ModuleCache.noindex",
                [
                    "ios/Example.xcodeproj/project.pbxproj",
                    "ios/DerivedData/ModuleCache.noindex/A/Foundation.pcm",
                ]
            ),
            (
                "swift/.build",
                [
                    "swift/Package.swift", "swift/.build/build.db", "swift/.build/debug.yaml",
                    "swift/.build/arm64/debug/App.swift.o",
                ]
            ),
            (
                "rust/target",
                [
                    "rust/Cargo.toml", "rust/target/.rustc_info.json", "rust/target/CACHEDIR.TAG",
                    "rust/target/debug/deps/libexample.rlib",
                ]
            ),
            ("java/target/classes", ["java/pom.xml", "java/target/classes/com/example/App.class"]),
            ("android/build/classes", ["android/build.gradle.kts", "android/build/classes/Main.class"]),
            (
                "cmake/build",
                [
                    "cmake/CMakeLists.txt", "cmake/build/CMakeCache.txt", "cmake/build/Makefile",
                    "cmake/build/CMakeFiles/app.dir/main.cpp.o",
                ]
            ),
            (
                "dotnet/obj",
                [
                    "dotnet/test.csproj", "dotnet/obj/project.assets.json", "dotnet/obj/project.nuget.cache",
                    "dotnet/obj/Debug/test.dll",
                ]
            ),
            (
                "infra/.terraform/providers",
                [
                    "infra/main.tf", "infra/.terraform.lock.hcl",
                    "infra/.terraform/providers/registry/terraform-provider-local_v2.0",
                ]
            ),
        ]
        for (_, paths) in projects { for path in paths { try f.file(path) } }
        let context = f.context()
        let scan = await DeveloperSweep.scan(context)
        let expected = projects.map { f.developer.appending(path: $0.0).path }.sorted()
        #expect(scan.findings.compactMap(\.path).sorted() == expected)
        for finding in scan.findings {
            let path = try #require(finding.path)
            let rebuild = try #require(DeveloperSweep.rebuild(path))
            #expect(finding.detail.contains(rebuild))
            try await DeveloperOutputRule().revalidate(finding, in: context)
        }
    }

    @Test func ignoresNamesWithoutMatchingInputsAndRefusesNestedLocalWork() async throws {
        let f = try SweepFixture()
        for path in [
            "empty/build/classes/App.class", "missing/__pycache__/nothing.cpython-313.pyc",
            "ordinary/target/report.md", "ordinary/dist/finished.js", "ordinary/vendor/notes.py",
            "plain/package.json", "plain/node_modules/local/index.js", "plain/package-lock.json",
            "swift/Package.swift", "swift/.swiftpm/configuration/registries.json",
            "swift/.swiftpm/xcode/xcuserdata/breakpoints", "web/package.json", "web/.next/cache/webpack/0.pack",
            "web/.next/cache/webpack/drafts/my-note.txt", "docs/.git/info/objects",
            "protected/.mutx-keep", "hidden/__pycache__/.env.staging", "secret/__pycache__/key.pem",
            "state/__pycache__/database.sqlite", "session/__pycache__/current.jsonl",
            "nested/__pycache__/other/extra", "local/__pycache__/notes.txt",
        ] {
            try f.file(path)
        }
        for project in [
            "protected", "hidden", "secret", "state", "session", "nested", "local", ".claude/sessions",
        ] {
            _ = try f.cache(project)
        }
        let scan = await DeveloperSweep.scan(f.context())
        #expect(scan.findings.isEmpty)
    }

    @Test func unchangedFolderFingerprintCannotHideAnEditedPayloadOrManifest() async throws {
        let f = try SweepFixture()
        try f.file("store/package.json")
        let pack = try f.file("store/.next/cache/webpack/nested/0.pack")
        let context = f.context()
        let first = await DeveloperSweep.scan(context)
        let item = try #require(first.findings.first)
        try await DeveloperOutputRule().revalidate(item, in: context)
        try Data("changed".utf8).write(to: pack)
        try Fingerprint.verify(try #require(item.url), item.fingerprint)
        await #expect(throws: Failure.self) { try await DeveloperOutputRule().revalidate(item, in: context) }
        let rescanned = await DeveloperSweep.scan(context)
        let next = try #require(rescanned.findings.first)
        try Data("manifest changed".utf8).write(to: f.developer.appending(path: "store/package.json"))
        await #expect(throws: Failure.self) { try await DeveloperOutputRule().revalidate(next, in: context) }
        try f.file("store/.next/cache/webpack/nested/.env.production")
        #expect(await DeveloperSweep.scan(context).findings.isEmpty)
    }

    @Test func liveProtectedUnselectedAndRecentTargetsAreHeldAgainAtExecution() async throws {
        let f = try SweepFixture()
        let cache = try f.cache("local")
        let good = await DeveloperSweep.scan(f.context())
        let item = try #require(good.findings.first)
        var protecting = f.files.policy
        protecting.protect(cache)
        var off = f.files.policy
        off.modes[item.rule] = .off
        var waiting = f.files.policy
        waiting.hours[item.rule] = 24
        let contexts = [
            f.context([]), f.context(policy: protecting), f.context(policy: off), f.context(policy: waiting),
            f.context(hours: 0.5), f.context(holder: cache.deletingLastPathComponent()),
            f.context(complete: false),
        ]
        for context in contexts {
            #expect(await DeveloperSweep.scan(context).findings.isEmpty)
            await #expect(throws: Failure.self) {
                try await DeveloperOutputRule().revalidate(item, in: context)
            }
        }
        try f.file("local/__pycache__/.mutx-keep")
        await #expect(throws: Failure.self) {
            try await DeveloperOutputRule().revalidate(item, in: f.context())
        }
    }

    @Test func ignoresLinkedWorktreesSymlinksAndUnrelatedSources() async throws {
        let f = try SweepFixture()
        try f.file("worktree/.git")
        _ = try f.cache("worktree")
        let cache = try f.cache("unsafe")
        let link = cache.appending(path: "copy.cpython-313.pyc")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: try f.file("unsafe/copy.py"))
        let outside = try f.files.folder("home/elsewhere")
        let alias = f.developer.appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)
        _ = try f.files.file("home/elsewhere/main.py")
        _ = try f.files.file("home/elsewhere/__pycache__/main.cpython-313.pyc")
        let result = await DeveloperSweep.scan(f.context([f.developer, alias]))
        #expect(result.findings.isEmpty)
        #expect(result.repositories.isEmpty)
    }

    @Test func gitMustIgnoreTheOutputAndTrackNothingAtHeadOrInTheIndex() async throws {
        let f = try SweepFixture()
        let git = try await f.git("project")
        let tracked = try f.cache("project/lib")
        let safe = try f.cache("project/module")
        let root = git.directory.appending(path: "lib")
        let subfolder = f.context([root])
        let first = await DeveloperSweep.scan(subfolder)
        let item = try #require(first.findings.first)
        #expect(item.path == tracked.path)
        try await git.text("add", "-f", "--", "lib/__pycache__")
        await #expect(throws: Failure.self) { try await DeveloperOutputRule().revalidate(item, in: subfolder) }
        try await git.text("commit", "-qm", "Keep compiled fixture")
        try await git.text("rm", "--cached", "-r", "--", "lib/__pycache__")
        let after = await DeveloperSweep.scan(f.context())
        #expect(after.findings.compactMap(\.path) == [safe.path])
        _ = try f.files.file("home/Developer/project/.gitignore", "")
        #expect(await DeveloperSweep.scan(f.context()).findings.isEmpty)
    }

    @Test func npmNeedsAnInstallReceiptAndKeepsLaterChanges() async throws {
        let f = try SweepFixture()
        try f.file("web/package.json")
        try f.file("web/package-lock.json")
        let package = try f.file("web/node_modules/example/package.json")
        try f.file("web/node_modules/example/index.js")
        #expect(await DeveloperSweep.scan(f.context()).findings.isEmpty)
        try f.file("web/node_modules/.package-lock.json")
        let scan = await DeveloperSweep.scan(f.context())
        #expect(scan.findings.first?.owner == "npm")
        try Data("edited".utf8).write(to: package)
        #expect(await DeveloperSweep.scan(f.context()).findings.isEmpty)
    }
}

extension DeveloperSweepTests {
    @Test func retainsSourcesAndLinksWhileIsolatingPhysicalCompilerCaches() async throws {
        let f = try SweepFixture()
        try f.file("app/Package.swift")
        try f.file("app/.build/build.db")
        try f.file("app/.build/debug.yaml")
        try f.file("app/.build/checkouts/edited-package/file.swift")
        let cache = "app/.build/arm64-apple-macosx/debug/ModuleCache"
        try f.file(cache + "/Core.pcm")
        let built = f.developer.appending(path: "app/.build/arm64-apple-macosx/debug")
        try FileManager.default.createSymbolicLink(
            at: f.developer.appending(path: "app/.build/debug"), withDestinationURL: built)
        try f.file("app/.swiftpm/configuration/registries.json")
        try f.file("app/.swiftpm/xcode/DerivedData/ModuleCache.noindex/Swift.pcm")
        try f.file("rust/Cargo.toml")
        try f.file("rust/target/.rustc_info.json")
        try f.file("rust/target/debug/.cargo-lock")
        try f.file("rust/target/debug/scratch.md")
        try f.file("rust/target/debug/incremental/test/dep-graph.bin")
        let result = await DeveloperSweep.scan(f.context())
        let expected = [
            cache, "app/.swiftpm/xcode/DerivedData/ModuleCache.noindex", "rust/target/debug/incremental",
        ]
        #expect(
            result.findings.compactMap(\.path).sorted()
                == expected.map { f.developer.appending(path: $0).path }.sorted())
        for item in result.findings { try await DeveloperOutputRule().revalidate(item, in: f.context()) }
    }

    @Test func mediaContainersAndNestedRepositoryBoundariesRemainDistinct() async throws {
        let f = try SweepFixture()
        let media = try f.cache("Media/application")
        try f.file("app/package.json")
        try f.file("app/.next/cache/webpack/0.pack")
        let initial = await DeveloperSweep.scan(f.context())
        let item = try #require(initial.findings.first { $0.owner == "Next.js" })
        _ = try await f.git("app/.next")
        await #expect(throws: Failure.self) {
            try await DeveloperOutputRule().revalidate(item, in: f.context())
        }
        let final = await DeveloperSweep.scan(f.context())
        #expect(final.findings.compactMap(\.path) == [media.path])
    }

    @Test func cachesRequirePackageManagerFileShapes() async throws {
        let f = try SweepFixture()
        try f.file("web/package.json")
        try f.file("web/yarn.lock")
        try f.file("web/.yarn/cache/example-npm-1.0.0-1234567890-ab12.zip")
        try f.file("service/go.mod")
        try f.file("service/.cache/go-build/44/" + String(repeating: "4", count: 64) + "-d")
        let initial = await DeveloperSweep.scan(f.context())
        #expect(initial.findings.compactMap(\.owner).sorted() == ["Go", "Yarn"])
        try f.file("web/.yarn/cache/user.zip")
        try f.file("service/.cache/go-build/private.go")
        #expect(await DeveloperSweep.scan(f.context()).findings.isEmpty)
    }
}

extension DeveloperSweepTests {
    @Test func copiedVirtualEnvironmentNeedsItsOwnMatchingReceipts() async throws {
        let f = try SweepFixture()
        let root = "python/.venv"
        let packages = root + "/lib/python3.13/site-packages"
        try f.file("python/pyproject.toml")
        try f.file("python/uv.lock")
        try f.file(root + "/pyvenv.cfg")
        try f.file(root + "/bin/python")
        let source = try f.file(packages + "/sample/__init__.py")
        #expect(await DeveloperSweep.scan(f.context()).findings.isEmpty)
        try f.file(packages + "/sample-1.0.dist-info/RECORD")
        let ready = await DeveloperSweep.scan(f.context())
        let candidate = try #require(ready.findings.first)
        #expect(candidate.path == f.developer.appending(path: root).path)
        try await DeveloperOutputRule().revalidate(candidate, in: f.context())
        try Data("local patch".utf8).write(to: source)
        try f.file(packages + "/other-1.0.dist-info/RECORD")
        #expect(await DeveloperSweep.scan(f.context()).findings.isEmpty)
    }
}
