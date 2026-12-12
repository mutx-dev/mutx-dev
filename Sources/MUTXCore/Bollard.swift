import Foundation
import Security

/// Bollard can identify running workloads in a project. Only each workload's PID, name and folders are retained.
package struct BollardActivity: Sendable {
    /// A running workload and every folder it works in: its root's working directory, the project root and each
    /// member's working directory when Bollard reports them.
    package struct Workload: Sendable, Hashable {
        package let pid: Int32
        package let name: String
        package let directories: [String]
    }

    private struct Entry: Decodable {
        let directory: String
        let pid: Int32?
        let name: String?
        let projectDirectory: String?
        let directories: [String]?
        let section: String?
    }

    private let folders: Set<String>
    package let workloads: [Workload]
    package var count: Int { folders.count }
    /// Bollard's own lanes, for a "Running" summary next to what MUTX can reclaim.
    package let agents: Int
    package let servers: Int
    package static let app = URL(filePath: "/Applications/Bollard.app", directoryHint: .isDirectory)

    init(data: Data) throws {
        let entries = try JSONDecoder().decode([Entry].self, from: data)
        workloads = entries.map { entry in
            let paths =
                [entry.directory] + (entry.projectDirectory.map { [$0] } ?? []) + (entry.directories ?? [])
            return Workload(
                pid: entry.pid ?? -1, name: entry.name ?? "Bollard workload",
                directories: Array(Set(paths.compactMap(Self.folder))).sorted())
        }
        folders = Set(workloads.flatMap(\.directories).map { $0.lowercased() })
        agents = entries.count { $0.section == "Agents" }
        servers = entries.count { $0.section == "Servers" }
    }

    /// The physical path of a usable workload folder. The root and home are too broad to mean anything.
    private static func folder(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        let url = StorageLocation.physical(URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL)
        guard url.pathComponents.count > 2, url.path != NSHomeDirectory() else { return nil }
        return url.path
    }

    package func touches(_ url: URL) -> Bool {
        let path = StorageLocation.physical(url).path.lowercased()
        return folders.contains { $0 == path || $0.hasPrefix(path + "/") || path.hasPrefix($0 + "/") }
    }

    package static func read() async throws -> Self {
        var code: SecStaticCode?
        var rule: SecRequirement?
        let flags = SecCSFlags()
        let requirement =
            #"anchor apple generic and identifier "com.fortunexbt.bollard" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"#
        guard SecStaticCodeCreateWithPath(app as CFURL, flags, &code) == errSecSuccess, let code,
            SecRequirementCreateWithString(requirement as CFString, flags, &rule) == errSecSuccess,
            let rule, SecStaticCodeCheckValidity(code, flags, rule) == errSecSuccess,
            let binary = Bundle(url: app)?.executableURL, binary.path == app.path + "/Contents/MacOS/Bollard"
        else { throw Failure("Install the signed Bollard app in Applications, or turn off the connection.") }
        let result = try await Command.run(
            binary.path, ["--json"], in: app.deletingLastPathComponent(),
            environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory()],
            timeout: 20, limit: 8 * 1024 * 1024)
        guard result.status == 0, !result.truncated, let snapshot = try? Self(data: result.out) else {
            throw Failure("Bollard couldn’t report active folders. Refresh before reviewing files.")
        }
        return snapshot
    }
}
