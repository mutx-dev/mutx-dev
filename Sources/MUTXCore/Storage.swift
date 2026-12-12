import CryptoKit
import Darwin
import Foundation

package enum StorageGroup: String, CaseIterable, Codable, Hashable, Sendable {
    case codex, claude, captures, temporary, builds, folders
}

package struct StorageLocation: Sendable, Identifiable {
    package let group: StorageGroup
    package let name: String
    package let root: InventoryRoot
    package var id: String { root.id }

    package static func locations(
        for groups: Set<StorageGroup>, folders: [URL] = [],
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        temporary: URL = FileManager.default.temporaryDirectory, shared: URL = URL(filePath: "/private/tmp")
    ) -> [Self] {
        var entries = [Self]()
        func add(
            _ group: StorageGroup, _ id: String, _ path: String, _ name: String,
            scope: InventoryScope = .recursive, review: InventoryReview = .none, builds: Bool = false,
            location: URL? = nil, families: Bool = false
        ) {
            guard groups.contains(group) else { return }
            let url = physical(location ?? home.appendingPathComponent(path, isDirectory: true))
            entries.append(
                Self(
                    group: group, name: name,
                    root: InventoryRoot(
                        id: group.rawValue + "." + id, url: url, scope: scope, review: review,
                        groupBuilds: builds, families: families)))
        }
        let databases = InventoryScope.shallow([
            "*.sqlite", "*.sqlite-shm", "*.sqlite-wal", "*.db", "*.db-shm", "*.db-wal",
        ])
        add(.codex, "sessions", ".codex/sessions", "Sessions")
        add(.codex, "archive", ".codex/archived_sessions", "Archived sessions")
        add(.codex, "trees", ".codex/worktrees", "Worktrees", builds: true)
        add(.codex, "db", ".codex", "Local databases", scope: databases)
        add(.codex, "outputs", ".codex/artifacts", "Artifacts")
        add(.codex, "images", ".codex/generated_images", "Generated images")
        add(.codex, "log", ".codex/log", "Logs", review: .logs)
        add(.codex, "plugins", ".codex/plugins", "Plugins")
        add(.codex, "tmp", ".codex/tmp", "Temporary files")
        add(.codex, "cache", ".codex/cache", "Cache")
        add(.codex, "shell", ".codex/shell_snapshots", "Shell snapshots")
        add(.claude, "projects", ".claude/projects", "Project sessions")
        add(.claude, "trees", ".claude/worktrees", "Worktrees", builds: true)
        add(.claude, "history", ".claude/file-history", "File history")
        add(.claude, "plugins", ".claude/plugins", "Plugins")
        add(.claude, "downloads", ".claude/downloads", "Downloads")
        add(.claude, "debug", ".claude/debug", "Debug logs", review: .logs)
        add(.claude, "db", ".claude", "Local databases", scope: databases)
        add(.claude, "tasks", ".claude/tasks", "Tasks")
        add(.claude, "backups", ".claude/backups", "Backups")
        add(.claude, "cache", ".claude/cache", "Cache")
        add(.claude, "paste", ".claude/paste-cache", "Paste cache")
        add(.claude, "sessions", ".claude/sessions", "Sessions")
        add(.claude, "sessionenv", ".claude/session-env", "Session environment")
        for (group, tool) in [(StorageGroup.codex, "Codex"), (.claude, "Claude")] {
            for name in ["Cache", "Code Cache", "GPUCache"] {
                add(
                    group, "desktop." + name, "Library/Application Support/\(tool)/\(name)",
                    "Desktop " + name.lowercased())
            }
        }
        add(.captures, "screenshots", "Pictures/Screenshots", "Screenshots", review: .captures)
        add(
            .temporary, "user", "", "User temporary files", review: .automationCaptures, location: temporary,
            families: true)
        add(.temporary, "shared", "", "My files in /tmp", location: shared, families: true)
        add(.builds, "xcode", "Library/Developer/Xcode/DerivedData", "Xcode Derived Data")
        add(.builds, "playwright", "Library/Caches/ms-playwright", "Playwright browsers")
        add(.builds, "swift", "Library/Caches/org.swift.swiftpm", "Swift packages")
        add(.builds, "npm", ".npm/_cacache", "npm cache")
        add(.builds, "cargo", ".cargo/registry", "Cargo registry")
        let known = Set(entries.map { $0.root.url.path })
        for path in Set(folders.map { physical($0).path }).sorted() where !known.contains(path) {
            let folder = URL(filePath: path, directoryHint: .isDirectory)
            guard folder.pathComponents.count > 2, !home.pathComponents.starts(with: folder.pathComponents)
            else { continue }
            let digest = SHA256.hash(data: Data(path.utf8)).prefix(12).map { String(format: "%02x", $0) }
                .joined()
            let captures = folder.lastPathComponent.lowercased() == "screenshots"
            add(
                .folders, digest, "", folder.lastPathComponent, review: captures ? .captures : .none,
                builds: !captures, location: folder)
        }
        return entries
    }

    /// Foundation can reintroduce /var after standardization. The scanner rejects symbolic links.
    package static func physical(_ url: URL) -> URL {
        let path = url.path
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") || path == "/tmp" {
            return URL(filePath: "/private" + path, directoryHint: .isDirectory)
        }
        return url
    }
}

package struct StorageRow: Identifiable, Sendable {
    package let location: StorageLocation
    package let summary: InventorySummary
    package var id: String { location.id }
    package var bytes: Int64 { summary.bytes }
    package var group: StorageGroup { location.group }
}

package struct StorageSnapshot: Sendable {
    package let date: Date
    package let rows: [StorageRow]
    package let available: Int64?
    package let capacity: Int64?
    package let issues: [StorageRow]
    /// Complete measurements by location id. An absent location counts as empty, except a chosen folder,
    /// which may sit on a disk that isn't connected.
    package let sizes: [String: Int64]
    private let groups: [String: StorageGroup]

    /// `completed` receives each row as soon as it is measured; see `Inventory.scan` for the order.
    package init(
        at date: Date, locations: [StorageLocation],
        disk: URL = FileManager.default.homeDirectoryForCurrentUser,
        progress: @Sendable (String) -> Void = { _ in }, detail: (InventoryProgress) -> Void = { _ in },
        completed: (StorageRow) -> Void = { _ in }
    ) throws {
        var current: String?
        let summaries = try Inventory.scan(
            locations.map(\.root), now: date,
            observe: {
                if $0.root != current {
                    current = $0.root
                    progress($0.root)
                }
                detail($0)
            },
            completed: { summary in
                if let location = locations.first(where: { $0.id == summary.id }) {
                    completed(StorageRow(location: location, summary: summary))
                }
            })
        let all = zip(locations, summaries).map { StorageRow(location: $0.0, summary: $0.1) }
        self.date = date
        rows = all.filter { !$0.summary.missing && ($0.summary.fileCount > 0 || !$0.summary.issues.isEmpty) }
            .sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
        issues = all.filter { !$0.summary.issues.isEmpty }
        sizes = Dictionary(
            uniqueKeysWithValues: all.compactMap { row in
                if row.summary.isComplete { return (row.id, row.bytes) }
                let absent = row.summary.missing && row.summary.issues.isEmpty && row.group != .folders
                return absent ? (row.id, 0) : nil
            })
        groups = Dictionary(uniqueKeysWithValues: locations.map { ($0.id, $0.group) })
        let info = try? disk.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey])
        available = info?.volumeAvailableCapacity.map(Int64.init)
        capacity = info?.volumeTotalCapacity.map(Int64.init)
    }

    /// Ids to compare against history, including emptied and absent locations that `rows` leaves out.
    /// Comparing only the visible rows would hide the decrease of a folder that was emptied.
    package func comparable(_ group: StorageGroup?) -> Set<String> {
        Set(sizes.keys.filter { group == nil || groups[$0] == group })
    }
}

/// One alert per excursion. A recovery below the threshold re-arms the corresponding warning.
package struct StoragePressure: Sendable, Equatable, Codable {
    package private(set) var low = false
    package private(set) var growth = false
    package init() {}

    package mutating func update(
        free: Int64?, increase: Int64?, freeLimit: Int64, growthLimit: Int64
    ) -> Bool {
        let before = self
        if let free { low = freeLimit > 0 && free < freeLimit }
        if let increase { growth = growthLimit > 0 && increase >= growthLimit }
        return (!before.low && low) || (!before.growth && growth)
    }
}

extension InventorySummary {
    /// Bytes last modified in each bin. `bins` are ascending bin starts and the last bin ends at `end`.
    /// Buckets are UTC hours, so in a zone with a half or quarter hour offset each bin takes the UTC hour starting in it.
    package func modified(in bins: [Date], through end: Date) -> [Int64] {
        var values = [Int64](repeating: 0, count: bins.count)
        guard let first = bins.first else { return values }
        for (hour, bytes) in buckets where hour >= first && hour < end {
            var low = 0
            var high = bins.count - 1
            while low < high {
                let middle = (low + high + 1) / 2
                if bins[middle] <= hour { low = middle } else { high = middle - 1 }
            }
            values[low] += bytes
        }
        return values
    }
}
