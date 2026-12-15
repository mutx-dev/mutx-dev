import Darwin
import Foundation

/// A tool-owned cache in home, cleared with the tool's own maintenance command when it has one that works outside a
/// project, and moved to Trash otherwise.
struct CacheTool: Sendable {
    let owner: String
    let title: String
    /// Relative to home.
    let cache: String
    /// Absolute executables; a leading `~/` means the user's home. Empty when MUTX trashes the cache itself.
    var candidates: [String] = []
    /// A leading `~/` means the user's home. Arguments name the cache explicitly where the tool allows it, so a
    /// location set in the tool's own configuration can't redirect the command away from the folder MUTX checked.
    var arguments: [String] = []
    /// Variables the command needs beyond the executor's fixed environment. A leading `~/` means the user's home.
    var environment: [String: String] = [:]
    let detail: String
    /// Programs that write the cache, as `Liveness.running(_:)` names them. While one runs, the cache stays.
    var users: Set<String> = []

    /// uv and npm decide themselves what is unused.
    static let managers = [
        Self(
            owner: "uv", title: "Prune the uv cache", cache: ".cache/uv",
            candidates: ["/opt/homebrew/bin/uv", "~/.local/bin/uv"], arguments: ["cache", "prune"],
            environment: ["UV_CACHE_DIR": "~/.cache/uv"],
            detail: "uv cache prune removes entries no environment uses. uv downloads them again when needed."),
        Self(
            owner: "npm", title: "Prune the npm cache", cache: ".npm/_cacache",
            candidates: ["/opt/homebrew/bin/npm", "/usr/local/bin/npm"], arguments: ["cache", "verify"],
            // npm appends _cacache to its configured cache root. Don't let a user's .npmrc redirect the check.
            environment: ["npm_config_cache": "~/.npm"],
            detail:
                "npm cache verify removes unreferenced and corrupt data. npm downloads packages again when needed."
        ),
    ]

    /// Download caches cleared whole. Installs download what they need again.
    static let downloads = [
        Self(
            owner: "pip", title: "Purge the pip cache", cache: "Library/Caches/pip",
            candidates: ["/opt/homebrew/bin/pip3", "/usr/local/bin/pip3"],
            arguments: ["--cache-dir", "~/Library/Caches/pip", "cache", "purge"],
            detail:
                "pip cache purge empties pip’s download and wheel cache. pip downloads packages again when needed.",
            users: ["pip"]),
        Self(
            owner: "Yarn", title: "Clean the Yarn cache", cache: "Library/Caches/Yarn",
            candidates: ["/opt/homebrew/bin/yarn", "/usr/local/bin/yarn"],
            arguments: ["cache", "clean", "--cache-folder", "~/Library/Caches/Yarn"],
            detail:
                "yarn cache clean empties Yarn 1’s package cache. Yarn downloads packages again when needed.",
            users: ["yarn"]),
        Self(
            owner: "SwiftPM", title: "Purge SwiftPM’s cache", cache: "Library/Caches/org.swift.swiftpm",
            candidates: ["/usr/bin/swift"],
            arguments: ["package", "--cache-path", "~/Library/Caches/org.swift.swiftpm", "purge-cache"],
            detail:
                "swift package purge-cache empties SwiftPM’s shared clones and manifests. Packages resolve again from their sources.",
            users: [
                "swift-build", "swift-package", "swift-test", "swift-run", "sourcekit-lsp", "xcodebuild",
                "Xcode",
                "SWBBuildService",
            ]),
        // `bun pm cache rm` refuses to run outside a project, so MUTX trashes the cache itself.
        Self(
            owner: "Bun", title: "Bun’s install cache", cache: ".bun/install/cache",
            detail: "Bun downloads packages again when it needs them.", users: ["bun"]),
        // Gradle has no command that clears its caches. Its daemon runs as `java` and stays up for hours after a build.
        Self(
            owner: "Gradle", title: "Gradle’s caches", cache: ".gradle/caches",
            detail: "Gradle downloads dependencies and rebuilds transforms on the next build.",
            users: ["gradle", "GradleDaemon", "GradleWrapperMain", "GradleMain"]),
    ]

    /// Build caches that rebuild without a download.
    static let builds = [
        Self(
            owner: "Go", title: "Clean Go’s build cache", cache: "Library/Caches/go-build",
            candidates: ["/opt/homebrew/bin/go", "/usr/local/go/bin/go", "/usr/local/bin/go"],
            arguments: ["clean", "-cache"],
            // Go has no flag for the cache folder. GOTOOLCHAIN=local keeps a configured toolchain from downloading.
            environment: ["GOCACHE": "~/Library/Caches/go-build", "GOTOOLCHAIN": "local"],
            detail: "go clean -cache empties Go’s build cache. The next build compiles again.", users: ["go"]),
        // simctl has no command for these caches.
        Self(
            owner: "Simulator", title: "Simulator caches", cache: "Library/Developer/CoreSimulator/Caches",
            detail:
                "Shared caches of Simulator runtimes. The next simulator boot builds them again, which takes a few minutes.",
            users: ["launchd_sim", "Simulator"]),
    ]

    static let all = managers + downloads + builds

    static func expand(_ text: String, home: URL) -> String {
        text.hasPrefix("~/") ? home.appending(path: String(text.dropFirst(2))).path : text
    }

    func executables(home: URL) -> [String] { candidates.map { Self.expand($0, home: home) } }

    /// The first installed candidate. A Corepack shim can download a package manager before running it, and MUTX
    /// makes no network calls, so shims don't count.
    func executable(home: URL) -> String? {
        executables(home: home).first {
            FileManager.default.isExecutableFile(atPath: $0)
                && Toolchain.physical(URL(filePath: $0))?.pathComponents.contains("corepack") != true
        }
    }

    func command(home: URL) -> [String]? {
        executable(home: home).map { [$0] + arguments.map { Self.expand($0, home: home) } }
    }

    /// The tool whose command is exactly `arguments`.
    static func matching(_ arguments: [String], home: URL) -> Self? {
        guard let executable = arguments.first else { return nil }
        return all.first {
            $0.executables(home: home).contains(executable)
                && arguments.dropFirst().elementsEqual($0.arguments.map { expand($0, home: home) })
        }
    }
}

/// Tool-owned caches in home, cleared by the tool's own command or moved to Trash.
struct CacheToolRule: TidyRule, TidyActionKinds {
    let id: String
    let title: String
    let summary: String
    let group = TidyGroup.caches
    let safety: TidySafety
    /// 0 when the tool decides what is unused. Otherwise nothing inside the cache may have changed for this long.
    let defaultHours: Int
    let tools: [CacheTool]
    var actions: Set<TidyAction.Kind> { Set(tools.map { $0.candidates.isEmpty ? .trash : .command }) }

    static let packageManagers = Self(
        id: "package-manager-caches", title: "Package manager caches",
        summary: "Runs uv’s and npm’s own cache maintenance, which keeps what installs still need.",
        safety: .recoverable, defaultHours: 0, tools: CacheTool.managers)

    static let downloads = Self(
        id: "tool-download-caches", title: "Tool download caches",
        summary:
            "pip, Yarn, SwiftPM, Bun and Gradle caches untouched for a month, cleared with the tool’s own command where it has one.",
        safety: .recoverable, defaultHours: 720, tools: CacheTool.downloads)

    static let builds = Self(
        id: "tool-build-caches", title: "Shared build caches",
        summary:
            "Go’s build cache and the Simulator’s shared caches, untouched for a week while nothing uses them.",
        safety: .regenerable, defaultHours: 168, tools: CacheTool.builds)

    func territory(in context: TidyContext) -> [URL] {
        tools.map { context.home.appending(path: $0.cache, directoryHint: .isDirectory) }
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        tools.compactMap { try? evaluate($0, context: context) }
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let tool = tools.first(where: { $0.owner == finding.owner }) else {
            throw Failure("This finding belongs to another rule.")
        }
        try Toolchain.confirm(try evaluate(tool, context: context), matches: finding)
    }

    func evaluate(_ tool: CacheTool, context: TidyContext) throws -> TidyFinding {
        guard !context.liveness.running(tool.users) else { throw Failure("\(tool.owner) is running.") }
        let action: TidyAction
        if tool.candidates.isEmpty {
            action = .trash
        } else {
            guard let command = tool.command(home: context.home) else {
                throw Failure("\(tool.owner) isn’t installed.")
            }
            action = TidyAction(.command, command)
        }
        let cache = context.home.appending(path: tool.cache, directoryHint: .isDirectory)
        guard Toolchain.isDirectory(cache) else { throw Failure("There’s no \(tool.owner) cache.") }
        if context.hours(for: self) > 0 {
            let finding = try Toolchain.idleFolder(
                cache, rule: self, context: context, title: tool.title, detail: tool.detail, owner: tool.owner,
                action: action)
            guard finding.bytes > 0 else { throw Failure("It’s empty.") }
            return finding
        }
        try Toolchain.check(cache, context)
        let stats = try TreeStats.forRemoval(cache)
        return TidyFinding(
            rule: id, path: cache.path, title: tool.title, detail: tool.detail, bytes: stats.bytes,
            lastActivity: stats.newest, owner: tool.owner, action: action,
            fingerprint: try Fingerprint.of(cache))
    }
}

struct DockerBuildCacheRule: TidyRule, TidyActionKinds {
    let actions: Set<TidyAction.Kind> = [.command]
    var candidates = Self.executables

    static let executables = ["/opt/homebrew/bin/docker", "/usr/local/bin/docker"]
    static let arguments = ["builder", "prune", "-f", "--filter", "until=168h"]

    let id = "docker-build-cache"
    let title = "Docker build cache"
    let summary = "Docker’s build cache older than a week. Images, containers and volumes stay."
    let group = TidyGroup.caches
    let safety = TidySafety.recoverable
    let defaultHours = 168

    func image(_ context: TidyContext) -> URL {
        context.home.appending(path: "Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw")
    }

    func territory(in context: TidyContext) -> [URL] {
        [context.home.appending(path: "Library/Containers/com.docker.docker", directoryHint: .isDirectory)]
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        guard let docker = candidates.first(where: FileManager.default.isExecutableFile) else { return [] }
        if let size = await Self.buildCache(docker) {
            let bytes = Self.bytes(size)
            guard bytes > 0 else { return [] }
            return [
                TidyFinding(
                    rule: id, path: nil, title: "Prune Docker’s build cache",
                    detail:
                        "docker builder prune removes build cache unused for a week. Builds recreate it; volumes are never touched.",
                    bytes: bytes, lastActivity: nil, owner: "Docker",
                    action: TidyAction(.command, [docker] + Self.arguments), fingerprint: "build-cache:" + size)
            ]
        }
        let image = image(context)
        guard let info = Toolchain.info(image), info.st_mode & S_IFMT == S_IFREG else { return [] }
        return [
            TidyFinding(
                rule: id, path: image.path, title: "Docker disk image",
                detail: "Docker isn’t running, so MUTX can’t see what’s inside its disk image.",
                bytes: Int64(info.st_blocks) * 512, lastActivity: modifiedDate(info), owner: "Docker",
                action: .report,
                fingerprint: try Fingerprint.of(image))
        ]
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, finding.action.kind == .command, let docker = finding.action.arguments.first,
            candidates.contains(docker), FileManager.default.isExecutableFile(atPath: docker),
            finding.action.arguments.dropFirst().elementsEqual(Self.arguments)
        else { throw Failure("There’s nothing to do for this finding.") }
        guard let size = await Self.buildCache(docker), "build-cache:" + size == finding.fingerprint else {
            throw Failure("Docker’s build cache changed or Docker stopped.")
        }
    }

    /// The build cache's size as Docker prints it, or nil when the daemon doesn't answer within 5 seconds.
    static func buildCache(_ docker: String) async -> String? {
        guard
            let result = try? await Command.run(
                docker, ["system", "df", "--format", "json"], in: URL(filePath: "/"),
                environment: Toolchain.environment, timeout: 5, limit: 256 * 1024),
            result.status == 0, !result.truncated
        else { return nil }
        return parse(result.out)
    }

    /// `docker system df --format json` prints one object per line.
    static func parse(_ output: Data) -> String? {
        struct Line: Decodable {
            let type: String
            let size: String
            enum CodingKeys: String, CodingKey {
                case type = "Type"
                case size = "Size"
            }
        }
        return output.split(separator: UInt8(ascii: "\n")).lazy
            .compactMap { try? JSONDecoder().decode(Line.self, from: Data($0)) }
            .first { $0.type == "Build Cache" }?.size
    }

    /// Docker prints decimal units, such as `1.2GB` or `512kB`.
    static func bytes(_ size: String) -> Int64 {
        guard let match = size.wholeMatch(of: /([0-9]+(?:\.[0-9]+)?)\s*([kKMGTP]?)B/),
            let value = Double(match.1)
        else { return 0 }
        let power = ["": 0, "k": 1, "K": 1, "M": 2, "G": 3, "T": 4, "P": 5][String(match.2)] ?? 0
        return Int64(value * pow(1000, Double(power)))
    }
}

struct HomebrewCacheRule: TidyRule {
    let id = "homebrew-cache"
    let title = "Homebrew downloads"
    let summary = "Bottles and sources Homebrew downloaded more than a month ago."
    let group = TidyGroup.caches
    let safety = TidySafety.regenerable
    let defaultHours = 720

    func downloads(_ context: TidyContext) -> URL {
        context.home.appending(path: "Library/Caches/Homebrew/downloads", directoryHint: .isDirectory)
    }

    func territory(in context: TidyContext) -> [URL] {
        [context.home.appending(path: "Library/Caches/Homebrew", directoryHint: .isDirectory)]
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        // Homebrew runs as Ruby; an install in progress may still read a finished download.
        guard !context.liveness.running(["brew", "ruby"]) else { return [] }
        return Toolchain.list(downloads(context)).compactMap { try? evaluate($0.url, context: context) }
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let url = finding.url else {
            throw Failure("This finding belongs to another rule.")
        }
        guard !context.liveness.running(["brew", "ruby"]) else { throw Failure("Homebrew is running.") }
        try Toolchain.confirm(try evaluate(url, context: context), matches: finding)
    }

    func evaluate(_ url: URL, context: TidyContext) throws -> TidyFinding {
        guard url.deletingLastPathComponent().path == downloads(context).path,
            !url.path.hasSuffix(".incomplete"),
            let info = Toolchain.info(url), info.st_mode & S_IFMT == S_IFREG
        else { throw Failure("It isn’t a finished Homebrew download.") }
        try Toolchain.check(url, context)
        // curl --remote-time gives downloads the server's date, so the rename from .incomplete (ctime) or the
        // file's creation is when Homebrew fetched it.
        let date = { (time: timespec) in
            Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
        }
        let modified = max(date(info.st_mtimespec), date(info.st_ctimespec), date(info.st_birthtimespec))
        guard modified <= Toolchain.cutoff(self, context) else {
            throw Failure("Homebrew downloaded it in the last \(context.hours(for: self)) hours.")
        }
        let name =
            url.lastPathComponent.split(separator: "--", maxSplits: 1).last.map(String.init)
            ?? url.lastPathComponent
        return TidyFinding(
            rule: id, path: url.path, title: name,
            detail: "Homebrew downloads it again if it needs to reinstall this version.",
            bytes: Int64(info.st_blocks) * 512, lastActivity: modified, owner: "Homebrew", action: .trash,
            fingerprint: try Fingerprint.of(url))
    }
}
