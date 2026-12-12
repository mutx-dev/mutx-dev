import Darwin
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
        date: Date, used: Int64, free: Int64, measured: Int64, explained: Int64, areas: [Area],
        unreadable: [String]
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
    /// Bytes inside a territory or a storage location count as explained.
    package static func measure(_ context: TidyContext, rules: [any TidyRule]) async throws -> CoverageReport {
        try await measure(context, rules: rules, shared: URL(filePath: "/private/tmp"))
    }

    static func measure(_ context: TidyContext, rules: [any TidyRule], shared: URL) async throws
        -> CoverageReport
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
        // Areas reach four levels under home, down to single checkouts such as ~/Developer/Code/Repos/Y.
        let walk = CoverageWalk(
            roots: [
                (StorageLocation.physical(context.home).path, 4, false),
                (StorageLocation.physical(context.temporary).path, 1, true),
                (StorageLocation.physical(shared).path, 1, true),
            ], known: known, patterns: patterns)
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
                path: area.path, bytes: area.bytes,
                rules: Set(
                    territories.filter { contains($0.path, area.path) || contains(area.path, $0.path) }.map(
                        \.rule)
                ).sorted())
        }
        var unreadable = [String]()
        for path in found.unreadable.sorted() where unreadable.count < 50 {
            if let last = unreadable.last, contains(last, path) { continue }
            unreadable.append(path)
        }
        return CoverageReport(
            date: context.now,
            used: measuredVolume ? (Int64(volume.f_blocks) - Int64(volume.f_bfree)) * block : 0,
            free: measuredVolume ? Int64(volume.f_bavail) * block : 0, measured: found.total.bytes,
            explained: found.total.explained, areas: areas, unreadable: unreadable)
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
    var unreadable: Set<String> = []
    var total = AreaTally()

    /// Splits every area holding at least 1 % of the bytes into its sub-areas, then keeps the largest `limit`.
    func areas(limit: Int) -> [(path: String, bytes: Int64)] {
        var subtree = [String: Int64]()
        var children = [String: Set<String>]()
        for (path, tally) in direct {
            subtree[path, default: 0] += tally.bytes
            var current = path
            while !roots.contains(current) {
                let parent = (current as NSString).deletingLastPathComponent
                guard parent != current else { break }
                children[parent, default: []].insert(current)
                subtree[parent, default: 0] += tally.bytes
                current = parent
            }
        }
        // (path, bytes, splittable): a split area keeps its own files as a remainder that can't split again.
        var areas = roots.map { ($0, subtree[$0] ?? 0, true) }
        while true {
            guard
                let index = areas.indices.filter({ areas[$0].2 && children[areas[$0].0] != nil })
                    .max(by: { areas[$0].1 < areas[$1].1 }),
                areas[index].1 * 100 >= total.bytes
            else { break }
            let (path, _, _) = areas.remove(at: index)
            areas += children[path, default: []].map { ($0, subtree[$0] ?? 0, true) }
            if let own = direct[path]?.bytes, own > 0 { areas.append((path, own, false)) }
        }
        return areas.filter { $0.1 > 0 }.sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }.prefix(limit)
            .map { ($0.0, $0.1) }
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

/// A metadata walk of whole trees: one device, no symlinks, no mount points, no cloud-only folders, hard links once.
private final class CoverageWalk: @unchecked Sendable {
    let roots: [(path: String, areaDepth: Int, ownedOnly: Bool)]
    let known: Set<String>
    let patterns: [String: [String]]
    /// Folders that directly contain an explained path, so other folders skip the lookup.
    let parents: Set<String>
    let pool = WorkPool<CoverageUnit>(workers: Inventory.workers)
    private let lock = NSLock()
    private var result = CoverageResult()
    private var links = Set<DiskKey>()
    private var devices: [dev_t] = []

    init(roots: [(String, Int, Bool)], known: Set<String>, patterns: [String: [String]]) {
        self.roots = roots.map { (path: $0.0, areaDepth: $0.1, ownedOnly: $0.2) }
        self.known = known
        self.patterns = patterns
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
        var local = CoverageResult()
        func tally(_ area: String) -> AreaTally {
            if let found = local.direct[area] { return found }
            let created = AreaTally()
            local.direct[area] = created
            return created
        }
        func list(_ folder: Frame) {
            let filePatterns = patterns[folder.path] ?? []
            let lookUp = parents.contains(folder.path)
            let failure = reader.read(folder.fd) { entry in
                guard let name = entry.name else { return }
                guard entry.error == 0 else {
                    if entry.error == EACCES || entry.error == EPERM {
                        local.unreadable.insert(folder.path + "/" + name)
                    }
                    return
                }
                let info = entry.info
                guard info.st_dev == device, !root.ownedOnly || info.st_uid == owner, !entry.isDataless else {
                    return
                }
                switch entry.type {
                case S_IFDIR:
                    if !entry.isMountPoint && folder.depth < 256 {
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
            if failure == EACCES || failure == EPERM { local.unreadable.insert(folder.path) }
        }
        let start = Frame(
            unit.fd, path: unit.path, depth: unit.depth, area: (unit.area, tally(unit.area)),
            explained: unit.explained)
        list(start)
        var stack = [start]
        while let folder = stack.last, !pool.isStopped {
            guard let (name, expected) = folder.pending.popLast() else {
                stack.removeLast()
                continue
            }
            let path = folder.path + "/" + name
            let fd = openat(folder.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                if errno == EACCES || errno == EPERM { local.unreadable.insert(path) }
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
                        root: unit.root, fd: fd, path: path, depth: depth, area: area, explained: explained))
                continue
            }
            let child = Frame(
                fd, path: path, depth: depth, area: area == folder.area.0 ? folder.area : (area, tally(area)),
                explained: explained)
            list(child)
            stack.append(child)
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
        }
    }
}
