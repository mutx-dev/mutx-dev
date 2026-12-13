import CryptoKit
import Foundation

/// Docker's own view of its objects, read with the CLI. Nil whenever the daemon doesn't answer, so a stopped
/// Docker means no findings rather than an error.
enum DockerCLI {
    /// One image or container as `docker … ls --format json` prints it.
    struct Item: Sendable, Hashable {
        let id: String
        let name: String
        let created: Date
        let bytes: Int64
    }

    @Sendable static func output(_ docker: String, _ arguments: [String]) async -> Data? {
        guard
            let result = try? await Command.run(
                docker, arguments, in: URL(filePath: "/"), environment: Toolchain.environment, timeout: 20,
                limit: 4 * 1024 * 1024),
            result.status == 0, !result.truncated
        else { return nil }
        return result.out
    }

    /// One JSON object per line. Nil when any line doesn't parse, so a format change never reads as "nothing".
    static func items(_ output: Data) -> [Item]? {
        struct Line: Decodable {
            let id: String
            let created: String
            let size: String
            let repository: String?
            let names: String?
            let image: String?
            enum CodingKeys: String, CodingKey {
                case id = "ID"
                case created = "CreatedAt"
                case size = "Size"
                case repository = "Repository"
                case names = "Names"
                case image = "Image"
            }
        }
        var items = [Item]()
        for line in output.split(separator: UInt8(ascii: "\n")) where !line.allSatisfy({ $0 == 32 }) {
            guard let raw = try? JSONDecoder().decode(Line.self, from: Data(line)),
                let created = date(raw.created)
            else { return nil }
            // A container's size reads `12kB (virtual 1.2GB)`: only the first part is its own.
            let size = raw.size.split(separator: " ").first.map(String.init) ?? ""
            items.append(
                Item(
                    id: raw.id, name: raw.names ?? raw.image ?? raw.repository ?? raw.id, created: created,
                    bytes: DockerBuildCacheRule.bytes(size)))
        }
        return items.sorted { $0.id < $1.id }
    }

    /// Docker prints Go's default time format, such as `2026-05-01 10:00:00 +0200 CEST`.
    static func date(_ text: String) -> Date? {
        let parts = text.split(separator: " ")
        guard parts.count >= 3 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return formatter.date(from: parts[0...2].joined(separator: " "))
    }

    /// The `Reclaimable` column of one row of `docker system df --format json`.
    static func reclaimable(_ output: Data, type: String) -> String? {
        struct Line: Decodable {
            let type: String
            let reclaimable: String
            enum CodingKeys: String, CodingKey {
                case type = "Type"
                case reclaimable = "Reclaimable"
            }
        }
        return output.split(separator: UInt8(ascii: "\n")).lazy
            .compactMap { try? JSONDecoder().decode(Line.self, from: Data($0)) }
            .first { $0.type == type }?.reclaimable
    }

    static func digest(_ items: [Item]) -> String {
        let text = items.map(\.id).joined(separator: "\n")
        return SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

/// Untagged images or stopped containers older than the rule's idle time, removed by Docker's own prune with an
/// `until` filter, so Docker applies the same age limit when it acts.
struct DockerPruneRule: TidyRule, TidyActionKinds {
    enum Kind: Sendable { case images, containers }
    let kind: Kind
    var candidates = DockerBuildCacheRule.executables
    var run: @Sendable (String, [String]) async -> Data? = DockerCLI.output

    var id: String { kind == .images ? "docker-dangling-images" : "docker-stopped-containers" }
    var title: String { kind == .images ? "Untagged Docker images" : "Stopped Docker containers" }
    var summary: String {
        kind == .images
            ? "Docker images with no tag, created more than a week ago. Docker keeps any a container uses."
            : "Docker containers that stopped and were created more than a week ago. Volumes stay."
    }
    let group = TidyGroup.caches
    // A stopped container's writable layer can hold the only copy of what ran in it.
    var safety: TidySafety { kind == .images ? .recoverable : .irreplaceable }
    let defaultHours = 168
    let actions: Set<TidyAction.Kind> = [.command]

    func territory(in context: TidyContext) -> [URL] { [] }

    /// Docker's prune refuses filters shorter than a day in MUTX's allowlist.
    func hours(_ context: TidyContext) -> Int { max(24, context.hours(for: self)) }

    func arguments(_ context: TidyContext) -> [String] {
        [kind == .images ? "image" : "container", "prune", "-f", "--filter", "until=\(hours(context))h"]
    }

    var listing: [String] {
        switch kind {
        case .images: ["image", "ls", "--filter", "dangling=true", "--no-trunc", "--format", "json"]
        case .containers:
            [
                "container", "ls", "--all", "--size", "--no-trunc", "--filter", "status=exited", "--filter",
                "status=created", "--filter", "status=dead", "--format", "json",
            ]
        }
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        guard let docker = candidates.first(where: FileManager.default.isExecutableFile),
            let finding = await evaluate(docker, context)
        else { return [] }
        return [finding]
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, finding.action.kind == .command, let docker = finding.action.arguments.first,
            candidates.contains(docker), FileManager.default.isExecutableFile(atPath: docker)
        else { throw Failure("There’s nothing to do for this finding.") }
        guard let fresh = await evaluate(docker, context), fresh.fingerprint == finding.fingerprint,
            fresh.action == finding.action
        else { throw Failure("What Docker would remove changed, or Docker stopped.") }
    }

    func evaluate(_ docker: String, _ context: TidyContext) async -> TidyFinding? {
        guard let output = await run(docker, listing), let items = DockerCLI.items(output) else { return nil }
        let cutoff = context.now.addingTimeInterval(-Double(hours(context)) * 3600)
        let old = items.filter { $0.created <= cutoff }
        guard !old.isEmpty else { return nil }
        let count =
            old.count == 1
            ? "1 \(kind == .images ? "image" : "container")"
            : "\(old.count) \(kind == .images ? "images" : "containers")"
        let detail =
            kind == .images
            ? "\(count) with no tag, created over \(hours(context) / 24) days ago. docker image prune removes them, except any a container still uses, and a build or pull recreates them."
            : "\(count) stopped, created over \(hours(context) / 24) days ago: \(old.prefix(3).map(\.name).joined(separator: ", "))\(old.count > 3 ? ", …" : ""). docker container prune deletes what was written inside them for good. Named volumes stay."
        return TidyFinding(
            rule: id, path: nil,
            title: kind == .images ? "Prune untagged Docker images" : "Prune stopped Docker containers",
            detail: detail, bytes: old.reduce(0) { $0 &+ $1.bytes }, lastActivity: old.map(\.created).max(),
            owner: "Docker", action: TidyAction(.command, [docker] + arguments(context)),
            fingerprint: "\(kind == .images ? "images" : "containers"):" + DockerCLI.digest(old))
    }
}

/// Volumes no container uses. Only Docker knows what they hold, and they're often databases, so MUTX lists them.
struct DockerVolumesRule: TidyRule {
    var candidates = DockerBuildCacheRule.executables
    var run: @Sendable (String, [String]) async -> Data? = DockerCLI.output

    let id = "docker-volumes"
    let title = "Unused Docker volumes"
    let summary = "Docker volumes no container uses. Listed for their size; they often hold databases."
    let group = TidyGroup.caches
    let safety = TidySafety.irreplaceable
    let defaultHours = 0

    func territory(in context: TidyContext) -> [URL] { [] }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        guard let docker = candidates.first(where: FileManager.default.isExecutableFile),
            let listed = await run(
                docker, ["volume", "ls", "--filter", "dangling=true", "--format", "{{.Name}}"])
        else { return [] }
        let names = String(decoding: listed, as: UTF8.self).split(separator: "\n").map(String.init).sorted()
        guard !names.isEmpty else { return [] }
        let usage = await run(docker, ["system", "df", "--format", "json"])
        let bytes = usage.flatMap { DockerCLI.reclaimable($0, type: "Local Volumes") }.map {
            DockerBuildCacheRule.bytes(String($0.split(separator: " ").first ?? ""))
        }
        return [
            TidyFinding(
                rule: id, path: nil,
                title: names.count == 1 ? "1 unused Docker volume" : "\(names.count) unused Docker volumes",
                detail:
                    "No container uses \(names.prefix(3).joined(separator: ", "))\(names.count > 3 ? ", …" : ""). Check what they hold, then remove one with docker volume rm <name>.",
                bytes: bytes ?? 0, lastActivity: nil, owner: "Docker",
                action: TidyAction(.report, ["docker-volumes"]),
                fingerprint: "volumes:" + names.joined(separator: ","))
        ]
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        throw Failure("MUTX only reports this; it never acts on it.")
    }
}
