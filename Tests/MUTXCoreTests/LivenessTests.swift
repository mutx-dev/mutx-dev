import Darwin
import Foundation
import Testing

@testable import MUTXCore

@Suite(.attended) struct LivenessTests {
    @Test func theCensusSeesWorkingDirectoriesAndOpenFiles() async throws {
        let fixture = try TidyFixture()
        let busy = try fixture.folder("busy")
        let open = try fixture.file("open/notes.txt")
        let quiet = try fixture.folder("quiet")
        let handle = try FileHandle(forReadingFrom: open)
        defer { try? handle.close() }
        let mapped = try fixture.file("mapped/module", String(repeating: "m", count: 8192))
        let source = try FileHandle(forReadingFrom: mapped)
        guard let mapping = mmap(nil, 8192, PROT_READ, MAP_PRIVATE, source.fileDescriptor, 0),
            mapping != MAP_FAILED
        else { throw Failure("Couldn’t map the disposable test file.") }
        defer { munmap(mapping, 8192) }
        try source.close()
        #expect(mapping.load(as: UInt8.self) == UInt8(ascii: "m"))
        let sleeper = Task {
            try await Command.run("/bin/sleep", ["30"], in: busy, environment: [:], timeout: 60)
        }
        defer { sleeper.cancel() }

        var census = await Liveness.capture(bollard: false)
        for _ in 0..<50 where census.holder(of: busy)?.name != "sleep" {
            try await Task.sleep(for: .milliseconds(100))
            census = await Liveness.capture(bollard: false)
        }
        #expect(census.summary.complete)
        #expect(!census.summary.bollard && census.summary.bollardProblem == nil)
        #expect(census.holder(of: busy)?.name == "sleep")
        #expect(census.running(["sleep"]))
        // Other processes may hold the same paths (Spotlight opens new files, `swift test` runs a second process
        // that maps the same bundle), so this process need not be the first holder, only one of them.
        func held(_ url: URL) throws -> Bool {
            let real = try #require(realpath(url.path, nil))
            defer { free(real) }
            let path = String(cString: real)
            return census.holder(of: url) != nil
                && census.holders.contains {
                    $0.pid == getpid() && ($0.path == path || $0.path.hasPrefix(path + "/"))
                }
        }
        #expect(try held(open))
        #expect(try held(mapped))
        #expect(try held(open.deletingLastPathComponent()))
        #expect(census.holder(of: quiet) == nil)
        let directory = try #require(realpath(FileManager.default.currentDirectoryPath, nil))
        defer { free(directory) }
        #expect(census.holders.contains { $0.pid == getpid() && $0.path == String(cString: directory) })
        // The running executable and the test bundle mapped into this process count too.
        let loaded = [Bundle.main.executablePath] + Bundle.allBundles.map(\.executablePath)
        for path in loaded.compactMap({ $0 }).filter({ !$0.hasPrefix("/System/") && !$0.hasPrefix("/usr/lib/") }
        ) {
            #expect(try held(URL(filePath: path)), "\(path)")
        }
    }

    @Test func onlyThePathAndWhatIsInsideItCount() {
        let census = Liveness(
            holders: [
                .init(pid: 7, name: "agent", path: "/Users/me/Developer/app"),
                .init(pid: 8, name: "node", path: "/private/tmp/work/server.log"),
            ], programs: ["agent", "node"], complete: true)
        #expect(census.holder(of: URL(filePath: "/Users/me/Developer/app"))?.pid == 7)
        #expect(census.holder(of: URL(filePath: "/Users/me/Developer/app/"))?.pid == 7)
        #expect(census.holder(of: URL(filePath: "/users/ME/developer/APP"))?.pid == 7)
        #expect(census.holder(of: URL(filePath: "/Users/me/Developer"))?.pid == 7)
        #expect(census.holder(of: URL(filePath: "/"))?.pid != nil)
        // An agent's working directory doesn't hold the projects below it, only the dependencies its project loads.
        #expect(census.holder(of: URL(filePath: "/Users/me/Developer/app/src")) == nil)
        #expect(census.holder(of: URL(filePath: "/Users/me/Developer/app/node_modules"))?.pid == 7)
        #expect(census.holder(of: URL(filePath: "/Users/me/Developer/app/.venv"))?.pid == 7)
        #expect(census.holder(of: URL(filePath: "/Users/me/Developer/app/node_modules/left-pad")) == nil)
        #expect(census.holder(of: URL(filePath: "/Users/me/Developer/app/pkg/node_modules")) == nil)
        #expect(census.holder(of: URL(filePath: "/Users/me/node_modules")) == nil)
        #expect(census.holder(of: URL(filePath: "/Users/me/Developer/ap")) == nil)
        #expect(census.holder(of: URL(filePath: "/Users/me/Developer/app-old")) == nil)
        #expect(census.holder(of: URL(filePath: "/Users/me/Developer/app.backup")) == nil)
        #expect(census.holder(of: URL(filePath: "/tmp/work"))?.pid == 8)
        #expect(census.holder(of: URL(filePath: "/private/tmp/workspace")) == nil)
        #expect(census.running(["node", "pytest"]) && !census.running(["pytest"]))
    }

    @Test func scriptToolsAreNamedByTheirScript() {
        func names(_ name: String, _ arguments: [String]) -> Set<String> {
            Liveness.programs(name: name) { arguments }
        }
        // npm and pnpm run as node with their bin link; Homebrew's Yarn 1 execs node on yarn.js.
        #expect(names("node", ["/opt/homebrew/bin/npm", "install"]).contains("npm"))
        #expect(names("node", ["/opt/homebrew/bin/pnpm", "install"]).contains("pnpm"))
        #expect(
            names("node", ["/opt/homebrew/Cellar/yarn/1.22.22/libexec/bin/yarn.js", "install"]).contains("yarn")
        )
        #expect(
            names("node", ["--max-old-space-size=4096", "/x/node_modules/pnpm/bin/pnpm.cjs"]).contains("pnpm"))
        #expect(names("node", ["--inspect"]) == ["node"])
        // Versioned interpreters and scripts answer to their plain name.
        #expect(names("python3.12", ["-m", "pip", "install", "x"]).isSuperset(of: ["python", "pip"]))
        #expect(names("Python", ["/opt/homebrew/bin/pip3.15", "install"]).contains("pip"))
        #expect(
            names(
                "java",
                [
                    "--add-opens", "java.base/java.util=ALL-UNNAMED", "-Xmx512m", "-cp",
                    "/g/gradle-daemon-main.jar",
                    "org.gradle.launcher.daemon.bootstrap.GradleDaemon", "8.10",
                ]
            ).contains("GradleDaemon"))
        #expect(names("java", ["-jar", "/x/app.jar"]).contains("app.jar"))
        // Other programs keep their own name and never run the argument reader.
        #expect(
            Liveness.programs(name: "Simulator") {
                Issue.record("read arguments"); return nil
            } == ["Simulator"])
        #expect(Liveness.plain("launchd_sim") == "launchd_sim")
    }

    @Test func plainPathsFoldExactlyLikeFoundation() async {
        let samples = [
            "/", "/tmp", "/tmp/", "/tmp/x", "/tmpx", "/var", "/var/folders/AB/T/x", "/private/var/x",
            "/Users/Me/App",
            "/A/B.TXT", "/a/.hidden", "/a/...", "/a/..b", "/a b/c%20d", "/a/?#;:~$&@=+,!'()*[]{}|<>^`", "/a\\b",
            "/a/b/", "/a//b", "/a/./b", "/a/../b", "/a/.", "/a/..", "/./a", "/../a", "//a", "relative/path", "",
            "/Ünïcode/x", "/cafe\u{301}", "/tab\tname", "/new\nline", "/del\u{7f}",
        ]
        for path in samples {
            if let plain = Liveness.plainKey(path) { #expect(plain == Liveness.foldedKey(path), "\(path)") }
        }
        for path in [
            "/a/b/", "/a//b", "/a/./b", "/a/../b", "/a/..", "//a", "relative", "/Ünïcode", "/tab\tname",
        ] {
            #expect(Liveness.plainKey(path) == nil, "\(path)")
        }
        #expect(Liveness.plainKey("/tmp/Build") == Array("/private/tmp/build".utf8))
        // What processes really hold: most paths take the plain route and every one folds the same.
        let paths = Set(await Liveness.capture(bollard: false).holders.map(\.path)).prefix(4000)
        let plain = paths.filter { Liveness.plainKey($0) != nil }
        #expect(plain.count > paths.count / 2)
        #expect(plain.filter { Liveness.plainKey($0) != Liveness.foldedKey($0) }.isEmpty)
    }

    @Test func manyHoldersStayExact() {
        let holders = (0..<20_000).map { Liveness.Holder(pid: Int32($0), name: "p", path: "/w/\($0)/src") }
        let census = Liveness(holders: holders, programs: [], complete: true)
        #expect(census.holder(of: URL(filePath: "/w/1234"))?.pid == 1234)
        #expect(census.holder(of: URL(filePath: "/w/12345/src"))?.pid == 12345)
        #expect(census.holder(of: URL(filePath: "/w/20000")) == nil)
        #expect(census.holder(of: URL(filePath: "/w/1234/src/main.swift")) == nil)
    }

    @Test func anIncompleteCensusHoldsEverything() throws {
        let fixture = try TidyFixture()
        let item = try fixture.file("scratch/output.txt")
        let census = Liveness(holders: [], programs: [], complete: false)
        #expect(census.holder(of: item)?.pid == 0)
        let context = fixture.context(liveness: census)
        #expect(context.blocker(for: item)?.contains("couldn’t check every process") == true)
    }

    @Test func bollardWorkloadsHoldEveryFolderTheyReport() throws {
        let workloads: [[String: Any]] = [
            [
                "name": "web", "pid": 41, "directory": "/Users/me/app/web",
                "projectDirectory": "/Users/me/app", "directories": ["/tmp/app-cache", "relative", "/"],
            ],
            ["name": "old", "directory": "/Users/me/legacy"],
        ]
        let activity = try BollardActivity(data: JSONSerialization.data(withJSONObject: workloads))
        let census = Liveness.combine(Census(), .success(activity))
        #expect(census.summary.complete && census.summary.bollard)
        #expect(census.holder(of: URL(filePath: "/Users/me/app"))?.name == "web")
        #expect(census.holder(of: URL(filePath: "/private/tmp/app-cache"))?.pid == 41)
        #expect(census.holder(of: URL(filePath: "/Users/me/legacy"))?.name == "old")
        #expect(census.holder(of: URL(filePath: "/Users/me/app/web/docs")) == nil)
        #expect(activity.touches(URL(filePath: "/Users/me/app/web/docs")))

        let failed = Liveness.combine(Census(), .failure(Failure("Bollard isn’t installed.")))
        #expect(failed.summary.complete && !failed.summary.bollard)
        #expect(failed.summary.bollardProblem == "Bollard isn’t installed.")
    }
}
