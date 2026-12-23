import Foundation
import Testing
import os

@testable import MUTXCore

private struct DeveloperProject {
    let files: TidyFixture
    let root: URL

    init() throws {
        let files = try TidyFixture()
        root = try files.folder("home/Developer/demo")
        self.files = files
    }

    @discardableResult
    func file(_ path: String, _ text: String = "fixture") throws -> URL {
        try files.file("home/Developer/demo/" + path, text)
    }

    func checkout() async throws {
        try file("Package.swift")
        try file("package.json")
        try file("package-lock.json")
        try file(".gitignore", ".build/\nnode_modules/\n")
        let git = Git(at: root)
        try await git.text("init", "--template=", "-q", "-b", "main")
        try await git.text("add", "--all")
        try await git.text("commit", "-qm", "Project inputs")
    }

    func build() throws -> TidyFinding {
        try file(".build/build.db")
        try file(".build/debug.yaml")
        try file(".build/arm64-apple-macosx/debug/App.swift.o")
        return try files.finding(root.appending(path: ".build"), rule: IdleBuildOutputsRule().id)
    }

    func install() throws -> TidyFinding {
        try file("node_modules/example/package.json")
        try file("node_modules/example/index.js")
        try file("node_modules/.package-lock.json")
        return try files.finding(root.appending(path: "node_modules"), rule: IdleDependenciesRule().id)
    }

    func context(_ policy: TidyPolicy? = nil, hours: Double = 400, holders: [Liveness.Holder] = [])
        -> TidyContext
    {
        TidyContext(
            home: files.home, temporary: files.root, now: Date().addingTimeInterval(3600 * hours),
            liveness: Liveness(holders: holders, programs: [], complete: true), policy: policy ?? files.policy,
            projectFolders: [root])
    }

    func survey(_ items: [TidyFinding]) -> TidySurvey {
        let context = context()
        return TidySurvey(
            date: context.now,
            outcomes: items.map {
                .init(rule: $0.rule, findings: [$0], problem: nil, seconds: 0)
            }, liveness: context.liveness.summary)
    }
}

@Suite(.attended) struct DeveloperScopeTests {
    @Test func deepNarrowsOnlyTheSurveyedParentAndRevalidatesItsProof() async throws {
        let project = try DeveloperProject()
        try await project.checkout()
        let build = try project.build()
        let buildURL = try #require(build.url)
        _ = try project.install()
        let survey = project.survey([build])
        let first = await DeveloperSweep.review(survey, in: project.context())
        #expect(first.problems.isEmpty)
        #expect(first.findings.compactMap(\.path) == [buildURL.path])
        let item = try #require(first.findings.first)
        #expect(item.rule == "developer-outputs")
        try await DeveloperOutputRule().revalidate(item, in: project.context())
        let module = try project.file(".build/arm64-apple-macosx/debug/ModuleCache/Example.pcm")
        try project.file(".build/arm64-apple-macosx/debug/handwritten.swift")
        await #expect(throws: Failure.self) {
            try await DeveloperOutputRule().revalidate(item, in: project.context())
        }
        let narrowed = await DeveloperSweep.review(survey, in: project.context())
        #expect(narrowed.findings.compactMap(\.path) == [module.deletingLastPathComponent().path])
        #expect(!DeveloperSweep.generated(buildURL, deadline: .distantFuture))
        #expect(DeveloperSweep.generated(module.deletingLastPathComponent(), deadline: .distantFuture))
        #expect(!DeveloperSweep.generated(module.deletingLastPathComponent(), deadline: .distantPast))
    }

    @Test func deepKeepsOrdinaryIdleThresholdsAndDoesNotConvertUnrelatedRules() async throws {
        let project = try DeveloperProject()
        try await project.checkout()
        let build = try project.build()
        let buildURL = try #require(build.url)
        let install = try project.install()
        let survey = project.survey([build, install])
        let observed = await DeveloperSweep.review(survey, in: project.context(hours: 100))
        #expect(observed.findings.compactMap(\.path) == [buildURL.path])
        let tooRecent = await DeveloperSweep.review(survey, in: project.context(hours: 2))
        #expect(tooRecent.findings.isEmpty)
        let unrelated = try project.files.finding(buildURL, rule: "build-caches")
        let ignored = await DeveloperSweep.review(project.survey([unrelated]), in: project.context())
        #expect(ignored.findings.isEmpty)
        let changed = try project.file("node_modules/example/index.js", "edited dependency")
        let after = await DeveloperSweep.review(survey, in: project.context())
        #expect(after.findings.compactMap(\.path) == [buildURL.path])
        #expect(FileManager.default.fileExists(atPath: changed.path))
    }

    @Test func bothLevelsRespectDisabledOriginsAndLongerWaitsWhenActing() async throws {
        let project = try DeveloperProject()
        try await project.checkout()
        let items = try [project.build(), project.install()]
        let survey = project.survey(items)
        let deep = await DeveloperSweep.review(survey, in: project.context())
        let moab = await DeveloperSweep.scan(project.context(hours: 2))
        #expect(deep.findings.count == 2)
        #expect(moab.findings.count == 2)
        for legacy in items {
            var off = project.files.policy
            off.modes[legacy.rule] = .off
            var later = project.files.policy
            later.hours[legacy.rule] = 720
            for policy in [off, later] {
                let current = project.context(policy)
                let reviewed = await DeveloperSweep.review(survey, in: current)
                let scanned = await DeveloperSweep.scan(current)
                #expect(!reviewed.findings.contains { $0.path == legacy.path })
                #expect(!scanned.findings.contains { $0.path == legacy.path })
                for result in [deep, moab] {
                    let before = try #require(result.findings.first { $0.path == legacy.path })
                    await #expect(throws: Failure.self) {
                        try await DeveloperOutputRule().revalidate(before, in: current)
                    }
                }
            }
        }
    }

    @Test(arguments: [false, true])
    func sharedInstallsAndNestedCachesRespectEveryLinkedUser(nested: Bool) async throws {
        let project = try DeveloperProject()
        try await project.checkout()
        let install = project.root.appending(path: "node_modules", directoryHint: .isDirectory)
        if nested {
            try project.file("node_modules/.cache/webpack/client-production/index.pack.gz")
        } else {
            _ = try project.install()
        }
        let target = nested ? install.appending(path: ".cache/webpack") : install
        let legacy = try project.files.finding(install, rule: IdleDependenciesRule().id)
        let survey = project.survey([legacy])
        let user = project.files.home.appending(path: "linked", directoryHint: .isDirectory)
        try await Git(at: project.root).text("worktree", "add", "-q", "-b", "shared", user.path, "main")
        let busy = [Liveness.Holder(pid: 58, name: "IDE", path: user.path)]
        let before = project.context(holders: busy)
        let preview = await DeveloperSweep.scan(before)
        let selected = try #require(preview.findings.first { $0.path == target.path })
        try await DeveloperOutputRule().revalidate(selected, in: before)

        // Even a new link outside the chosen root must invalidate an otherwise unchanged preview.
        try FileManager.default.createSymbolicLink(
            at: user.appending(path: "node_modules"), withDestinationURL: install)
        await #expect(throws: Failure.self) {
            try await DeveloperOutputRule().revalidate(selected, in: before)
        }
        var protected = project.files.policy
        protected.protect(user)
        for context in [project.context(holders: busy), project.context(protected)] {
            let deep = await DeveloperSweep.review(survey, in: context)
            let moab = await DeveloperSweep.scan(context)
            #expect(deep.findings.isEmpty && moab.findings.isEmpty)
        }

        let idle = project.context()
        let deep = await DeveloperSweep.review(survey, in: idle)
        let moab = await DeveloperSweep.scan(idle)
        for result in [deep, moab] {
            #expect(result.findings.compactMap(\.path) == [target.path])
            let item = try #require(result.findings.first)
            try await DeveloperOutputRule().revalidate(item, in: idle)
            await #expect(throws: Failure.self) {
                try await DeveloperOutputRule().revalidate(item, in: project.context(holders: busy))
            }
        }
        let source = user.appending(path: "Package.swift")
        try Data("local edit".utf8).write(to: source)
        try FileManager.default.setAttributes([.modificationDate: idle.now], ofItemAtPath: source.path)
        let active = await DeveloperSweep.scan(project.context())
        #expect(active.findings.isEmpty)
        #expect(FileManager.default.fileExists(atPath: target.path))
    }

    @Test func checksBothCheckoutsAgainBeforeMovingASharedInstall() async throws {
        let project = try DeveloperProject()
        try await project.checkout()
        let install = try #require(try project.install().url)
        let user = project.files.home.appending(path: "linked", directoryHint: .isDirectory)
        try await Git(at: project.root).text("worktree", "add", "-q", "-b", "shared", user.path, "main")
        try FileManager.default.createSymbolicLink(
            at: user.appending(path: "node_modules"), withDestinationURL: install)
        let idle = project.context()
        let preview = await DeveloperSweep.scan(idle)
        let item = try #require(preview.findings.first { $0.path == install.path })
        let plan = TidyPlan(findings: [item], created: idle.now)
        var executor = project.files.executor([DeveloperOutputRule()])
        executor.clock = { idle.now }
        for checkout in [project.root, user] {
            let editor = Liveness.Holder(
                pid: 58, name: "IDE", path: checkout.appending(path: "Package.swift").path)
            let captures = OSAllocatedUnfairLock(initialState: 0)
            var busy = executor
            busy.census = { _ in
                let first = captures.withLock { count in
                    count += 1
                    return count == 1
                }
                return Liveness(holders: first ? [] : [editor], programs: [], complete: true)
            }
            let run = await busy.apply(plan, trigger: .manual, context: idle)
            #expect(captures.withLock { $0 } == 2)
            #expect(run.entries.isEmpty && run.skipped.count == 1)
            #expect(FileManager.default.fileExists(atPath: install.path))
            #expect(try FileManager.default.contentsOfDirectory(atPath: project.files.trash.path).isEmpty)
        }
        let cleared = await executor.apply(plan, trigger: .manual, context: idle)
        #expect(cleared.entries.first?.original == install.path)
    }

    @Test func outputsProvedTogetherShareTheOneCensusTakenAfterTheirProofs() async throws {
        let project = try DeveloperProject()
        try await project.checkout()
        let outputs = [try #require(try project.install().url), try #require(try project.build().url)]
        let idle = project.context()
        let preview = await DeveloperSweep.scan(idle)
        let items = preview.findings.filter { outputs.map(\.path).contains($0.path ?? "") }
        #expect(items.count == 2, "\(preview.findings.compactMap(\.path)) \(preview.problems)")
        let plan = TidyPlan(findings: items, created: idle.now)
        let captures = OSAllocatedUnfairLock(initialState: 0)
        var executor = project.files.executor([DeveloperOutputRule()])
        executor.clock = { idle.now }
        executor.census = { _ in
            captures.withLock { $0 += 1 }
            return Liveness(holders: [], programs: [], complete: true)
        }
        let run = await executor.apply(plan, trigger: .manual, context: idle)
        // One census when the run starts and one after both proofs, not one more per output.
        #expect(captures.withLock { $0 } == 2)
        #expect(Set(run.entries.map(\.original)) == Set(outputs.map(\.path)), "\(run.skipped)")
    }

    @Test func anOutputReachedAfterTheSharedCensusExpiredGetsANewOne() async throws {
        let project = try DeveloperProject()
        try await project.checkout()
        let outputs = [try #require(try project.install().url), try #require(try project.build().url)]
        let idle = project.context()
        let preview = await DeveloperSweep.scan(idle)
        let items = preview.findings.filter { outputs.map(\.path).contains($0.path ?? "") }
        #expect(items.count == 2, "\(preview.findings.compactMap(\.path)) \(preview.problems)")
        let captures = OSAllocatedUnfairLock(initialState: 0)
        var executor = project.files.executor([DeveloperOutputRule()])
        executor.clock = { idle.now }
        executor.census = { _ in
            captures.withLock { $0 += 1 }
            return Liveness(holders: [], programs: [], complete: true)
        }
        let move = executor.trash
        executor.trash = { url in
            // Outlast `recheckSeconds`, so the second output can't use the census the first one did.
            Thread.sleep(forTimeInterval: TidyExecutor.recheckSeconds + 0.2)
            return try move(url)
        }
        let plan = TidyPlan(findings: items, created: idle.now)
        let run = await executor.apply(plan, trigger: .manual, context: idle)
        // One census when the run starts, one after both proofs and one for the output that outlived it.
        #expect(captures.withLock { $0 } == 3)
        #expect(Set(run.entries.map(\.original)) == Set(outputs.map(\.path)), "\(run.skipped)")
    }

    @Test func packageBelowTheDiscoveryDepthChecksItsCounterpartInALinkedWorktree() async throws {
        let project = try DeveloperProject()
        try await project.checkout()
        let package = "one/two/three/four/five/six/packages/cli"
        try project.file(package + "/package.json")
        try project.file(package + "/package-lock.json")
        let git = Git(at: project.root)
        try await git.text("add", package)
        try await git.text("commit", "-qm", "Package inputs")
        let user = project.files.home.appending(path: "linked", directoryHint: .isDirectory)
        try await git.text("worktree", "add", "-q", "-b", "shared", user.path, "main")
        try project.file(package + "/node_modules/sample/package.json")
        try project.file(package + "/node_modules/.package-lock.json")
        let root = project.root.appending(path: package, directoryHint: .isDirectory)
        let target = root.appending(path: "node_modules", directoryHint: .isDirectory)
        let context = TidyContext(
            home: project.files.home, temporary: project.files.root, now: project.context().now,
            liveness: Liveness(
                holders: [.init(pid: 58, name: "IDE", path: user.path)], programs: [], complete: true),
            policy: project.files.policy, projectFolders: [root])
        let before = await DeveloperSweep.scan(context)
        let selected = try #require(before.findings.first { $0.path == target.path })
        try FileManager.default.createSymbolicLink(
            at: user.appending(path: package + "/node_modules"), withDestinationURL: target)
        let after = await DeveloperSweep.scan(context)
        #expect(after.findings.isEmpty)
        await #expect(throws: Failure.self) {
            try await DeveloperOutputRule().revalidate(selected, in: context)
        }
    }

    @Test func completeNonGitPythonPackageIsAnOutput() async throws {
        let project = try DeveloperProject()
        try project.file("pyproject.toml")
        try project.file("uv.lock")
        try project.file(".venv/pyvenv.cfg")
        let python = try project.file(".venv/bin/python")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        let packages = ".venv/lib/python3.13/site-packages"
        try project.file(packages + "/sample.py")
        try project.file(packages + "/sample-1.0.dist-info/RECORD")
        let result = await DeveloperSweep.scan(project.context(hours: 2))
        #expect(result.repositories.isEmpty)
        #expect(result.findings.compactMap(\.path) == [project.root.appending(path: ".venv").path])
        let ready = try #require(result.findings.first)
        try await DeveloperOutputRule().revalidate(ready, in: project.context(hours: 2))
    }
}
