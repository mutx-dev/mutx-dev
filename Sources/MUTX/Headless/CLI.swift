import Foundation
import MUTXCore

/// A command-line request. Parsed without side effects so tests can cover every form.
enum HeadlessCommand: Equatable {
    case help
    case version
    case status(json: Bool, fresh: Bool)
    case plan(json: Bool, rules: [String], scope: String?, cached: Bool = false)
    case apply(String, json: Bool)
    case tidy(TidyTrigger, scope: String?, json: Bool)
    case recovery(String?, json: Bool)
    case undo(String, entry: String? = nil, json: Bool)
    case protect(String, json: Bool)
    case explain(String, json: Bool)
    case forgetCorrections(String?, json: Bool)
    case rules(json: Bool)
    case worktrees(json: Bool)
    case coverage(json: Bool)
    case index(json: Bool, verify: Bool, bench: Bool = false, scope: String? = nil, home: Bool = false)
    case size(String, since: UInt64?, json: Bool)
    /// Runs the resident indexer, or with `enable` registers or removes its LaunchAgent.
    case resident(seconds: Double?, enable: Bool?, json: Bool)
    case usage(json: Bool, range: TimeRange)
    case hookSnippet(HookHarness)
    case mcp
    /// Benchmarks only: asks the system helper to empty the page cache, so a timed scan starts cold.
    case purgePageCache
}

enum HookHarness: String, Equatable, CaseIterable {
    case claude, codex
}

/// The app binary's command-line and MCP modes. They never touch AppKit, so the LaunchAgent stays invisible.
enum Headless {
    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
    }

    /// Call before any AppKit or SwiftUI setup. Returns only when the arguments ask for the app.
    static func launchIfRequested(_ arguments: [String] = CommandLine.arguments) {
        let arguments = Array(arguments.dropFirst())
        guard requestsCommand(arguments) else { return }
        reexecuteThroughSymlink()
        Task.detached(priority: priority(arguments)) {
            let code = await run(arguments) ?? 0
            // Reports wait for what a run deleted for good. Anything still being deleted finishes before exit, or at
            // the next launch.
            await Purger.shared.drained()
            exit(code)
        }
        dispatchMain()
    }

    /// A person at a terminal waits for the answer. Agents, scripts, hooks, the hourly LaunchAgent and the resident
    /// indexer don't, so their work stays unattended.
    static func priority(_ arguments: [String], attended: Bool = Attendance.attended()) -> TaskPriority {
        guard attended, let command = try? parse(arguments) else { return .unattended }
        switch command {
        case .tidy(.scheduled, _, _), .tidy(.hook, _, _), .resident(_, nil, _): return .unattended
        default: return .attended
        }
    }

    /// Long options are CLI requests. LaunchServices may add single-dash defaults to a GUI launch.
    static func requestsCommand(_ arguments: [String]) -> Bool {
        arguments.contains { $0.hasPrefix("--") || $0 == "-h" }
    }

    /// Run as `mutx`, a symlink, the process can't find its bundle: no version, defaults or LaunchAgent.
    /// Starting again from the real path fixes all three.
    private static func reexecuteThroughSymlink() {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buffer, &size) == 0, let real = realpath(buffer, nil) else { return }
        defer { free(real) }
        guard strcmp(real, buffer) != 0, String(cString: real).hasSuffix(".app/Contents/MacOS/MUTX") else {
            return
        }
        execv(real, CommandLine.unsafeArgv)
    }

    /// Runs a headless request and returns its exit code, or nil when the arguments ask for the app.
    static func run(_ arguments: [String], environment: HeadlessEnvironment = .live) async -> Int32? {
        let command: HeadlessCommand
        do {
            guard let parsed = try parse(arguments) else { return nil }
            command = parsed
        } catch {
            if arguments.contains("--json") {
                print(HeadlessReport.failure(error.localizedDescription).json)
            } else {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\nSee mutx --help.\n".utf8))
            }
            return HeadlessReport.error
        }
        let tidier = Tidier(environment: environment)
        let report: HeadlessReport
        let json: Bool
        switch command {
        case .help:
            print(help)
            return HeadlessReport.done
        case .version:
            print(version)
            return HeadlessReport.done
        case .mcp:
            await MCPServer.serve(environment: environment)
            return HeadlessReport.done
        case .purgePageCache:
            do {
                try await SystemHelperClient.live.purgePageCache()
                return HeadlessReport.done
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                return HeadlessReport.error
            }
        case .hookSnippet(let harness):
            let executable =
                Bundle.main.executableURL?.resolvingSymlinksInPath().path
                ?? "/Applications/MUTX.app/Contents/MacOS/MUTX"
            let snippet = hookSnippet(harness, executable: executable)
            print(snippet.json)
            FileHandle.standardError.write(Data((snippet.note + "\n").utf8))
            return HeadlessReport.done
        case .status(let asJSON, let fresh):
            (report, json) = (await tidier.status(fresh: fresh), asJSON)
        case .plan(let asJSON, let rules, let scope, let cached):
            let creator: SavedPlan.Creator = environment.attended() ? .cli : .script
            (report, json) = (
                await tidier.plan(rules: rules, scope: scope, creator: creator, cached: cached), asJSON
            )
        case .apply(let id, let asJSON):
            (report, json) = (await tidier.apply(id, by: .commandLine), asJSON)
        case .tidy(let trigger, let scope, let asJSON):
            if trigger == .hook && ProcessInfo.processInfo.environment[detachedVariable] == nil {
                (report, json) = (detach(scope: scope), asJSON)
            } else {
                if trigger == .hook || trigger == .scheduled {
                    // The LaunchAgent sets these too; hooks start from a harness at normal priority.
                    setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_THROTTLE)
                    setpriority(PRIO_PROCESS, 0, 10)
                }
                (report, json) = (await tidier.tidy(trigger: trigger, scope: scope), asJSON)
            }
        case .recovery(let id, let asJSON):
            (report, json) = (await tidier.recovery(id), asJSON)
        case .undo(let id, let entry, let asJSON):
            (report, json) = (await tidier.undo(id, entry: entry), asJSON)
        case .protect(let path, let asJSON):
            (report, json) = (tidier.protect(path), asJSON)
        case .explain(let path, let asJSON):
            (report, json) = (await tidier.explain(path), asJSON)
        case .forgetCorrections(let rule, let asJSON):
            (report, json) = (tidier.forgetCorrections(rule: rule), asJSON)
        case .rules(let asJSON):
            (report, json) = (tidier.rules(), asJSON)
        case .worktrees(let asJSON):
            (report, json) = (await tidier.worktrees(), asJSON)
        case .coverage(let asJSON):
            (report, json) = (await tidier.coverage(), asJSON)
        case .index(let asJSON, let verify, let bench, let scope, let home):
            (report, json) = (
                await tidier.index(verify: verify, bench: bench, scope: scope, homeOnly: home), asJSON
            )
        case .size(let path, let since, let asJSON):
            (report, json) = (await tidier.size(path, since: since), asJSON)
        case .resident(let seconds, let enable, let asJSON):
            guard let enable else { return await ResidentMode.run(seconds: seconds) }
            (report, json) = (await ResidentMode.toggle(enable), asJSON)
        case .usage(let asJSON, let range):
            (report, json) = (await tidier.usage(range: range), asJSON)
        }
        if json {
            print(report.json)
        } else if report.code == HeadlessReport.error {
            FileHandle.standardError.write(Data((report.text + "\n").utf8))
        } else {
            print(report.text)
        }
        return report.code
    }

    /// Nil when no argument starts with `--`, so Finder and Xcode launches (`-psn_…`, `-NS…`) reach the app.
    static func parse(_ arguments: [String]) throws -> HeadlessCommand? {
        guard let first = arguments.first(where: { $0.hasPrefix("--") || $0 == "-h" }) else { return nil }
        guard arguments.first == first else { throw Failure("Put the command first: \(first).") }
        var rest = Array(arguments.dropFirst())
        var json = false
        var fresh = false
        var cached = false
        var verify = false
        var bench = false
        var home = false
        var since: UInt64?
        var seconds: Double?
        var enable: Bool?
        var rules: [String] = []
        var entry: String?
        var scope: String?
        var trigger: TidyTrigger?
        var range: TimeRange?
        var allowed: Set<String> = []
        func value(_ flag: String) throws -> String {
            guard !rest.isEmpty, !rest[0].hasPrefix("--") else { throw Failure("\(flag) needs a value.") }
            return rest.removeFirst()
        }
        func subject() throws -> String { try value(first) }
        let command: HeadlessCommand
        switch first {
        case "--help", "-h": command = .help
        case "--version": command = .version
        case "--mcp": command = .mcp
        case "--purge-page-cache": command = .purgePageCache
        case "--status":
            allowed = ["--json", "--fresh"]
            command = .status(json: false, fresh: false)
        case "--plan":
            allowed = ["--json", "--rule", "--scope", "--cached"]
            command = .plan(json: false, rules: [], scope: nil)
        case "--apply":
            allowed = ["--json"]
            command = .apply(try subject(), json: false)
        case "--tidy":
            allowed = ["--json", "--scope", "--trigger"]
            command = .tidy(.cli, scope: nil, json: false)
        case "--recovery":
            allowed = ["--json"]
            command = .recovery(
                rest.first.map { $0.hasPrefix("--") } == false ? rest.removeFirst() : nil, json: false)
        case "--undo":
            allowed = ["--json", "--entry"]
            command = .undo(try subject(), json: false)
        case "--protect":
            allowed = ["--json"]
            command = .protect(try subject(), json: false)
        case "--explain":
            allowed = ["--json"]
            command = .explain(try subject(), json: false)
        case "--forget-corrections":
            allowed = ["--json"]
            command = .forgetCorrections(
                rest.first.map { $0.hasPrefix("--") } == false ? rest.removeFirst() : nil, json: false)
        case "--rules":
            allowed = ["--json"]
            command = .rules(json: false)
        case "--worktrees":
            allowed = ["--json"]
            command = .worktrees(json: false)
        case "--coverage":
            allowed = ["--json"]
            command = .coverage(json: false)
        case "--index":
            allowed = ["--json", "--verify", "--bench", "--scope", "--home"]
            command = .index(json: false, verify: false)
        case "--size":
            allowed = ["--json", "--since"]
            command = .size(try subject(), since: nil, json: false)
        case "--resident":
            allowed = ["--json", "--seconds", "--enable", "--disable"]
            command = .resident(seconds: nil, enable: nil, json: false)
        case "--usage":
            allowed = ["--json", "--range"]
            command = .usage(json: false, range: .week)
        case "--hook-snippet":
            let name = try subject()
            guard let harness = HookHarness(rawValue: name) else {
                throw Failure("Use --hook-snippet claude|codex.")
            }
            command = .hookSnippet(harness)
        default: throw Failure("Unknown option \(first).")
        }
        while !rest.isEmpty {
            let flag = rest.removeFirst()
            guard allowed.contains(flag) else {
                throw Failure(flag.hasPrefix("--") ? "\(first) doesn’t take \(flag)." : "Unexpected \(flag).")
            }
            switch flag {
            case "--json": json = true
            case "--fresh": fresh = true
            case "--cached": cached = true
            case "--verify": verify = true
            case "--bench": bench = true
            case "--home": home = true
            case "--since":
                guard let parsed = UInt64(try value(flag)) else {
                    throw Failure("--since needs a generation number.")
                }
                since = parsed
            case "--seconds":
                guard let parsed = Double(try value(flag)), parsed > 0 else {
                    throw Failure("--seconds needs a positive number.")
                }
                seconds = parsed
            case "--enable", "--disable":
                guard enable == nil else { throw Failure("Give one of --enable and --disable.") }
                enable = flag == "--enable"
            case "--rule": rules.append(try value(flag))
            case "--entry":
                guard entry == nil else { throw Failure("Give one --entry.") }
                entry = try value(flag)
            case "--scope":
                guard scope == nil else { throw Failure("Give one --scope.") }
                scope = try value(flag)
            case "--range":
                guard range == nil else { throw Failure("Give one --range.") }
                guard let parsed = TimeRange(name: try value(flag)) else {
                    throw Failure("Use --range 24h, 7d, 30d or 90d.")
                }
                range = parsed
            default:
                guard trigger == nil else { throw Failure("Give one --trigger.") }
                let name = try value(flag)
                // Agents and the app have their own entry points; the command line can only claim these.
                guard let parsed = TidyTrigger(rawValue: name), [.scheduled, .hook, .cli].contains(parsed)
                else {
                    throw Failure("Use --trigger scheduled, hook or cli.")
                }
                trigger = parsed
            }
        }
        switch command {
        case .status: return .status(json: json, fresh: fresh)
        case .plan: return .plan(json: json, rules: rules, scope: scope, cached: cached)
        case .apply(let id, _): return .apply(id, json: json)
        case .tidy: return .tidy(trigger ?? .cli, scope: scope, json: json)
        case .recovery(let id, _): return .recovery(id, json: json)
        case .undo(let id, _, _): return .undo(id, entry: entry, json: json)
        case .protect(let path, _): return .protect(path, json: json)
        case .explain(let path, _): return .explain(path, json: json)
        case .forgetCorrections(let rule, _): return .forgetCorrections(rule, json: json)
        case .rules: return .rules(json: json)
        case .worktrees: return .worktrees(json: json)
        case .coverage: return .coverage(json: json)
        case .index: return .index(json: json, verify: verify, bench: bench, scope: scope, home: home)
        case .size(let path, _, _): return .size(path, since: since, json: json)
        case .resident: return .resident(seconds: seconds, enable: enable, json: json)
        case .usage: return .usage(json: json, range: range ?? .week)
        default: return command
        }
    }

    static let detachedVariable = "MUTX_DETACHED_HOOK"

    /// Session-end hooks have a budget of seconds and run in the harness's process group, which may be
    /// signalled as the harness exits. The tidy goes on in a session of its own and the hook returns at once.
    /// It starts from `/`, so its own working directory never holds the scope it tidies.
    private static func detach(scope: String?) -> HeadlessReport {
        var arguments = ["--tidy", "--trigger", "hook"]
        if let scope {
            guard let path = Tidier.physical(scope) else { return .failure("The scope must be a path.") }
            arguments += ["--scope", path]
        }
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().path else {
            return .failure("MUTX can’t find its own executable.")
        }
        var attributes: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        posix_spawnattr_init(&attributes)
        posix_spawn_file_actions_init(&actions)
        defer {
            posix_spawnattr_destroy(&attributes)
            posix_spawn_file_actions_destroy(&actions)
        }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        for descriptor in Int32(0)...2 {
            posix_spawn_file_actions_addopen(
                &actions, descriptor, "/dev/null", descriptor == 0 ? O_RDONLY : O_WRONLY, 0)
        }
        posix_spawn_file_actions_addchdir_np(&actions, "/")
        var environment = ProcessInfo.processInfo.environment
        environment[detachedVariable] = "1"
        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let failure = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        guard failure == 0 else {
            return .failure("Couldn’t start the tidy. \(String(cString: strerror(failure)))")
        }
        return HeadlessReport(
            code: HeadlessReport.done, object: ["detached": Int(pid)],
            text: "Tidying in the background (\(pid)).")
    }

    /// The hook command returns at once: `--tidy --trigger hook` detaches itself.
    static func hookSnippet(_ harness: HookHarness, executable: String) -> (json: String, note: String) {
        let quoted = "'" + executable.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let directory = harness == .claude ? "\"$CLAUDE_PROJECT_DIR\"" : "\"$PWD\""
        let command = "\(quoted) --tidy --trigger hook --scope \(directory) >/dev/null 2>&1"
        let object = ["hooks": ["SessionEnd": [["hooks": [["type": "command", "command": command]]]]]]
        let data =
            (try? JSONSerialization.data(
                withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]))
            ?? Data()
        let note =
            harness == .claude
            ? "Merge into ~/.claude/settings.json. It tidies automatic findings under the project when a session ends."
            : "Merge into ~/.codex/hooks.json, then review and trust it with /hooks in Codex. "
                + "It tidies automatic findings under the session's directory when a session ends."
        return (String(decoding: data, as: UTF8.self), note)
    }

    static var help: String {
        """
        MUTX \(version) — Mac storage and cleanup
          mutx --status [--fresh] [--json]   free space, last run and what is pending; --fresh surveys now
          mutx --plan [--rule id]… [--scope path] [--cached] [--json]
                                             survey and save a plan of findings grouped by rule;
                                             --cached plans from the last full survey at once
          mutx --apply <plan-id> [--json]    apply a saved plan made within the last hour; review items need
                                             a person at the terminal to confirm them
          mutx --tidy [--trigger scheduled|hook|cli] [--scope path] [--json]
                                             act on automatic findings now, if automatic tidying is on
          mutx --recovery [run-id] [--json]  inspect recovery receipts and current Undo availability
          mutx --undo <run-id> [--entry id] [--json]
                                             put back one item or a run's trashed items
          mutx --protect <path> [--json]     never touch this path or anything inside it
          mutx --explain <path> [--json]     which rules cover it, what protects or holds it, its finding and
                                             what you corrected there
          mutx --forget-corrections [rule] [--json]
                                             forget the items you put back or protected, so rules act as
                                             their modes say again
          mutx --rules [--json]              every rule with its safety class, mode and idle hours
          mutx --worktrees [--json]          worktree findings, reasons for keeping them and survey problems
          mutx --coverage [--json]           what rules explain, known project work and what neither covers
          mutx --index [--verify] [--json]   bring the disk index up to date and show its state and timings,
                                             or the resident indexer's; --verify also walks the disk and
                                             lists folders that differ; --scope <path> indexes only that
                                             folder, in its own file, and --home only what Storage
                                             measures
          mutx --index --bench [--json]      time lookups in the resident indexer's shared snapshot and how
                                             long a change takes to show there
          mutx --size <path> [--since generation] [--json]
                                             a folder's size and largest subfolders from the disk index;
                                             --since lists what changed after a resident generation
          mutx --resident [--seconds n]      run the resident indexer in the foreground
          mutx --resident --enable|--disable keep it running in the background as a LaunchAgent, or stop
          mutx --usage [--range 24h|7d|30d|90d] [--json]
                                             local token counts, an API price estimate and limits, if
                                             usage reading is on; 7d by default
          mutx --hook-snippet claude|codex   print a session-end hook that tidies after each agent session
          mutx --mcp                         Model Context Protocol server on stdio, for coding agents
        Exit codes: 0 done, 2 refused or partial, 3 nothing to do, 1 error.
        """
    }
}
