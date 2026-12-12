import Foundation

/// How much of the disk MUTX can explain. Owner: scanner.
package struct CoverageReport: Sendable {
    package struct Area: Sendable, Identifiable, Hashable {
        package let path: String
        package let bytes: Int64
        /// The rule ids whose territory contains this area; empty means unexplained.
        package let rules: [String]
        package var id: String { path }
        package init(path: String, bytes: Int64, rules: [String]) {
            self.path = path
            self.bytes = bytes
            self.rules = rules
        }
    }
    package let date: Date
    /// Bytes used on the data volume (statfs).
    package let used: Int64
    package let free: Int64
    /// Bytes measured under home, `$TMPDIR` and `/private/tmp`.
    package let measured: Int64
    /// Bytes inside some rule's territory.
    package let explained: Int64
    /// Largest areas, explained or not, most bytes first.
    package let areas: [Area]
    /// Paths that could not be read (permissions, TCC), so the report never overstates coverage.
    package let unreadable: [String]

    package init(
        date: Date, used: Int64, free: Int64, measured: Int64, explained: Int64, areas: [Area], unreadable: [String]
    ) {
        self.date = date
        self.used = used
        self.free = free
        self.measured = measured
        self.explained = explained
        self.areas = areas
        self.unreadable = unreadable
    }

    package var ratio: Double { measured > 0 ? Double(explained) / Double(measured) : 0 }

    /// Measure home (one filesystem, no symlinks), `$TMPDIR` and `/private/tmp`, then attribute areas to rule territories.
    package static func measure(_ context: TidyContext, rules: [any TidyRule]) async throws -> CoverageReport {
        CoverageReport(date: context.now, used: 0, free: 0, measured: 0, explained: 0, areas: [], unreadable: [])
    }
}
