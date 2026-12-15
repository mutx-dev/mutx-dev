import Darwin
import Foundation
import os

/// A record not yet in the index: in a part by position, or already in the index.
struct IndexRef {
    /// -1 for a record of the index itself.
    let part: Int32
    let index: Int32

    static func global(_ index: Int32) -> Self { Self(part: -1, index: index) }
}

/// Records one unit of walking found, merged into the index afterwards.
final class IndexPart {
    var records: [DiskIndex.Record] = []
    var parents: [IndexRef] = []
    var names: [UInt8] = []
    var links: [DiskIndex.Link] = []
    var hours: [DiskIndex.Hour] = []
    /// When set, the part's first record is a new reading of this index record rather than a new folder.
    var base: Int32?

    func add(name: String, parent: IndexRef, inode: UInt64, flags: UInt32, error: Int32 = 0) -> Int32 {
        var record = DiskIndex.Record()
        record.inode = inode
        record.flags = flags
        record.error = UInt16(clamping: error)
        record.nameStart = UInt32(names.count)
        names += name.utf8
        record.nameLength = UInt16(clamping: names.count - Int(record.nameStart))
        record.linkStart = UInt32(links.count)
        record.hourStart = UInt32(hours.count)
        records.append(record)
        parents.append(parent)
        return Int32(records.count - 1)
    }
}

/// What the walk of one root needs to decide about each entry.
struct IndexRoot {
    let path: String
    let device: dev_t
    let ownedOnly: Bool
}

/// Reads one folder's direct entries into a part. One per thread.
final class IndexLister {
    let reader = DirectoryReader()
    let scope: DiskIndexScope
    let owner = geteuid()
    /// Other roots are walked on their own, never as part of one containing them.
    let rootKeys: Set<DiskKey>

    init(scope: DiskIndexScope, rootKeys: Set<DiskKey>) {
        self.scope = scope
        self.rootKeys = rootKeys
    }

    /// Fills record `local` of `part` from the open folder `fd` and adds records, below `reference`, for entries
    /// that won't be opened. Returns the subfolders to open. `stop` is checked every few thousand entries and ends the
    /// listing by throwing.
    func list(
        _ fd: Int32, path: String, depth: Int, root: IndexRoot, into part: IndexPart, record local: Int32,
        as reference: IndexRef, stop: () -> Bool
    ) throws -> [(name: String, info: stat)] {
        typealias Flag = DiskIndex.Flag
        var record = part.records[Int(local)]
        record.linkStart = UInt32(part.links.count)
        record.hourStart = UInt32(part.hours.count)
        var pending: [(name: String, info: stat)] = []
        var specials = [(String, UInt64, UInt32, Int32)]()
        var hours = [(Int64, Int64)]()
        var manyHours = [Int64: Int64]()
        var visited = 0
        var environment = PythonEnvironment.Layout(path: path)
        let failure = try reader.read(fd) { entry in
            visited += 1
            if visited & 4_095 == 0 && stop() { throw CancellationError() }
            if environment?.include(entry, on: root.device) == false {
                record.flags |= Flag.keep
                environment = nil
            }
            guard let name = entry.name else {
                record.flags |= Flag.unnamed
                return
            }
            record.entries += 1
            guard entry.error == 0 else {
                specials.append((name, 0, Flag.failedEntry, entry.error))
                return
            }
            let type = entry.type
            switch name {
            case ".git":
                record.flags |= Flag.git
                if type == S_IFDIR || type == S_IFREG { record.flags |= Flag.markerGit }
            case "HEAD" where type == S_IFREG: record.flags |= Flag.markerHead
            case "objects" where type == S_IFDIR: record.flags |= Flag.markerObjects
            case "refs" where type == S_IFDIR: record.flags |= Flag.markerRefs
            default: break
            }
            if TidyPolicy.keeps(name) || (type == S_IFREG && entry.isDataless) { record.flags |= Flag.keep }
            let info = entry.info
            let identity = PathIdentity(info)
            record.newest = max(record.newest, identity.modified, identity.changed)
            guard info.st_dev == root.device else { return }
            let owned = info.st_uid == owner
            switch type {
            case S_IFDIR:
                guard !entry.isMountPoint else { return }
                let flags = owned ? Flag.owned : 0
                if entry.isDataless {
                    specials.append((name, info.st_ino, flags | Flag.dataless, 0))
                } else if root.ownedOnly && !owned {
                    specials.append((name, info.st_ino, flags | Flag.unwalked, 0))
                } else if depth >= DiskIndex.depthLimit {
                    specials.append((name, info.st_ino, flags | Flag.deep, 0))
                } else if rootKeys.contains(DiskKey(info)) {
                    return
                } else if scope.skipped.contains(path + "/" + name)
                    || scope.skippedExtensions.contains(where: name.hasSuffix)
                    || (!scope.fullDiskAccess && AppData.belongsToOtherApp(path + "/" + name))
                {
                    specials.append((name, info.st_ino, flags | Flag.skipped, 0))
                } else {
                    pending.append((name, info))
                }
            case S_IFREG:
                let bytes = Int64(info.st_blocks) * 512
                if info.st_nlink > 1 {
                    part.links.append(
                        DiskIndex.Link(
                            inode: info.st_ino, bytes: bytes, modified: identity.modified, owned: owned ? 1 : 0)
                    )
                    record.linkCount += 1
                } else if owned {
                    record.ownedBytes &+= bytes
                    record.ownedFiles += 1
                    record.modified = max(record.modified, identity.modified)
                    let hour = Int64((Double(info.st_mtimespec.tv_sec) / 3600).rounded(.down))
                    if hours.last?.0 == hour {
                        hours[hours.count - 1].1 &+= bytes
                    } else if !manyHours.isEmpty {
                        manyHours[hour, default: 0] &+= bytes
                    } else if let slot = hours.firstIndex(where: { $0.0 == hour }) {
                        hours[slot].1 &+= bytes
                    } else if hours.count < 32 {
                        hours.append((hour, bytes))
                    } else {
                        // Files from many hours: a table instead of a growing linear search.
                        for (known, total) in hours { manyHours[known, default: 0] &+= total }
                        manyHours[hour, default: 0] &+= bytes
                        hours = []
                    }
                } else {
                    record.foreignBytes &+= bytes
                    record.foreignFiles += 1
                }
            default:
                return
            }
        }
        if environment?.complete == false { record.flags |= Flag.keep }
        if failure != 0 && failure != ENOENT {
            record.flags |= Flag.unreadable
            record.error = UInt16(clamping: failure)
        }
        for (hour, bytes) in hours { part.hours.append(DiskIndex.Hour(hour: hour, bytes: bytes)) }
        for (hour, bytes) in manyHours.sorted(by: { $0.key < $1.key }) {
            part.hours.append(DiskIndex.Hour(hour: hour, bytes: bytes))
        }
        record.hourCount = UInt32(part.hours.count) - record.hourStart
        part.records[Int(local)] = record
        for (name, inode, flags, error) in specials {
            _ = part.add(name: name, parent: reference, inode: inode, flags: flags, error: error)
        }
        return pending
    }
}

/// The parallel walk that builds the index and re-reads what changed: one device per root, no symbolic links,
/// mount points or cloud-only folders. Each directory is listed with getattrlistbulk on the caller's quality of
/// service, which `DiskIndex.open` sets to utility.
/// Opens a folder that macOS may hold for a permission request. Media & Apple Music, Photos and other apps' data
/// are guarded by the system, which keeps open() waiting until the person answers, and a process with no window,
/// such as the resident indexer, never gets an answer. The open runs on another thread with a deadline, so a held
/// folder is recorded as needing permission and the walk carries on. Only the first levels of a root are guarded:
/// that is where those folders live, and an extra thread per open costs microseconds.
enum GuardedOpen {
    static let depth = 3
    static let limit: DispatchTimeInterval = .seconds(2)

    private final class Outcome: @unchecked Sendable {
        let lock = NSLock()
        var result: (fd: Int32, error: Int32)?
        var abandoned = false
    }

    /// The descriptor and errno, or nil when the open was still waiting at the deadline. A descriptor that
    /// arrives after the deadline is closed. The deadline counts from when the open starts, so a busy Mac that is
    /// slow to schedule the thread doesn't read as a held folder. Its own thread rather than a shared queue,
    /// because a queue's threads can all be busy.
    static func open(_ path: String, flags: Int32, limit: DispatchTimeInterval = limit) -> (
        fd: Int32, error: Int32
    )? {
        let outcome = Outcome()
        let started = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            setiopolicy_np(
                IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD,
                IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            started.signal()
            let fd = Darwin.open(path, flags)
            let code = errno
            let late = outcome.lock.withLock {
                outcome.result = (fd, code)
                return outcome.abandoned
            }
            if late && fd >= 0 { close(fd) }
            done.signal()
        }
        thread.qualityOfService = Thread.current.qualityOfService
        thread.stackSize = 64 * 1024
        thread.start()
        started.wait()
        _ = done.wait(timeout: .now() + limit)
        return outcome.lock.withLock {
            if outcome.result == nil { outcome.abandoned = true }
            return outcome.result
        }
    }
}

final class IndexWalk: @unchecked Sendable {
    struct Unit {
        let root: Int
        /// Already open, or -1 to open `path`.
        let fd: Int32
        let path: String
        let name: String
        let depth: Int
        let parent: IndexRef
        /// The folder the parent listed; anything else found at `path` is left out.
        let expected: DiskKey?
        /// Whether the parent's listing showed it as the person's, for a record of a folder that won't open.
        var owned = true
    }

    let scope: DiskIndexScope
    let roots: [IndexRoot]
    let rootKeys: Set<DiskKey>
    let pool = WorkPool<Unit>(workers: Inventory.workers)
    private let lock = NSLock()
    private var parts: [IndexPart?] = []
    private let stopped: @Sendable () -> Bool

    init(
        scope: DiskIndexScope, roots: [IndexRoot], rootKeys: Set<DiskKey>,
        stopped: @escaping @Sendable () -> Bool
    ) {
        self.scope = scope
        self.roots = roots
        self.rootKeys = rootKeys
        self.stopped = stopped
    }

    /// Walks every unit and everything below it. Part references in units' parents count from `firstPart`.
    func run(_ units: [Unit]) throws -> [IndexPart] {
        _ = descriptorsReady
        for unit in units { pool.add(unit) }
        defer {
            for unit in pool.drain() where unit.fd >= 0 { close(unit.fd) }
        }
        try pool.run({ unit in self.walk(unit) }, tick: { if self.stopped() { throw CancellationError() } })
        if pool.isStopped || stopped() { throw CancellationError() }
        return lock.withLock { parts.compactMap { $0 } }
    }

    /// Opens a folder, through `GuardedOpen` in a root's first levels. A held open reads as EAGAIN: the folder is
    /// recorded as unreadable and the walk goes on.
    static func open(_ path: String, depth: Int, flags: Int32) -> (fd: Int32, error: Int32) {
        guard depth <= GuardedOpen.depth else {
            let fd = Darwin.open(path, flags)
            return (fd, errno)
        }
        return GuardedOpen.open(path, flags: flags) ?? (-1, EAGAIN)
    }

    private func register() -> Int32 {
        lock.withLock {
            parts.append(nil)
            return Int32(parts.count - 1)
        }
    }

    private final class Frame {
        let fd: Int32
        let path: String
        let depth: Int
        let record: Int32
        var pending: [(name: String, info: stat)] = []

        init(_ fd: Int32, path: String, depth: Int, record: Int32) {
            self.fd = fd
            self.path = path
            self.depth = depth
            self.record = record
        }

        deinit { close(fd) }
    }

    private func walk(_ unit: Unit) {
        typealias Flag = DiskIndex.Flag
        let id = register()
        let part = IndexPart()
        defer { lock.withLock { parts[Int(id)] = part } }
        let root = roots[unit.root]
        let lister = IndexLister(scope: scope, rootKeys: rootKeys)
        let owner = geteuid()
        var fd = unit.fd
        if fd < 0 {
            let opened: Int32
            if unit.depth == 0 {
                do {
                    opened = try openRoot(
                        URL(filePath: unit.path, directoryHint: .isDirectory), anyOwner: !root.ownedOnly
                    ).0
                } catch {
                    let code = (error as? POSIXError)?.code.rawValue ?? EIO
                    if code != ENOENT {
                        _ = part.add(
                            name: unit.name, parent: unit.parent, inode: 0,
                            flags: Flag.unreadable | Flag.refused, error: code)
                    }
                    return
                }
            } else {
                let (descriptor, code) = Self.open(
                    unit.path, depth: unit.depth, flags: O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                opened = descriptor
                guard opened >= 0 else {
                    if code != ENOENT && code != ENOTDIR {
                        _ = part.add(
                            name: unit.name, parent: unit.parent, inode: unit.expected?.inode ?? 0,
                            flags: Flag.unreadable | Flag.refused | (unit.owned ? Flag.owned : 0), error: code)
                    }
                    return
                }
            }
            fd = opened
        }
        var info = stat()
        guard fstat(fd, &info) == 0, unit.expected.map({ $0 == DiskKey(info) }) ?? true,
            info.st_dev == root.device
        else {
            close(fd)
            return
        }
        let owned = info.st_uid == owner
        if unit.depth > 0 && root.ownedOnly && !owned {
            close(fd)
            _ = part.add(name: unit.name, parent: unit.parent, inode: info.st_ino, flags: Flag.unwalked)
            return
        }
        let first = part.add(
            name: unit.name, parent: unit.parent, inode: info.st_ino, flags: owned ? Flag.owned : 0)
        let start = Frame(fd, path: unit.path, depth: unit.depth, record: first)
        var stack = [start]
        let stop = { self.pool.isStopped }
        do {
            start.pending = try lister.list(
                fd, path: unit.path, depth: unit.depth, root: root, into: part, record: first,
                as: IndexRef(part: id, index: first), stop: stop)
            while let folder = stack.last, !pool.isStopped {
                guard let (name, expected) = folder.pending.popLast() else {
                    stack.removeLast()
                    continue
                }
                let path = folder.path + "/" + name
                let parent = IndexRef(part: id, index: folder.record)
                let depth = folder.depth + 1
                let (child, code) =
                    depth <= GuardedOpen.depth
                    ? Self.open(path, depth: depth, flags: O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                    : (openat(folder.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC), errno)
                guard child >= 0 else {
                    if code != ENOENT {
                        _ = part.add(
                            name: name, parent: parent, inode: expected.st_ino,
                            flags: Flag.unreadable | Flag.refused | (expected.st_uid == owner ? Flag.owned : 0),
                            error: code)
                    }
                    continue
                }
                var opened = stat()
                guard fstat(child, &opened) == 0, DiskKey(opened) == DiskKey(expected) else {
                    close(child)
                    continue
                }
                if pool.wantsWork {
                    pool.add(
                        Unit(
                            root: unit.root, fd: child, path: path, name: name, depth: depth, parent: parent,
                            expected: DiskKey(expected)))
                    continue
                }
                let record = part.add(
                    name: name, parent: parent, inode: opened.st_ino,
                    flags: opened.st_uid == owner ? Flag.owned : 0)
                let frame = Frame(child, path: path, depth: depth, record: record)
                stack.append(frame)
                frame.pending = try lister.list(
                    child, path: path, depth: depth, root: root, into: part, record: record,
                    as: IndexRef(part: id, index: record), stop: stop)
            }
        } catch {
            // Stopped: the walk was cancelled and its result is discarded.
        }
    }
}

extension DiskIndex {
    /// The walk's view of each root, from its current identity.
    func indexRoots() -> [IndexRoot] {
        scope.roots.enumerated().map { position, root in
            IndexRoot(path: root.path, device: rootKeys[position]?.device ?? 0, ownedOnly: root.ownedOnly)
        }
    }

    /// Walks every root from scratch. `stopped` is polled about ten times a second and cancels the walk.
    static func build(
        _ scope: DiskIndexScope, volume: String, cursor: UInt64, created: Date,
        stopped: @escaping @Sendable () -> Bool = { false }
    ) throws -> DiskIndex {
        let index = DiskIndex(scope: scope, volume: volume, cursor: cursor, created: created)
        var seen = Set<DiskKey>()
        var units = [IndexWalk.Unit]()
        for (position, root) in scope.roots.enumerated() {
            var info = stat()
            guard lstat(root.path, &info) == 0 else {
                units.append(
                    IndexWalk.Unit(
                        root: position, fd: -1, path: root.path, name: root.path, depth: 0, parent: .global(-1),
                        expected: nil))
                continue
            }
            let key = DiskKey(info)
            index.rootKeys[position] = key
            guard seen.insert(key).inserted else { continue }
            units.append(
                IndexWalk.Unit(
                    root: position, fd: -1, path: root.path, name: root.path, depth: 0, parent: .global(-1),
                    expected: key))
        }
        let walk = IndexWalk(
            scope: scope, roots: index.indexRoots(), rootKeys: seen, stopped: stopped)
        index.merge(try walk.run(units))
        index.compact()
        return index
    }

    /// Adds walked parts to the index, after its records. Until `compact` runs, only ranges of records that were
    /// already there are valid.
    func merge(_ parts: [IndexPart]) {
        var offsets = [Int32]()
        var next = Int32(records.count)
        for part in parts {
            offsets.append(next - (part.base == nil ? 0 : 1))
            next += Int32(part.records.count - (part.base == nil ? 0 : 1))
        }
        func global(_ ref: IndexRef, in part: Int) -> Int32 {
            if ref.part < 0 { return ref.index }
            let owner = parts[Int(ref.part)]
            if ref.index == 0, let base = owner.base { return base }
            return offsets[Int(ref.part)] + ref.index
        }
        // Exact capacities, and each part's arrays freed once merged: growing by doubling while every part is still
        // held is what made a cold build peak at several times the index's size.
        records.reserveCapacity(records.count + parts.reduce(0) { $0 + $1.records.count })
        names.reserveCapacity(names.count + parts.reduce(0) { $0 + $1.names.count })
        links.reserveCapacity(links.count + parts.reduce(0) { $0 + $1.links.count })
        hours.reserveCapacity(hours.count + parts.reduce(0) { $0 + $1.hours.count })
        for (position, part) in parts.enumerated() {
            defer {
                part.records = []
                part.parents = []
                part.names = []
                part.links = []
                part.hours = []
            }
            let nameOffset = UInt32(names.count)
            let linkOffset = UInt32(links.count)
            let hourOffset = UInt32(hours.count)
            names += part.names
            links += part.links
            hours += part.hours
            for (local, var record) in part.records.enumerated() {
                record.nameStart += nameOffset
                record.linkStart += linkOffset
                record.hourStart += hourOffset
                if local == 0, let base = part.base {
                    let kept = records[Int(base)]
                    record.flags |= kept.flags & DiskIndex.Flag.removed
                    record.parent = kept.parent
                    record.nameStart = kept.nameStart
                    record.nameLength = kept.nameLength
                    // Its subtree is unchanged until compaction, which an apply without new or removed folders skips.
                    record.size = kept.size
                    records[Int(base)] = record
                } else {
                    record.parent = global(part.parents[local], in: position)
                    records.append(record)
                }
            }
        }
    }
}
