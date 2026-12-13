import Darwin
import Foundation

/// Space on the data volume as macOS reports it, read in one moment. Owner: scanner.
package struct VolumeSpace: Codable, Sendable, Hashable {
    /// Bytes available right now (statfs `f_bavail`).
    package var free: Int64
    /// Bytes used in the volume's APFS container, all volumes together (statfs `f_blocks - f_bfree`), what Finder
    /// and `df` call used.
    package var used: Int64
    /// Bytes macOS would free on demand for important use, such as caches it manages and local snapshots:
    /// available capacity for important usage minus available capacity. Nil when macOS doesn't say.
    package var purgeable: Int64?

    package init(free: Int64, used: Int64, purgeable: Int64?) {
        self.free = free
        self.used = used
        self.purgeable = purgeable
    }

    package static func current(at url: URL) -> VolumeSpace? {
        var volume = statfs()
        guard statfs(url.path, &volume) == 0 else { return nil }
        let block = Int64(volume.f_bsize)
        let free = Int64(volume.f_bavail) * block
        // A new URL each time: resource values are cached per URL instance.
        let important =
            (try? URL(filePath: url.path).resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey
            ]))?.volumeAvailableCapacityForImportantUsage
        return VolumeSpace(
            free: free, used: (Int64(volume.f_blocks) - Int64(volume.f_bfree)) * block,
            purgeable: important.map { max(0, $0 - free) })
    }
}

/// Sizes of places only root can read, such as `/private/var/db`, Spotlight's store or other users' folders, as a
/// privileged helper measured them. MUTX itself never runs as root; a report accepts these only for places its own
/// walk couldn't open, so nothing is counted twice.
package struct PrivilegedSizes: Codable, Sendable, Equatable {
    package struct Area: Codable, Sendable, Equatable {
        /// Absolute physical path.
        package var path: String
        /// Allocated bytes, hard links once.
        package var bytes: Int64

        package init(path: String, bytes: Int64) {
            self.path = path
            self.bytes = bytes
        }
    }

    package var date: Date
    package var areas: [Area]
    /// Bytes only local snapshots of the data volume hold, which deleting them would free. Nil when unknown.
    package var snapshots: Int64?

    package init(date: Date, areas: [Area], snapshots: Int64? = nil) {
        self.date = date
        self.areas = areas
        self.snapshots = snapshots
    }

    package var bytes: Int64 { areas.reduce(0) { $0 &+ $1.bytes } }
}

/// A privileged helper that measures folders MUTX can't open. The coverage report passes the folders its walk
/// couldn't read and uses what comes back.
package protocol PrivilegedSizing: Sendable {
    /// Sizes of `paths`, or nil when no helper is installed or it refuses.
    func sizes(of paths: [String]) async -> PrivilegedSizes?
}

/// The APFS container that holds the data volume, from `diskutil apfs list -plist`, which needs no privileges.
package struct APFSUsage: Sendable, Equatable {
    package struct Volume: Sendable, Equatable {
        package let name: String
        /// APFS roles such as System, Data, Preboot, Recovery, VM or Update; empty for a plain volume.
        package let roles: [String]
        package let device: String
        /// Bytes the volume uses in its container.
        package let used: Int64

        package init(name: String, roles: [String], device: String, used: Int64) {
            self.name = name
            self.roles = roles
            self.device = device
            self.used = used
        }
    }

    /// The container's device, such as `disk3`.
    package let container: String
    package let capacity: Int64
    package let free: Int64
    /// Every volume of the container, the data volume included.
    package let volumes: [Volume]
    /// Device of the volume MUTX measures.
    package let data: String
    /// Volumes in other containers, such as mounted simulator runtimes, whose image files live on the data volume.
    package let others: [Volume]
    /// Names of the data volume's local snapshots.
    package var snapshots: [String] = []

    package init(
        container: String, capacity: Int64, free: Int64, volumes: [Volume], data: String, others: [Volume],
        snapshots: [String] = []
    ) {
        self.container = container
        self.capacity = capacity
        self.free = free
        self.volumes = volumes
        self.data = data
        self.others = others
        self.snapshots = snapshots
    }

    package var used: Int64 { capacity - free }
    package var dataVolume: Volume? { volumes.first { $0.device == data } }

    /// The container of `data` in a `diskutil apfs list -plist` listing.
    static func parse(_ plist: Data, data: String) -> APFSUsage? {
        guard
            let root = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
            let containers = root["Containers"] as? [[String: Any]]
        else { return nil }
        func volumes(_ container: [String: Any]) -> [Volume] {
            ((container["Volumes"] as? [[String: Any]]) ?? []).compactMap { volume in
                guard let device = volume["DeviceIdentifier"] as? String else { return nil }
                return Volume(
                    name: volume["Name"] as? String ?? device, roles: volume["Roles"] as? [String] ?? [],
                    device: device, used: (volume["CapacityInUse"] as? NSNumber)?.int64Value ?? 0)
            }
        }
        guard
            let home = containers.first(where: { volumes($0).contains { $0.device == data } }),
            let reference = home["ContainerReference"] as? String,
            let capacity = (home["CapacityCeiling"] as? NSNumber)?.int64Value,
            let free = (home["CapacityFree"] as? NSNumber)?.int64Value
        else { return nil }
        return APFSUsage(
            container: reference, capacity: capacity, free: free, volumes: volumes(home), data: data,
            others: containers.filter { ($0["ContainerReference"] as? String) != reference }.flatMap(volumes))
    }

    /// Snapshot names in a `diskutil apfs listSnapshots -plist` listing.
    static func snapshots(_ plist: Data) -> [String] {
        guard
            let root = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
            let snapshots = root["Snapshots"] as? [[String: Any]]
        else { return [] }
        return snapshots.compactMap { $0["SnapshotName"] as? String }
    }

    /// The container holding the volume `url` is on. Nil when diskutil fails or isn't APFS.
    static func current(for url: URL) async -> APFSUsage? {
        var volume = statfs()
        guard statfs(url.path, &volume) == 0 else { return nil }
        let source = withUnsafeBytes(of: volume.f_mntfromname) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        let device = source.hasPrefix("/dev/") ? String(source.dropFirst(5)) : source
        let environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
        guard
            let listing = try? await Command.run(
                "/usr/sbin/diskutil", ["apfs", "list", "-plist"], in: URL(filePath: "/"),
                environment: environment,
                timeout: 30),
            listing.status == 0, var usage = parse(listing.out, data: device)
        else { return nil }
        if let snapshots = try? await Command.run(
            "/usr/sbin/diskutil", ["apfs", "listSnapshots", device, "-plist"], in: URL(filePath: "/"),
            environment: environment, timeout: 30), snapshots.status == 0
        {
            usage.snapshots = Self.snapshots(snapshots.out)
        }
        return usage
    }
}

/// How what MUTX measured adds up to the space macOS reports as used in the data volume's container. Every line is
/// a separate amount and together they make the container's used bytes as diskutil reports them; `used`, read from
/// statfs a moment apart, checks that total.
package struct Reconciliation: Sendable {
    package enum Source: String, Sendable {
        /// Measured by MUTX's own walk.
        case measured
        /// Reported by macOS.
        case macOS
        /// Measured by a privileged helper.
        case helper
        /// What macOS reports less everything measured.
        case remainder

        package var label: String {
            switch self {
            case .measured: "measured"
            case .macOS: "reported by macOS"
            case .helper: "privileged helper"
            case .remainder: "remainder"
            }
        }
    }

    package struct Line: Sendable, Identifiable, Hashable {
        package let id: String
        package let title: String
        package let bytes: Int64
        package let source: Source
        /// What the line is.
        package let detail: String
    }

    /// The walk's categories.
    package struct Measured: Sendable {
        package var explained: Int64
        package var project: Int64
        package var personal: Int64
        package var system: Int64
        package var unexplained: Int64

        package init(explained: Int64, project: Int64, personal: Int64, system: Int64, unexplained: Int64) {
            self.explained = explained
            self.project = project
            self.personal = personal
            self.system = system
            self.unexplained = unexplained
        }

        var total: Int64 { explained + project + personal + system + unexplained }
    }

    package let lines: [Line]
    /// The container's used bytes from statfs, what Finder and `df` show.
    package let used: Int64
    /// How far the total may differ from `used` and still balance: the change in free space while measuring, at
    /// least 0.1 % of `used`. The disk keeps changing while it is measured.
    package let tolerance: Int64
    /// Free space that changed while the walk ran, which the remainder can't tell apart from what it explains.
    package let drift: Int64
    package let container: String
    /// Bytes the data volume uses, per diskutil.
    package let dataVolume: Int64
    /// Bytes macOS could purge on demand. They are already inside the lines above, mostly in files and snapshots.
    package let purgeable: Int64?
    /// Names of the data volume's local snapshots.
    package let snapshots: [String]
    /// Volumes outside this container, such as mounted simulator runtimes. Their images are files on the data
    /// volume and are counted there, so these aren't part of the total.
    package let others: [APFSUsage.Volume]

    package var total: Int64 { lines.reduce(0) { $0 &+ $1.bytes } }
    package var difference: Int64 { used - total }
    package var balanced: Bool { abs(difference) <= tolerance }
    /// Data volume bytes nothing measured: unreadable folders, snapshots and metadata, less what clones share.
    /// Negative when clones made the measured files add up to more than the volume holds.
    package var remainder: Int64 { lines.first { $0.source == .remainder }?.bytes ?? 0 }

    package init(
        usage: APFSUsage, used: Int64, purgeable: Int64?, drift: Int64, measured: Measured,
        privileged: PrivilegedSizes?, unreadable: Int
    ) {
        self.used = used
        self.drift = drift
        tolerance = max(drift, used / 1000)
        container = usage.container
        self.purgeable = purgeable
        snapshots = usage.snapshots
        others = usage.others
        let data = usage.dataVolume?.used ?? 0
        dataVolume = data
        var lines = [
            Line(
                id: "explained", title: "Explained by rules", bytes: measured.explained, source: .measured,
                detail: "Inside a rule’s territory or a storage location MUTX tracks."),
            Line(
                id: "project", title: "Known project work", bytes: measured.project, source: .measured,
                detail: "In Git checkouts and repositories that no rule explains."),
            Line(
                id: "personal", title: "Your files", bytes: measured.personal, source: .measured,
                detail:
                    "Desktop, Documents, Downloads, Movies, Music, Pictures, Public, iCloud Drive and cloud storage, "
                    + "media libraries and archive folders, recognised by place and folder type. Contents are never read."
            ),
            Line(
                id: "system", title: "Apps and system data", bytes: measured.system, source: .measured,
                detail:
                    "Applications, /Library, ~/Library, Homebrew, /private and the rest of the volume outside home, "
                    + "and other users’ files in shared temporary folders."),
            Line(
                id: "unexplained", title: "Unexplained", bytes: measured.unexplained, source: .measured,
                detail: "Measured, but nothing above accounts for it. The largest folders are listed."),
        ]
        var accounted = measured.total
        if let privileged {
            lines.append(
                Line(
                    id: "privileged", title: "Root-only folders", bytes: privileged.bytes, source: .helper,
                    detail: "Folders only root can read, measured by MUTX’s privileged helper."))
            accounted += privileged.bytes
            if let snapshots = privileged.snapshots {
                lines.append(
                    Line(
                        id: "snapshots", title: "Local snapshots", bytes: snapshots, source: .helper,
                        detail: "Bytes only the data volume’s local snapshots hold."))
                accounted += snapshots
            }
        }
        let left = data - accounted
        let snapshotNote =
            usage.snapshots.isEmpty
            ? "" : " \(usage.snapshots.count) local \(usage.snapshots.count == 1 ? "snapshot" : "snapshots"),"
        lines.append(
            left >= 0
                ? Line(
                    id: "unattributed", title: "Not measured", bytes: left, source: .remainder,
                    detail:
                        "Data volume space MUTX couldn’t attribute: \(unreadable) unreadable "
                        + "\(unreadable == 1 ? "folder" : "folders") (listed),\(snapshotNote) file system metadata "
                        + "and changes while measuring, less what clones share.")
                : Line(
                    id: "clones", title: "Shared by clones", bytes: left, source: .remainder,
                    detail:
                        "The measured files add up to more than the data volume uses: APFS clones share blocks, "
                        + "and each copy was counted in full. Changes while measuring also land here."))
        for volume in usage.volumes where volume.device != usage.data {
            let role = volume.roles.first ?? ""
            lines.append(
                Line(
                    id: "volume." + volume.device,
                    title: role.isEmpty ? volume.name : "\(volume.name) (\(role))",
                    bytes: volume.used, source: .macOS, detail: Self.describe(role: role)))
        }
        lines.append(
            Line(
                id: "container", title: "Container metadata",
                bytes: usage.used - usage.volumes.reduce(0) { $0 + $1.used }, source: .macOS,
                detail: "APFS’s own structures, outside every volume."))
        self.lines = lines
    }

    private static func describe(role: String) -> String {
        switch role {
        case "System": "The sealed, read-only macOS system."
        case "Preboot": "Boot files for each installed macOS version."
        case "Recovery": "macOS Recovery."
        case "VM": "Swap files for memory that doesn’t fit in RAM."
        case "Update": "Staged software updates."
        default: "Another volume in the same container."
        }
    }
}
