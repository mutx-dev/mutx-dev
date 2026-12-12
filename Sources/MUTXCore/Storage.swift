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
            location: URL? = nil, families: Bool = false, protected: Set<String> = []
        ) {
            guard groups.contains(group) else { return }
            let url = physical(location ?? sibling(home.appendingPathComponent(path, isDirectory: true)))
            entries.append(
                Self(
                    group: group, name: name,
                    root: InventoryRoot(
                        id: group.rawValue + "." + id, url: url, scope: scope, review: review,
                        groupBuilds: builds, families: families, protectedNames: protected)))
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
            families: true, protected: systemProtected)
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

    /// Folders in `$TMPDIR` that macOS denies to every unsandboxed app. `TemporaryItems`, directly in `$TMPDIR` and in
    /// each per-bundle folder there, holds file replacement copies.
    package static let systemProtected: Set<String> = ["TemporaryItems"]

    /// Apps move a folder aside and leave a link in its place, such as Claude's `Cache -> Cache.noindex`. The scanner
    /// never follows links, so a link to a sibling folder is measured at its target. Any other link stays as it is
    /// and is reported unreadable.
    static func sibling(_ url: URL) -> URL {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path),
            !target.isEmpty, !target.contains("/"), target != ".", target != ".."
        else { return url }
        return url.deletingLastPathComponent().appending(path: target, directoryHint: .isDirectory)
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
    /// Locations whose rows still come from an earlier scan, or aren't measured yet, while a scan runs.
    package let pending: Set<String>
    /// Shown from the last saved scan, before this launch measured anything.
    package let restored: Bool
    private let groups: [String: StorageGroup]

    /// True while any row may still change: a restored snapshot or one with locations left to measure.
    package var updating: Bool { restored || !pending.isEmpty }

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
        let (available, capacity) = Self.volume(disk)
        self.init(
            date: date, measured: zip(locations, summaries).map { StorageRow(location: $0.0, summary: $0.1) },
            locations: locations, available: available, capacity: capacity)
    }

    /// Rows from the disk index where it can answer, in location order, measuring only the locations it can't.
    /// `completed` receives each row as soon as it is known.
    package init(
        at date: Date, locations: [StorageLocation], index: DiskIndex,
        disk: URL = FileManager.default.homeDirectoryForCurrentUser,
        detail: (InventoryProgress) -> Void = { _ in },
        completed: (StorageRow) -> Void = { _ in }
    ) throws {
        let indexed = Inventory.summaries(locations.map(\.root), index: index, now: date)
        var rows = [StorageRow]()
        for (location, summary) in zip(locations, indexed) {
            guard let summary else { continue }
            let row = StorageRow(location: location, summary: summary)
            rows.append(row)
            completed(row)
        }
        let rest = zip(locations, indexed).filter { $0.1 == nil }.map(\.0)
        if !rest.isEmpty {
            let scanned = try Inventory.scan(
                rest.map(\.root), now: date, observe: detail,
                completed: { summary in
                    if let location = rest.first(where: { $0.id == summary.id }) {
                        completed(StorageRow(location: location, summary: summary))
                    }
                })
            rows += zip(rest, scanned).map { StorageRow(location: $0.0, summary: $0.1) }
        }
        let (available, capacity) = Self.volume(disk)
        self.init(
            date: date, measured: rows, locations: locations, available: available, capacity: capacity)
    }

    /// `measured` holds one row per measured location. Unless given, `pending` is every location without a row.
    package init(
        date: Date, measured: [StorageRow], locations: [StorageLocation], available: Int64?, capacity: Int64?,
        sizes earlier: [String: Int64] = [:], pending: Set<String>? = nil, restored: Bool = false
    ) {
        self.date = date
        rows = measured.filter {
            !$0.summary.missing && ($0.summary.fileCount > 0 || !$0.summary.issues.isEmpty)
        }
        .sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
        issues = measured.filter { !$0.summary.issues.isEmpty }
        var sizes = earlier
        for row in measured {
            let absent = row.summary.missing && row.summary.issues.isEmpty && row.group != .folders
            if row.summary.isComplete || absent {
                sizes[row.id] = row.summary.isComplete ? row.bytes : 0
            } else {
                sizes[row.id] = nil
            }
        }
        let ids = Set(locations.map(\.id))
        self.sizes = sizes.filter { ids.contains($0.key) }
        self.pending = pending ?? ids.subtracting(measured.map(\.id))
        self.restored = restored
        groups = Dictionary(uniqueKeysWithValues: locations.map { ($0.id, $0.group) })
        self.available = available
        self.capacity = capacity
    }

    /// What to show while a scan runs: rows measured so far, and `earlier` rows for the locations still pending.
    /// History keeps comparing against `earlier` sizes until the scan finishes.
    package static func progress(
        _ fresh: [StorageRow], over earlier: StorageSnapshot?, locations: [StorageLocation], date: Date
    ) -> StorageSnapshot {
        let ids = Set(locations.map(\.id))
        let done = Set(fresh.map(\.id))
        let kept = (earlier?.measuredRows ?? []).filter { ids.contains($0.id) && !done.contains($0.id) }
        return StorageSnapshot(
            date: earlier?.date ?? date, measured: fresh + kept, locations: locations,
            available: earlier?.available, capacity: earlier?.capacity, sizes: earlier?.sizes ?? [:],
            pending: ids.subtracting(done))
    }

    /// Rows and issue rows, once each.
    private var measuredRows: [StorageRow] {
        let shown = Set(rows.map(\.id))
        return rows + issues.filter { !shown.contains($0.id) }
    }

    private static func volume(_ disk: URL) -> (Int64?, Int64?) {
        let info = try? disk.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey])
        return (info?.volumeAvailableCapacity.map(Int64.init), info?.volumeTotalCapacity.map(Int64.init))
    }

    /// Whether a location of `group` is still waiting for this scan.
    package func isPending(_ group: StorageGroup) -> Bool { pending.contains { groups[$0] == group } }

    /// Ids to compare against history, including emptied and absent locations that `rows` leaves out.
    /// Comparing only the visible rows would hide the decrease of a folder that was emptied.
    package func comparable(_ group: StorageGroup?) -> Set<String> {
        Set(sizes.keys.filter { group == nil || groups[$0] == group })
    }
}

/// The last complete scan, saved so the next launch can show it at once. Holds sizes, the age histogram and the
/// largest entries per location, never file contents or review candidates.
package struct StoredStorage: Codable, Sendable {
    package let date: Date
    package let available: Int64?
    package let capacity: Int64?
    package let sizes: [String: Int64]
    package let summaries: [String: InventorySummary.Stored]

    package init(_ snapshot: StorageSnapshot) {
        date = snapshot.date
        available = snapshot.available
        capacity = snapshot.capacity
        sizes = snapshot.sizes
        let shown = Set(snapshot.rows.map(\.id))
        let rows = snapshot.rows + snapshot.issues.filter { !shown.contains($0.id) }
        summaries = Dictionary(
            rows.map { ($0.id, $0.summary.stored(now: snapshot.date)) }, uniquingKeysWith: { first, _ in first }
        )
    }

    /// Rows for the locations still selected. Every location is pending until a new scan measures it.
    package func snapshot(locations: [StorageLocation]) -> StorageSnapshot? {
        let rows = locations.compactMap { location in
            summaries[location.id].map {
                StorageRow(location: location, summary: InventorySummary(root: location.root, stored: $0))
            }
        }
        guard !rows.isEmpty else { return nil }
        return StorageSnapshot(
            date: date, measured: rows, locations: locations, available: available, capacity: capacity,
            sizes: sizes, restored: true)
    }

    package static func load(from file: URL) -> Self? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? PropertyListDecoder().decode(Self.self, from: data)
    }

    package func save(to file: URL) throws {
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(self).write(to: file, options: .atomic)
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
