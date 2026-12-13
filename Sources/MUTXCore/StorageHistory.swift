import Foundation

/// Keep the latest observation per clock hour, plus the first measurement of the current run.
package struct StorageHistory: Codable, Sendable {
    package struct Point: Codable, Sendable {
        package var date: Date
        package var sizes: [String: Int64]

        package func bytes(for ids: Set<String>) -> Int64? {
            guard !ids.isEmpty else { return nil }
            var sum: Int64 = 0
            for id in ids {
                guard let size = sizes[id], size >= 0, size <= Int64.max - sum else { return nil }
                sum += size
            }
            return sum
        }
    }

    package private(set) var points = [Point]()
    package init() {}

    package mutating func record(_ sizes: [String: Int64], at date: Date) {
        let limit = date.addingTimeInterval(-91 * 86_400)
        points.removeAll { $0.date < limit || $0.date >= date }
        if let prior = points.last, points.count > 1,
            Int(prior.date.timeIntervalSince1970 / 3600) == Int(date.timeIntervalSince1970 / 3600)
        {
            points.removeLast()
        }
        points.append(Point(date: date, sizes: sizes))
    }

    /// Missing data or a different selection must never look like a sudden change.
    package func change(for ids: Set<String>, since: Date) -> (from: Date, bytes: Int64)? {
        guard let last = points.last, let total = last.bytes(for: ids) else { return nil }
        for point in points where point.date >= since && point.date < last.date {
            if let value = point.bytes(for: ids) { return (point.date, total - value) }
        }
        return nil
    }

    package func series(for ids: Set<String>, dates: [Date]) -> [Double?] {
        var index = 0
        return dates.indices.map { bin in
            var value: Double?
            let end = bin + 1 == dates.count ? Date.distantFuture : dates[bin + 1]
            while index < points.count, points[index].date < end {
                let point = points[index]
                if point.date >= dates[bin] {
                    value = point.bytes(for: ids).map(Double.init)
                }
                index += 1
            }
            return value
        }
    }

    package static func load(from file: URL) throws -> Self {
        guard FileManager.default.fileExists(atPath: file.path) else { return .init() }
        return try PropertyListDecoder().decode(Self.self, from: Data(contentsOf: file))
    }

    package func save(to file: URL) throws {
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let data = try PropertyListEncoder().encode(self)
        try data.write(to: file, options: .atomic)
    }
}
