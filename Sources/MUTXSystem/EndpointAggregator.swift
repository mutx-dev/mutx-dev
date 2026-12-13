import Foundation

/// Paths and programs the Endpoint Security client never reports. Muted in the kernel with `es_mute_path`, and
/// checked again here so a muting the kernel didn't apply can't feed the client its own writes.
package enum EndpointMutes {
    /// Target prefixes: the system, devices, system databases and logs, Spotlight and FSEvents stores, and the
    /// client's own output.
    package static let targets = [
        "/System/", "/dev/", "/private/var/db/", "/private/var/vm/", "/private/var/log/", "/.Spotlight-V100/",
        "/.fseventsd/", "/System/Volumes/Data/.Spotlight-V100/", "/System/Volumes/Data/.fseventsd/",
        "/Library/Application Support/MUTX/",
    ]
    /// Executable prefixes of system daemons. `/usr/bin` stays reported: agents run `git`, `cp` and `rm` from there.
    package static let processes = ["/System/Library/", "/usr/libexec/", "/usr/sbin/"]

    package static func muted(_ path: String) -> Bool { targets.contains { path.hasPrefix($0) } }
}

/// Folds file events into per-directory and per-process totals between flushes.
///
/// Sizes are allocated bytes. A file's growth is its size now minus the size last seen, so every write to a file that
/// stays open counts as it happens. A file first seen at a write starts from its size then: that first write isn't
/// counted, and nothing is ever counted twice. Renames move bytes between folders without charging anyone.
package struct EndpointAggregator: Sendable {
    /// Most directories one record lists. Deeper ones fold into their parents past it.
    package let limit: Int
    /// Most file sizes remembered. Past it the memory starts over, which only costs the next first writes.
    package let files: Int
    package private(set) var start: Date

    private struct Key: Hashable {
        let device: Int64
        let inode: UInt64
    }
    private struct Totals {
        var written: Int64 = 0
        var freed: Int64 = 0
        var created = 0
        var deleted = 0
    }
    private struct Folder {
        var net: Int64 = 0
        var totals = Totals()
        var by: [EndpointResponsible: Int64] = [:]

        mutating func merge(_ other: Folder) {
            net &+= other.net
            totals.written &+= other.totals.written
            totals.freed &+= other.totals.freed
            totals.created += other.totals.created
            totals.deleted += other.totals.deleted
            by.merge(other.by) { $0 &+ $1 }
        }
    }
    private struct User {
        var processes: [EndpointResponsible: Totals] = [:]
        var folders: [String: Folder] = [:]
    }

    private var sizes: [Key: Int64] = [:]
    private var users: [UInt32: User] = [:]

    package init(start: Date, limit: Int = 4096, files: Int = 1 << 20) {
        self.start = start
        self.limit = limit
        self.files = files
    }

    package var isEmpty: Bool { users.isEmpty }

    package mutating func add(_ event: EndpointEvent, charged: EndpointResponsible) {
        guard !EndpointMutes.muted(event.path) else { return }
        if sizes.count >= files { sizes = [:] }
        let key = Key(device: event.device, inode: event.inode)
        let folder = Self.folder(of: event.path)
        switch event.kind {
        case .create:
            if !event.isDirectory { sizes[key] = event.allocated }
            record(event.uid, folder, charged, delta: event.isDirectory ? 0 : event.allocated, created: 1)
        case .write, .close, .truncate:
            guard !event.isDirectory else { return }
            let before = sizes[key] ?? event.allocated
            sizes[key] = event.allocated
            record(event.uid, folder, charged, delta: event.allocated - before)
        case .unlink:
            let before = sizes.removeValue(forKey: key) ?? event.allocated
            let freed = !event.isDirectory && event.links <= 1 ? before : 0
            record(event.uid, folder, charged, delta: -freed, deleted: 1)
        case .rename:
            let moved = event.isDirectory ? 0 : event.allocated
            if !event.isDirectory { sizes[key] = event.allocated }
            if let source = event.source, !EndpointMutes.muted(source) {
                record(event.uid, Self.folder(of: source), charged, delta: -moved, deleted: 1, charging: false)
            }
            record(event.uid, folder, charged, delta: moved, created: 1, charging: false)
        case .clone:
            // A clone shares the source's blocks until one of them is written.
            record(event.uid, folder, charged, delta: 0, created: 1)
        }
    }

    private mutating func record(
        _ uid: UInt32, _ path: String, _ charged: EndpointResponsible, delta: Int64, created: Int = 0,
        deleted: Int = 0, charging: Bool = true
    ) {
        var user = users[uid] ?? User()
        var folder = user.folders[path] ?? Folder()
        var process = user.processes[charged] ?? Totals()
        folder.net &+= delta
        folder.totals.created += created
        folder.totals.deleted += deleted
        if charging {
            process.created += created
            process.deleted += deleted
        }
        if charging && delta > 0 {
            folder.totals.written &+= delta
            folder.by[charged, default: 0] &+= delta
            process.written &+= delta
        } else if charging && delta < 0 {
            folder.totals.freed &+= -delta
            process.freed &+= -delta
        }
        user.folders[path] = folder
        user.processes[charged] = process
        users[uid] = user
    }

    /// One record per user for everything since the last flush, then starts over. File sizes are kept.
    package mutating func flush(end: Date) -> [EndpointRecord] {
        defer {
            users = [:]
            start = end
        }
        return users.keys.sorted().compactMap { uid -> EndpointRecord? in
            guard var user = users[uid] else { return nil }
            Self.fold(&user.folders, limit: limit)
            let order = user.processes.keys.sorted {
                (user.processes[$0]?.written ?? 0, $1.name, $1.pid) > (
                    user.processes[$1]?.written ?? 0, $0.name, $0.pid
                )
            }
            let index = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
            let processes = order.map { charged in
                let totals = user.processes[charged] ?? Totals()
                return EndpointRecord.Process(
                    name: charged.name, executable: charged.executable, pid: charged.pid,
                    written: totals.written,
                    freed: totals.freed, created: totals.created, deleted: totals.deleted)
            }
            let folders = user.folders.keys.sorted().map { path in
                let folder = user.folders[path] ?? Folder()
                return EndpointRecord.Directory(
                    path: path, net: folder.net, written: folder.totals.written, created: folder.totals.created,
                    deleted: folder.totals.deleted,
                    by: folder.by.compactMap { charged, bytes in
                        index[charged].map { EndpointRecord.Share(process: $0, bytes: bytes) }
                    }.sorted { ($0.bytes, $1.process) > ($1.bytes, $0.process) })
            }
            return EndpointRecord(start: start, end: end, uid: uid, processes: processes, directories: folders)
        }
    }

    /// Folds the deepest folders into their parents until at most `limit` remain.
    private static func fold(_ folders: inout [String: Folder], limit: Int) {
        while folders.count > limit {
            let deepest = folders.keys.map(depth).max() ?? 0
            guard deepest > 1 else { return }
            for path in folders.keys where depth(path) == deepest {
                guard let folder = folders.removeValue(forKey: path) else { continue }
                folders[Self.folder(of: path), default: Folder()].merge(folder)
            }
        }
    }

    private static func depth(_ path: String) -> Int { path.split(separator: "/").count }

    static func folder(of path: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }
}

/// What the extension publishes for one user and one interval. Compact keys keep a day of records small.
package struct EndpointRecord: Codable, Sendable, Equatable {
    package struct Process: Codable, Sendable, Equatable {
        package let name: String
        package let executable: String
        package let pid: Int32
        package let written: Int64
        package let freed: Int64
        package let created: Int
        package let deleted: Int

        enum CodingKeys: String, CodingKey {
            case name = "n", executable = "x", pid = "i", written = "w", freed = "f", created = "c", deleted =
                "d"
        }
    }
    package struct Directory: Codable, Sendable, Equatable {
        package let path: String
        /// Allocated bytes added minus removed, renames included.
        package let net: Int64
        package let written: Int64
        package let created: Int
        package let deleted: Int
        /// Bytes written here by each process, as indexes into `processes`.
        package let by: [Share]

        enum CodingKeys: String, CodingKey {
            case path = "p", net = "b", written = "w", created = "c", deleted = "d", by = "by"
        }
    }
    package struct Share: Codable, Sendable, Equatable {
        package let process: Int
        package let bytes: Int64

        enum CodingKeys: String, CodingKey {
            case process = "i", bytes = "w"
        }
    }

    package var version = 1
    package let start: Date
    package let end: Date
    package let uid: UInt32
    package let processes: [Process]
    package let directories: [Directory]

    package init(start: Date, end: Date, uid: UInt32, processes: [Process], directories: [Directory]) {
        self.start = start
        self.end = end
        self.uid = uid
        self.processes = processes
        self.directories = directories
    }

    enum CodingKeys: String, CodingKey {
        case version = "v", start = "s", end = "e", uid = "u", processes = "ps", directories = "ds"
    }
}
