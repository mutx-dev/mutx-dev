import Foundation
import Security

/// Bollard can identify running workloads in a project. No command, PID or listener details are retained.
package struct BollardActivity: Sendable {
    private struct Workload: Decodable { let directory: String }
    private let folders: Set<String>
    package var count: Int { folders.count }
    package static let app = URL(filePath: "/Applications/Bollard.app", directoryHint: .isDirectory)

    init(data: Data) throws {
        let workloads = try JSONDecoder().decode([Workload].self, from: data)
        folders = Set(
            workloads.compactMap { workload -> String? in
                let path = workload.directory
                guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
                let url = StorageLocation.physical(
                    URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL)
                guard url.pathComponents.count > 2, url.path != NSHomeDirectory() else { return nil }
                return url.path.lowercased()
            })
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
