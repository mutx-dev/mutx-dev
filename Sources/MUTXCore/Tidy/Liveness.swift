import Foundation

/// Which processes currently use which paths. Captured once per survey and again before acting.
/// Owner: engine. Skeleton until the libproc census lands.
package struct Liveness: Sendable {
    package struct Holder: Sendable, Hashable {
        package let pid: Int32
        package let name: String
        /// The path the process holds: its working directory, an open file, or a Bollard workload directory.
        package let path: String
        package init(pid: Int32, name: String, path: String) {
            self.pid = pid
            self.name = name
            self.path = path
        }
    }
    package struct Summary: Sendable, Codable, Hashable {
        package let processes: Int
        package let paths: Int
        /// False when some of the user's processes could not be inspected. Rules must then treat everything as held.
        package let complete: Bool
        package let bollard: Bool
        package init(processes: Int, paths: Int, complete: Bool, bollard: Bool) {
            self.processes = processes
            self.paths = paths
            self.complete = complete
            self.bollard = bollard
        }
    }

    package let holders: [Holder]
    package let programs: Set<String>
    package let summary: Summary

    package init(holders: [Holder], programs: Set<String>, complete: Bool, bollard: Bool = false) {
        self.holders = holders
        self.programs = programs
        summary = Summary(
            processes: Set(holders.map(\.pid)).count, paths: holders.count, complete: complete, bollard: bollard)
    }

    /// Capture every working directory and open file of the user's processes, plus Bollard workloads if enabled.
    package static func capture(bollard: Bool) async -> Liveness {
        Liveness(holders: [], programs: [], complete: false, bollard: bollard)
    }

    /// The first process holding `url` itself, something inside it, or (for a cwd) an ancestor at most `url`.
    /// When the census is incomplete, returns a synthetic holder so callers fail closed.
    package func holder(of url: URL) -> Holder? {
        guard summary.complete else { return Holder(pid: 0, name: "unknown", path: url.path) }
        let path = url.path
        return holders.first { $0.path == path || $0.path.hasPrefix(path + "/") }
    }

    /// True when a process whose executable name is in `names` is running.
    package func running(_ names: Set<String>) -> Bool { !programs.isDisjoint(with: names) }
}
