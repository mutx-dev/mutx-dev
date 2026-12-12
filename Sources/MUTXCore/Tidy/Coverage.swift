import Darwin
import Foundation

/// How much of the disk MUTX can explain. Owner: scanner.
package struct CoverageReport: Sendable {
    package struct Area: Sendable, Identifiable, Hashable {
        package let path: String
        package let bytes: Int64
        /// Bytes of this area inside a rule's territory or a storage location.
        package let explained: Int64
        /// Rules whose territory contains this area or lies inside it. A rule listed here may explain none of
        /// its bytes, and storage locations explain bytes without a rule; `explained` says how much is covered.
        package let rules: [String]
        package var id: String { path }
        package init(path: String, bytes: Int64, explained: Int64 = 0, rules: [String]) {
            self.path = path
            self.bytes = bytes
            self.explained = explained
            self.rules = rules
        }
    }
    package let date: Date
    /// Bytes used on the data volume (statfs).
    package let used: Int64
    package let free: Int64
    /// Bytes measured under home, `$TMPDIR` and `/private/tmp`.
    package let measured: Int64
    /// Bytes inside some rule's territory or a storage location.
    package let explained: Int64
    /// Largest areas, explained or not, most bytes first.
    package let areas: [Area]
    /// Folders that could not be read, cut to area depth (four levels below home), shallowest first, so the report never
    /// overstates coverage. Without Full Disk Access this includes the folders MUTX skips because reading them would
    /// ask for permission, such as Desktop, Documents and other apps' containers.
    package let unreadable: [String]
    /// Unreadable folders left out of `unreadable` by its limit of 50.
    package let unreadableOmitted: Int
    /// Whether the walk could read folders that need Full Disk Access.
    package let fullDiskAccess: Bool
    /// False when folders deeper than 256 levels were skipped.
    package let complete: Bool

    package init(
        date: Date, used: Int64, free: Int64, measured: Int64, explained: Int64, areas: [Area],
        unreadable: [String], unreadableOmitted: Int = 0, fullDiskAccess: Bool = true, complete: Bool = true
    ) {
        self.date = date
        self.used = used
        self.free = free
        self.measured = measured
        self.explained = explained
        self.areas = areas
        self.unreadable = unreadable
        self.unreadableOmitted = unreadableOmitted
        self.fullDiskAccess = fullDiskAccess
        self.complete = complete
    }

    package var ratio: Double { measured > 0 ? Double(explained) / Double(measured) : 0 }

    /// Measure home (one filesystem, no symlinks), `$TMPDIR` and `/private/tmp`, then attribute areas to rule territories.
    /// Bytes inside a territory or a storage location count as explained. Without Full Disk Access, folders whose
    /// reading would show a privacy prompt are skipped and listed as unreadable, so a scan never prompts.
    package static func measure(_ context: TidyContext, rules: [any TidyRule]) async throws -> CoverageReport {
        try await measure(
            context, rules: rules, shared: URL(filePath: "/private/tmp"),
            fullDiskAccess: hasFullDiskAccess(home: context.home))
    }

    /// The user's privacy database opens only with Full Disk Access. Checking never shows a prompt.
    package static func hasFullDiskAccess(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let fd = open(
            home.appending(path: "Library/Application Support/com.apple.TCC/TCC.db").path,
            O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    /// Reading these asks for permission (Files and Folders, iCloud, File Provider, App Data) unless the app has
    /// Full Disk Access. Mail, Messages, Safari and the like fail with EPERM without asking and stay in the walk.
    static let promptingFolders = [
        "Desktop", "Documents", "Downloads", "Library/Mobile Documents", "Library/CloudStorage",
        "Library/Containers", "Library/Group Containers",
    ]

    static func measure(_ context: TidyContext, rules: [any TidyRule], shared: URL, fullDiskAccess: Bool)
        async throws -> CoverageReport
    {
        let territories = rules.flatMap { rule in
            rule.territory(in: context).map { (rule: rule.id, path: StorageLocation.physical($0).path) }
        }
        var known = Set(territories.map(\.path))
        var patterns = [String: [String]]()
        // The temporary locations are catch-alls; counting them would explain everything in them by definition.
        for location in StorageLocation.locations(
            for: Set(StorageGroup.allCases).subtracting([.temporary]), home: context.home,
            temporary: context.temporary, shared: shared)
        {
            switch location.root.scope {
            case .recursive: known.insert(location.root.url.path)
            case .shallow(let names): patterns[location.root.url.path, default: []] += names
            }
        }
        let home = StorageLocation.physical(context.home).path
        // Areas reach four levels under home, down to single checkouts such as ~/Developer/Code/Repos/Y.
        let walk = CoverageWalk(
            roots: [
                (home, 4, false),
                (StorageLocation.physical(context.temporary).path, 1, true),
                (StorageLocation.physical(shared).path, 1, true),
            ], known: known, patterns: patterns,
            skipped: fullDiskAccess ? [] : Set(promptingFolders.map { home + "/" + $0 }))
        let found = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Thread { continuation.resume(with: Result { try walk.run() }) }.start()
            }
        } onCancel: {
            walk.pool.stop()
        }
        var volume = statfs()
        let measuredVolume = statfs(context.home.path, &volume) == 0
        let block = Int64(volume.f_bsize)
        let areas = found.areas(limit: 60).map { area in
            Area(
                path: area.path, bytes: area.bytes, explained: area.explained,
                rules: Set(
                    territories.filter { contains($0.path, area.path) || contains(area.path, $0.path) }.map(
                        \.rule)
                ).sorted())
        }
        // Shallowest first, so a denied ~/Library/Mail outranks one more container; nested paths fold into a kept ancestor.
        var kept = Set<String>()
        var unreadable = [String]()
        let depth = { (path: String) in path.utf8.count { $0 == 47 } }
        for path in found.unreadable.sorted(by: { (depth($0), $0) < (depth($1), $1) }) {
            var ancestor = path
            var covered = false
            while !covered, ancestor.count > 1 {
                covered = kept.contains(ancestor)
                ancestor = (ancestor as NSString).deletingLastPathComponent
            }
            guard !covered else { continue }
            kept.insert(path)
            unreadable.append(path)
        }
        return CoverageReport(
            date: context.now,
            used: measuredVolume ? (Int64(volume.f_blocks) - Int64(volume.f_bfree)) * block : 0,
            free: measuredVolume ? Int64(volume.f_bavail) * block : 0, measured: found.total.bytes,
            explained: found.total.explained, areas: areas, unreadable: Array(unreadable.prefix(50)),
            unreadableOmitted: max(0, unreadable.count - 50), fullDiskAccess: fullDiskAccess,
            complete: !found.deep)
    }

    /// Component-bounded: `/a/b` contains `/a/b` and `/a/b/c`, not `/a/bc`.
    static func contains(_ outer: String, _ inner: String) -> Bool {
        inner == outer || inner.hasPrefix(outer.hasSuffix("/") ? outer : outer + "/")
    }
}

private final class AreaTally {
    var bytes: Int64 = 0
    var explained: Int64 = 0

    func add(_ other: AreaTally) {
        bytes += other.bytes
        explained += other.explained
    }
}

/// Totals by area: every folder at most `depth` levels below its root, holding the bytes of its subtree
/// that no deeper area claims.
private struct CoverageResult {
    var direct: [String: AreaTally] = [:]
    var roots: [String] = []
    /// Denied folders, each cut to its root's area depth.
    var unreadable: Set<String> = []
    var total = AreaTally()
    /// Some folder was deeper than the walk follows.
    var deep = false

    /// Splits every area holding at least 1 % of the bytes into its sub-areas, then keeps the largest `limit`.
    func areas(limit: Int) -> [(path: String, bytes: Int64, explained: Int64)] {
        var subtree = [String: AreaTally]()
        var children = [String: Set<String>]()
        func add(_ tally: AreaTally, to path: String) {
            if let found = subtree[path] {
                found.add(tally)
            } else {
                let created = AreaTally()
                created.add(tally)
                subtree[path] = created
            }
        }
        for (path, tally) in direct {
            add(tally, to: path)
            var current = path
            while !roots.contains(current) {
                let parent = (current as NSString).deletingLastPathComponent
                guard parent != current else { break }
                children[parent, default: []].insert(current)
                add(tally, to: parent)
                current = parent
            }
        }
        // A split area keeps its own files as a remainder that can't split again.
        var areas = roots.map { (path: $0, tally: subtree[$0] ?? AreaTally(), splittable: true) }
        while true {
            guard
                let index = areas.indices.filter({ areas[$0].splittable && children[areas[$0].path] != nil })
                    .max(by: { areas[$0].tally.bytes < areas[$1].tally.bytes }),
                areas[index].tally.bytes * 100 >= total.bytes
            else { break }
            let path = areas.remove(at: index).path
            areas += children[path, default: []].map { ($0, subtree[$0] ?? AreaTally(), true) }
            if let own = direct[path], own.bytes > 0 { areas.append((path, own, false)) }
        }
        return areas.filter { $0.tally.bytes > 0 }
            .sorted { $0.tally.bytes == $1.tally.bytes ? $0.path < $1.path : $0.tally.bytes > $1.tally.bytes }
            .prefix(limit).map { ($0.path, $0.tally.bytes, $0.tally.explained) }
    }
}

private struct CoverageUnit {
    let root: Int
    let fd: Int32
    let path: String
    let depth: Int
    let area: String
    let explained: Bool
}

private struct Stopped: Error {}

/// A metadata walk of whole trees: one device, no symlinks, no mount points, no cloud-only folders, hard links once.
private final class CoverageWalk: @unchecked Sendable {
    let roots: [(path: String, areaDepth: Int, ownedOnly: Bool)]
    let known: Set<String>
    let patterns: [String: [String]]
    /// Folders that directly contain an explained path, so other folders skip the lookup.
    let parents: Set<String>
    /// Folders never opened, reported as unreadable instead.
    let skipped: Set<String>
    let pool = WorkPool<CoverageUnit>(workers: Inventory.workers)
    private let lock = NSLock()
    private var result = CoverageResult()
    private var links = Set<DiskKey>()
    private var devices: [dev_t] = []

    init(roots: [(String, Int, Bool)], known: Set<String>, patterns: [String: [String]], skipped: Set<String>) {
        self.roots = roots.map { (path: $0.0, areaDepth: $0.1, ownedOnly: $0.2) }
        self.known = known
        self.patterns = patterns
        self.skipped = skipped
        parents = Set(known.map { ($0 as NSString).deletingLastPathComponent })
    }

    func run() throws -> CoverageResult {
        _ = descriptorsReady
        var seen = Set<DiskKey>()
        for (index, root) in roots.enumerated() {
            let fd: Int32
            let key: DiskKey
            do {
                (fd, key) = try openRoot(URL(filePath: root.path, directoryHint: .isDirectory))
            } catch {
                if [.EACCES, .EPERM].contains((error as? POSIXError)?.code) {
                    result.unreadable.insert(root.path)
                }
                devices.append(0)
                continue
            }
            devices.append(key.device)
            guard seen.insert(key).inserted else {
                close(fd)
                continue
            }
            result.roots.append(root.path)
            pool.add(
                CoverageUnit(
                    root: index, fd: fd, path: root.path, depth: 0, area: root.path,
                    explained: known.contains(root.path)))
        }
        defer {
            for unit in pool.drain() { close(unit.fd) }
        }
        try pool.run(
            { unit in self.walk(unit) }, tick: { if self.pool.isStopped { throw CancellationError() } })
        if pool.isStopped { throw CancellationError() }
        return lock.withLock { result }
    }

    /// Admits each hard-linked inode once across all workers.
    private func first(_ key: DiskKey) -> Bool {
        lock.withLock { links.insert(key).inserted }
    }

    /// One open directory per level; subfolders open one at a time.
    private final class Frame {
        let fd: Int32
        let path: String
        let depth: Int
        let area: (String, AreaTally)
        let explained: Bool
        var pending: [(String, DiskKey)] = []

        init(_ fd: Int32, path: String, depth: Int, area: (String, AreaTally), explained: Bool) {
            self.fd = fd
            self.path = path
            self.depth = depth
            self.area = area
            self.explained = explained
        }

        deinit { close(fd) }
    }

    private func walk(_ unit: CoverageUnit) {
        let reader = DirectoryReader()
        let root = roots[unit.root]
        let device = devices[unit.root]
        let owner = geteuid()
        let rootDepth = root.path.utf8.count { $0 == 47 }
        var local = CoverageResult()
        var visited = 0
        func tally(_ area: String) -> AreaTally {
            if let found = local.direct[area] { return found }
            let created = AreaTally()
            local.direct[area] = created
            return created
        }
        /// Records a denied folder as its ancestor at area depth, so one checkout or container stands for its insides.
        func denied(_ path: String) {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            local.unreadable.insert(parts.prefix(rootDepth + 1 + root.areaDepth).joined(separator: "/"))
        }
        func list(_ folder: Frame) throws {
            let filePatterns = patterns[folder.path] ?? []
            let lookUp = parents.contains(folder.path)
            let failure = try reader.read(folder.fd) { entry in
                visited += 1
                if visited & 4_095 == 0 && pool.isStopped { throw Stopped() }
                guard let name = entry.name else { return }
                guard entry.error == 0 else {
                    if entry.error == EACCES || entry.error == EPERM { denied(folder.path + "/" + name) }
                    return
                }
                let info = entry.info
                guard info.st_dev == device, !root.ownedOnly || info.st_uid == owner, !entry.isDataless else {
                    return
                }
                switch entry.type {
                case S_IFDIR:
                    guard !entry.isMountPoint else { return }
                    if folder.depth >= 256 {
                        local.deep = true
                    } else {
                        folder.pending.append((name, DiskKey(info)))
                    }
                case S_IFREG:
                    if info.st_nlink > 1 && !first(DiskKey(info)) { return }
                    let bytes = Int64(info.st_blocks) * 512
                    folder.area.1.bytes += bytes
                    if folder.explained || filePatterns.contains(where: { fnmatch($0, name, 0) == 0 })
                        || (lookUp && known.contains(folder.path + "/" + name))
                    {
                        folder.area.1.explained += bytes
                    }
                default:
                    return
                }
            }
            if failure == EACCES || failure == EPERM { denied(folder.path) }
        }
        let start = Frame(
            unit.fd, path: unit.path, depth: unit.depth, area: (unit.area, tally(unit.area)),
            explained: unit.explained)
        var stack = [start]
        do {
            try list(start)
            while let folder = stack.last, !pool.isStopped {
                guard let (name, expected) = folder.pending.popLast() else {
                    stack.removeLast()
                    continue
                }
                let path = folder.path + "/" + name
                if skipped.contains(path) {
                    local.unreadable.insert(path)
                    continue
                }
                let fd = openat(folder.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else {
                    if errno == EACCES || errno == EPERM { denied(path) }
                    continue
                }
                var opened = stat()
                guard fstat(fd, &opened) == 0, DiskKey(opened) == expected else {
                    close(fd)
                    continue
                }
                let depth = folder.depth + 1
                let area = depth <= root.areaDepth ? path : folder.area.0
                let explained = folder.explained || (parents.contains(folder.path) && known.contains(path))
                if pool.wantsWork {
                    pool.add(
                        CoverageUnit(
                            root: unit.root, fd: fd, path: path, depth: depth, area: area, explained: explained)
                    )
                    continue
                }
                let child = Frame(
                    fd, path: path, depth: depth,
                    area: area == folder.area.0 ? folder.area : (area, tally(area)), explained: explained)
                stack.append(child)
                try list(child)
            }
        } catch {
            // Stopped: the walk was cancelled and its result is discarded.
        }
        lock.withLock {
            for (path, found) in local.direct {
                if let existing = result.direct[path] {
                    existing.add(found)
                } else {
                    result.direct[path] = found
                }
                result.total.add(found)
            }
            result.unreadable.formUnion(local.unreadable)
            result.deep = result.deep || local.deep
        }
    }
}
