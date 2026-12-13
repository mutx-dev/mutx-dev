import Darwin
import Foundation

/// A package manager's own maintenance command for its download cache.
struct CacheTool: Sendable {
    let owner: String
    /// Absolute paths; a leading `~/` means the user's home.
    let candidates: [String]
    /// Relative to home.
    let cache: String
    let arguments: [String]
    let detail: String

    static let all = [
        Self(
            owner: "uv", candidates: ["/opt/homebrew/bin/uv", "~/.local/bin/uv"], cache: ".cache/uv",
            arguments: ["cache", "prune"],
            detail: "uv cache prune removes entries no environment uses. uv downloads them again when needed."),
        Self(
            owner: "npm", candidates: ["/opt/homebrew/bin/npm", "/usr/local/bin/npm"], cache: ".npm/_cacache",
            arguments: ["cache", "verify"],
            detail:
                "npm cache verify removes unreferenced and corrupt data. npm downloads packages again when needed."
        ),
    ]

    func executables(home: URL) -> [String] {
        candidates.map { $0.hasPrefix("~/") ? home.appending(path: String($0.dropFirst(2))).path : $0 }
    }

    func executable(home: URL) -> String? {
        executables(home: home).first(where: FileManager.default.isExecutableFile)
    }
}

struct PackageManagerCachesRule: TidyRule, TidyActionKinds {
    let actions: Set<TidyAction.Kind> = [.command]
    let id = "package-manager-caches"
    let title = "Package manager caches"
    let summary = "Runs uv’s and npm’s own cache maintenance, which keeps what installs still need."
    let group = TidyGroup.caches
    let safety = TidySafety.recoverable
    // The tools decide what is unused; idle time doesn't apply.
    let defaultHours = 0

    func territory(in context: TidyContext) -> [URL] {
        CacheTool.all.map { context.home.appending(path: $0.cache, directoryHint: .isDirectory) }
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        CacheTool.all.compactMap { try? evaluate($0, context: context, measure: true) }
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let tool = CacheTool.all.first(where: { $0.owner == finding.owner }) else {
            throw Failure("This finding belongs to another rule.")
        }
        try Toolchain.confirm(try evaluate(tool, context: context, measure: false), matches: finding)
    }

    func evaluate(_ tool: CacheTool, context: TidyContext, measure: Bool) throws -> TidyFinding {
        guard let executable = tool.executable(home: context.home) else {
            throw Failure("\(tool.owner) isn’t installed.")
        }
        let cache = context.home.appending(path: tool.cache, directoryHint: .isDirectory)
        guard Toolchain.isDirectory(cache) else { throw Failure("There’s no \(tool.owner) cache.") }
        try Toolchain.check(cache, context)
        let stats = measure ? TreeStats.measure(cache, deadline: Date().addingTimeInterval(20)) : TreeStats()
        return TidyFinding(
            rule: id, path: cache.path, title: "Prune the \(tool.owner) cache", detail: tool.detail,
            bytes: stats.bytes,
            lastActivity: stats.newest, owner: tool.owner,
            action: TidyAction(.command, [executable] + tool.arguments),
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
