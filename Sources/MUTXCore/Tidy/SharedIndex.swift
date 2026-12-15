import Darwin
import Foundation
import MUTXShared

/// The resident indexer's published view of the disk index, mapped read-only by every other MUTX process: subtree
/// totals of every recorded folder, its children and what changed since a generation, answered from shared memory
/// without a system call.
///
/// The writer (`SharedIndexWriter`) keeps two snapshots in a POSIX shared memory object and fills the one readers
/// aren't using, then flips a generation word. Each snapshot has a sequence counter that is odd while it's written;
/// a reader takes the counter, reads, and retries if the counter moved, so readers never block the writer and never
/// see a half-written snapshot. Shared memory rather than a mapped file because the kernel writes a file's dirty
/// pages back to disk within seconds, and a snapshot is rewritten whenever folders come or go.
///
/// `disk-index.shared` in the index folder names the object and the writer's process. Holds paths, sizes, counts,
/// dates and inode numbers, never file contents.
package final class SharedIndex: @unchecked Sendable {
    /// The shared index of the survey running in this task, if any. Bound only while rules search.
    @TaskLocal package static var current: SharedIndex?

    package static let pointerName = "disk-index.shared"

    /// A folder as the snapshot records it: the totals of its whole subtree, what `DiskIndex.walk` would report.
    package struct Folder: Sendable, Equatable {
        package let index: Int32
        package let name: String
        package let bytes: Int64
        /// Regular files, each hard-linked file once.
        package let files: Int
        /// Folders, itself included.
        package let folders: Int
        /// Records and their direct entries of every kind, as `TreeWalk.entries` counts them.
        package let entries: Int
        /// Newest modification or change of any direct entry in the subtree, nanoseconds since 1970.
        package let newest: Int64
        /// The generation that last changed its totals.
        package let changed: UInt64
        let flags: UInt32

        /// The index opened everything a walk would open, so the totals are what a walk would measure.
        package var measurable: Bool {
            flags & (SharedLayout.opaque | DiskIndex.Flag.unopened | DiskIndex.Flag.unreadable) == 0
        }
        /// Nothing inside failed to read.
        package var complete: Bool { flags & SharedLayout.incomplete == 0 }
        package var kept: Bool { flags & SharedLayout.kept != 0 }
        package var checkout: Bool { flags & SharedLayout.checkout != 0 }
        package var dataless: Bool { flags & SharedLayout.dataless != 0 }
    }

    /// A folder whose totals changed after a generation, with the change in bytes when the log reaches back.
    package struct Change: Sendable {
        package let path: String
        package let folder: Folder
        /// Nil when the log no longer holds every change since the generation asked about.
        package let delta: Int64?
    }

    /// What the writer reports about itself.
    package struct Stats: Sendable {
        package var pid: Int32 = 0
        package var generation: UInt64 = 0
        package var directories = 0
        package var started = Date.distantPast
        package var heartbeat = Date.distantPast
        package var cursor: UInt64 = 0
        package var publishes = 0
        package var incrementalPublishes = 0
        package var applies = 0
        package var rebuilds = 0
        /// Folders read again, subtrees walked again, and events FSEvents dropped, since the start.
        package var rereads = 0
        package var rescans = 0
        package var dropped = 0
        package var lastApplySeconds = 0.0
        package var lastPublishSeconds = 0.0
        package var loadSeconds = 0.0
        package var replaySeconds = 0.0
        package var buildSeconds = 0.0
        package var openWriters = 0
        package var writerScanSeconds = 0.0
        package var cpuSeconds = 0.0
        package var residentBytes: Int64 = 0
        package var footprintBytes: Int64 = 0
        package var peakFootprintBytes: Int64 = 0
        package var sharedBytes: Int64 = 0
        package var saved = Date.distantPast
        package var uncertain = false
    }

    private let mapping: UnsafeRawPointer
    private let length: Int
    package let pid: Int32
    package let roots: [String]
    package let fullDiskAccess: Bool

    private init(mapping: UnsafeRawPointer, length: Int, pid: Int32, roots: [String], fullDiskAccess: Bool) {
        self.mapping = mapping
        self.length = length
        self.pid = pid
        self.roots = roots
        self.fullDiskAccess = fullDiskAccess
    }

    deinit { munmap(UnsafeMutableRawPointer(mutating: mapping), length) }

    // MARK: Opening

    /// The index the resident indexer publishes in `directory`, or nil when none is running there, it hasn't
    /// published yet, or it stopped answering more than `maxAge` seconds ago. Then everything reads the disk index
    /// or the disk as before.
    package static func open(in directory: URL, maxAge: TimeInterval = 60) -> SharedIndex? {
        guard let pointer = SharedPointer.read(directory.appending(path: pointerName)), pointer.alive else {
            return nil
        }
        let fd = mutx_shm_open(pointer.name, O_RDONLY, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), Int(info.st_size) >= SharedLayout.headerSize
        else { return nil }
        let length = Int(info.st_size)
        guard let raw = mmap(nil, length, PROT_READ, MAP_SHARED, fd, 0), raw != MAP_FAILED else { return nil }
        let base = UnsafeRawPointer(raw)
        func word(_ offset: Int) -> UInt64 { base.load(fromByteOffset: offset, as: UInt64.self) }
        let header = SharedLayout.self
        let current = mutx_load_acquire(base.advanced(by: header.current).assumingMemoryBound(to: UInt64.self))
        let heartbeat = Double(word(header.heartbeat)) / 1e9
        guard word(header.magic) == header.magicValue,
            base.load(fromByteOffset: header.version, as: UInt32.self) == header.versionValue,
            base.load(fromByteOffset: header.user, as: UInt32.self) == geteuid(),
            Int(word(header.size)) == length, current & SharedLayout.retired == 0, current >> 2 > 0,
            Date().timeIntervalSince1970 - heartbeat < maxAge
        else {
            munmap(raw, length)
            return nil
        }
        let (roots, access) = SharedLayout.readScope(base)
        return SharedIndex(
            mapping: base, length: length, pid: Int32(truncatingIfNeeded: word(header.pid)), roots: roots,
            fullDiskAccess: access)
    }

    /// Whether the snapshot records every root of `scope` with the same access, so it can stand in for its index:
    /// the resident's whole-volume snapshot answers for the home-only index too. Roots are home, the two temporary
    /// folders, then the rest, so the ones that open only the person's folders line up.
    package func covers(_ scope: DiskIndexScope) -> Bool {
        fullDiskAccess == scope.fullDiskAccess && scope.roots.count <= roots.count
            && zip(scope.roots.prefix(3), roots).allSatisfy { $0.path == $1 }
            && Set(scope.roots.map(\.path)).isSubset(of: roots)
    }

    /// False once the writer replaced this mapping or stopped cleanly. Then `open` again.
    package var live: Bool { currentWord & SharedLayout.retired == 0 }

    package var generation: UInt64 { currentWord >> 2 }

    private var currentWord: UInt64 {
        mutx_load_acquire(mapping.advanced(by: SharedLayout.current).assumingMemoryBound(to: UInt64.self))
    }

    package var heartbeat: Date {
        Date(
            timeIntervalSince1970: Double(mapping.load(fromByteOffset: SharedLayout.heartbeat, as: UInt64.self))
                / 1e9)
    }

    package var stats: Stats {
        let stats = mapping.advanced(by: SharedLayout.stats)
        let sequence = stats.assumingMemoryBound(to: UInt64.self)
        while true {
            let first = mutx_load_acquire(sequence)
            if first & 1 != 0 { continue }
            func word(_ field: SharedLayout.Stat) -> UInt64 {
                stats.load(fromByteOffset: 8 + 8 * field.rawValue, as: UInt64.self)
            }
            func seconds(_ field: SharedLayout.Stat) -> Double { Double(word(field)) / 1e9 }
            func date(_ field: SharedLayout.Stat) -> Date { Date(timeIntervalSince1970: seconds(field)) }
            var result = Stats()
            result.pid = pid
            result.generation = generation
            result.directories = Int(word(.directories))
            result.started = date(.started)
            result.heartbeat = heartbeat
            result.cursor = word(.cursor)
            result.publishes = Int(word(.publishes))
            result.incrementalPublishes = Int(word(.incrementalPublishes))
            result.applies = Int(word(.applies))
            result.rebuilds = Int(word(.rebuilds))
            result.rereads = Int(word(.rereads))
            result.rescans = Int(word(.rescans))
            result.dropped = Int(word(.dropped))
            result.lastApplySeconds = seconds(.lastApply)
            result.lastPublishSeconds = seconds(.lastPublish)
            result.loadSeconds = seconds(.load)
            result.replaySeconds = seconds(.replay)
            result.buildSeconds = seconds(.build)
            result.openWriters = Int(word(.openWriters))
            result.writerScanSeconds = seconds(.writerScan)
            result.cpuSeconds = seconds(.cpu)
            result.residentBytes = Int64(bitPattern: word(.resident))
            result.footprintBytes = Int64(bitPattern: word(.footprint))
            result.peakFootprintBytes = Int64(bitPattern: word(.peakFootprint))
            result.sharedBytes = Int64(length)
            result.saved = date(.saved)
            result.uncertain = word(.uncertain) != 0
            mutx_fence_acquire()
            if mutx_load_relaxed(sequence) == first { return result }
        }
    }

    // MARK: Reading

    /// Runs `body` on a consistent snapshot. Nil when this mapping was retired.
    @inline(__always)
    private func read<T>(_ body: (SharedSnapshot) -> T) -> T? {
        let current = mapping.advanced(by: SharedLayout.current).assumingMemoryBound(to: UInt64.self)
        while true {
            let word = mutx_load_acquire(current)
            if word & SharedLayout.retired != 0 { return nil }
            let slot = mapping.advanced(by: SharedLayout.slot(Int(word & 1)))
            let sequence = slot.assumingMemoryBound(to: UInt64.self)
            let first = mutx_load_acquire(sequence)
            guard first & 1 == 0 else { continue }
            let offset = Int(slot.load(fromByteOffset: 8, as: UInt64.self))
            let capacity = Int(slot.load(fromByteOffset: 16, as: UInt64.self))
            if offset >= SharedLayout.headerSize, capacity <= length - offset,
                let snapshot = SharedSnapshot(mapping.advanced(by: offset), capacity: capacity)
            {
                let result = body(snapshot)
                mutx_fence_acquire()
                if mutx_load_relaxed(sequence) == first { return result }
            }
        }
    }

    /// The folder recorded at `path`, a physical absolute path, with its subtree totals. Nil when the snapshot
    /// doesn't record it or the mapping was retired.
    package func folder(_ path: String) -> Folder? {
        var path = path
        return path.withUTF8 { bytes in
            let (state, last) = PathHash.path(UnsafeRawBufferPointer(bytes))
            let key = PathHash.key(state)
            return read { snapshot -> Folder? in
                guard let index = snapshot.find(key, last) ?? snapshot.locate(UnsafeRawBufferPointer(bytes))
                else {
                    return nil
                }
                return snapshot.folder(index)
            } ?? nil
        }
    }

    /// Only the bytes of the subtree at `path`: the lookup the benchmark times.
    package func bytes(_ path: String) -> Int64? {
        var path = path
        return path.withUTF8 { bytes in
            let (state, last) = PathHash.path(UnsafeRawBufferPointer(bytes))
            let key = PathHash.key(state)
            return read { snapshot -> Int64? in
                guard let index = snapshot.find(key, last) else { return nil }
                return snapshot.totals[Int(index)].bytes
            } ?? nil
        }
    }

    /// The direct subfolders of `path`, largest first.
    package func children(of path: String) -> [Folder]? {
        var path = path
        return path.withUTF8 { bytes in
            let (state, last) = PathHash.path(UnsafeRawBufferPointer(bytes))
            let key = PathHash.key(state)
            return read { snapshot -> [Folder]? in
                guard let index = snapshot.find(key, last) ?? snapshot.locate(UnsafeRawBufferPointer(bytes))
                else {
                    return nil
                }
                return snapshot.children(index).map { snapshot.folder($0) }
                    .sorted { $0.bytes == $1.bytes ? $0.name < $1.name : $0.bytes > $1.bytes }
            } ?? nil
        }
    }

    /// Folders at or below `path` (every root when nil) whose totals changed after generation `since`, outermost
    /// first, at most `limit`. Changes close over ancestors, so the search only enters changed folders. Deltas come
    /// from the change log while it reaches back to `since`.
    package func changes(since: UInt64, below path: String? = nil, limit: Int = 200) -> [Change]? {
        var given = path ?? ""
        return given.withUTF8 { bytes -> [Change]? in
            let (state, last) = PathHash.path(UnsafeRawBufferPointer(bytes))
            let key = PathHash.key(state)
            return read { snapshot -> [Change]? in
                var starts = [Int32]()
                if path == nil {
                    starts = snapshot.roots
                } else if let index = snapshot.find(key, last) ?? snapshot.locate(UnsafeRawBufferPointer(bytes))
                {
                    starts = [index]
                } else {
                    return nil
                }
                let deltas = snapshot.deltas(since: since)
                var found = [Change]()
                var queue = starts.filter { snapshot.changed[Int($0)] > since }
                var next = 0
                while next < queue.count && found.count < limit {
                    let index = queue[next]
                    next += 1
                    let folder = snapshot.folder(index)
                    found.append(
                        Change(
                            path: snapshot.path(index), folder: folder,
                            delta: deltas.map { $0[snapshot.key(index)] ?? 0 }))
                    queue += snapshot.children(index).filter { snapshot.changed[Int($0)] > since }
                }
                return found
            } ?? nil
        }
    }

    /// What `DiskIndex.walk` would report for `url`, from the snapshot, after the same check that the path is
    /// still the recorded folder and isn't reached through a link.
    func walk(_ url: URL, limit: Int) -> TreeWalk? {
        let path = url.path
        guard path.hasPrefix("/"), DiskIndexScope.nested(in: path, roots: roots).isEmpty,
            let folder = folder(path),
            folder.measurable, folder.entries <= limit
        else { return nil }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
            read({ $0.inodes[Int(folder.index)] }) == info.st_ino, let resolved = realpath(path, nil)
        else { return nil }
        defer { free(resolved) }
        guard String(cString: resolved) == path else { return nil }
        var walk = TreeWalk()
        walk.bytes = folder.bytes
        walk.files = folder.files
        walk.entries = folder.entries
        walk.complete = folder.complete
        walk.kept = folder.kept
        walk.checkout = folder.checkout
        walk.dataless = folder.dataless
        let identity = PathIdentity(info)
        let newest = max(folder.newest, identity.modified, identity.changed)
        let seconds = newest >= 0 ? newest / 1_000_000_000 : (newest + 1) / 1_000_000_000 - 1
        walk.newestSeconds = Int(seconds)
        walk.newestNanoseconds = Int(newest - seconds * 1_000_000_000)
        return walk
    }

    /// Every recorded folder's path, for benchmarks and tests.
    package func paths(limit: Int = .max) -> [String] {
        read { snapshot in (0..<min(snapshot.count, limit)).map { snapshot.path(Int32($0)) } } ?? []
    }
}

// MARK: Layout

/// Offsets in the shared object. A header page, then two snapshot slots. Every hot word sits on its own 128-byte
/// line, the cache line of Apple silicon, so the writer's heartbeat doesn't evict a reader's generation word.
enum SharedLayout {
    static let magicValue = UInt64(
        littleEndian: Array("MUTXSHIX".utf8).withUnsafeBytes { $0.load(as: UInt64.self) })
    // An older resident indexer cannot vouch for the new keep flags.
    static let versionValue: UInt32 = 2
    static let page = 16_384
    static let line = 128
    static let headerSize = page

    static let magic = 0
    static let version = 8
    static let user = 12
    static let pid = 16
    static let size = 24
    /// Generation << 2 | retired << 1 | slot.
    static let current = 128
    static let heartbeat = 256
    /// Each slot: sequence, offset, capacity.
    static func slot(_ index: Int) -> Int { 384 + index * line }
    /// A sequence word, then one word per `Stat`.
    static let stats = 640
    static let scope = 2_048
    static let scopeEnd = headerSize

    static let retired: UInt64 = 2

    enum Stat: Int, CaseIterable {
        case started, cursor, directories, publishes, incrementalPublishes, applies, rebuilds, lastApply
        case lastPublish, load, replay, build, openWriters, writerScan, cpu, resident, footprint
        case peakFootprint, saved, uncertain, rereads, rescans, dropped
    }

    // Aggregate flags, above the record's own `DiskIndex.Flag`s.
    /// A walk would stop: something below was never opened, or a name couldn't be read.
    static let opaque: UInt32 = 1 << 16
    /// Something at or below couldn't be read.
    static let incomplete: UInt32 = 1 << 17
    static let kept: UInt32 = 1 << 18
    static let checkout: UInt32 = 1 << 19
    static let dataless: UInt32 = 1 << 20

    /// Roots and Full Disk Access, written once when the object is created.
    static func writeScope(_ base: UnsafeMutableRawPointer, _ scope: DiskIndexScope) {
        var offset = Self.scope
        base.storeBytes(of: scope.fullDiskAccess ? 1 : 0, toByteOffset: offset, as: UInt64.self)
        base.storeBytes(of: UInt64(scope.roots.count), toByteOffset: offset + 8, as: UInt64.self)
        offset += 16
        for root in scope.roots {
            let bytes = Array(root.path.utf8)
            guard offset + 2 + bytes.count <= scopeEnd else { break }
            base.storeBytes(of: UInt16(bytes.count), toByteOffset: offset, as: UInt16.self)
            bytes.withUnsafeBytes {
                base.advanced(by: offset + 2).copyMemory(from: $0.baseAddress!, byteCount: $0.count)
            }
            offset += 2 + bytes.count
        }
    }

    static func readScope(_ base: UnsafeRawPointer) -> (roots: [String], fullDiskAccess: Bool) {
        var offset = scope
        let access = base.load(fromByteOffset: offset, as: UInt64.self) == 1
        let count = Int(min(base.load(fromByteOffset: offset + 8, as: UInt64.self), 64))
        offset += 16
        var roots = [String]()
        for _ in 0..<count {
            guard offset + 2 <= scopeEnd else { break }
            let length = Int(base.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
            guard offset + 2 + length <= scopeEnd else { break }
            roots.append(
                String(
                    decoding: UnsafeRawBufferPointer(start: base.advanced(by: offset + 2), count: length),
                    as: UTF8.self))
            offset += 2 + length
        }
        return (roots, access)
    }
}

/// Subtree totals by record, 16 bytes so one load answers a size query.
struct SharedTotals: Equatable {
    var bytes: Int64 = 0
    var files: UInt32 = 0
    var folders: UInt32 = 0
}

/// A lookup slot: a path's key and its record. Eight to a cache line.
struct SharedSlot {
    var key: UInt64 = 0
    var index: UInt32 = 0
    /// Length of the path's last component, a second check against a key collision.
    var nameLength: UInt32 = 0
}

/// A change to one folder's totals, for answering what grew since a generation.
struct SharedLogEntry {
    var key: UInt64 = 0
    var generation: UInt64 = 0
    var before: Int64 = 0
    var after: Int64 = 0
}

/// Where each array of a snapshot starts, relative to the slot. Arrays are struct-of-arrays by record and start on
/// cache lines.
struct SnapshotLayout {
    static let headerSize = 1_024
    static let maxRoots = 64
    // SharedSnapshot header words.
    static let generation = 0
    static let count = 8
    static let tableCapacity = 16
    static let namesLength = 24
    static let logCapacity = 32
    static let logTotal = 40
    static let published = 48
    static let cursor = 56
    static let flags = 64
    static let rootCount = 72
    static let offsets = 80
    static let roots = 256

    enum Array: Int, CaseIterable {
        case totals, parent, size, changed, newest, flags, entries, inode, nameStart, names, table, log
    }

    /// Inline, so making a layout on every lookup allocates nothing.
    var offsets = SIMD16<Int>()
    var total = 0

    init(count: Int, namesLength: Int, tableCapacity: Int, logCapacity: Int) {
        var offset = Self.headerSize
        func place(_ array: Array, _ bytes: Int) {
            offsets[array.rawValue] = offset
            offset += (bytes + SharedLayout.line - 1) / SharedLayout.line * SharedLayout.line
        }
        place(.totals, count * MemoryLayout<SharedTotals>.stride)
        place(.parent, count * 4)
        place(.size, count * 4)
        place(.changed, count * 4)
        place(.newest, count * 8)
        place(.flags, count * 4)
        place(.entries, count * 4)
        place(.inode, count * 8)
        place(.nameStart, (count + 1) * 4)
        place(.names, namesLength)
        place(.table, tableCapacity * MemoryLayout<SharedSlot>.stride)
        place(.log, logCapacity * MemoryLayout<SharedLogEntry>.stride)
        total = offset
    }

    static func tableCapacity(for count: Int) -> Int { max(64, count + count / 2) }
}

/// Typed views of one snapshot. Every index a reader follows is checked against `count`, so a torn read can return
/// a wrong answer, which the sequence check then discards, but never read outside the slot.
struct SharedSnapshot {
    let base: UnsafeRawPointer
    let count: Int
    let tableCapacity: Int
    let namesLength: Int
    let logCapacity: Int
    let logTotal: UInt64
    let generation: UInt64
    let totals: UnsafePointer<SharedTotals>
    let parents: UnsafePointer<Int32>
    let sizes: UnsafePointer<UInt32>
    let changed: UnsafePointer<UInt32>
    let newest: UnsafePointer<Int64>
    let flags: UnsafePointer<UInt32>
    let entries: UnsafePointer<UInt32>
    let inodes: UnsafePointer<UInt64>
    let nameStarts: UnsafePointer<UInt32>
    let names: UnsafePointer<UInt8>
    let table: UnsafePointer<SharedSlot>
    let log: UnsafePointer<SharedLogEntry>

    @inline(__always)
    init?(_ base: UnsafeRawPointer, capacity: Int) {
        func word(_ offset: Int) -> Int {
            Int(truncatingIfNeeded: base.load(fromByteOffset: offset, as: UInt64.self))
        }
        guard capacity >= SnapshotLayout.headerSize else { return nil }
        let count = word(SnapshotLayout.count)
        let tableCapacity = word(SnapshotLayout.tableCapacity)
        let namesLength = word(SnapshotLayout.namesLength)
        let logCapacity = word(SnapshotLayout.logCapacity)
        guard count > 0, count < 1 << 31, tableCapacity >= count, tableCapacity < 1 << 32, namesLength >= 0,
            namesLength < 1 << 40, logCapacity >= 0, logCapacity < 1 << 24
        else { return nil }
        let layout = SnapshotLayout(
            count: count, namesLength: namesLength, tableCapacity: tableCapacity, logCapacity: logCapacity)
        guard layout.total <= capacity else { return nil }
        for array in SnapshotLayout.Array.allCases
        where word(SnapshotLayout.offsets + 8 * array.rawValue) != layout.offsets[array.rawValue] {
            return nil
        }
        func at<T>(_ array: SnapshotLayout.Array, _: T.Type) -> UnsafePointer<T> {
            base.advanced(by: layout.offsets[array.rawValue]).assumingMemoryBound(to: T.self)
        }
        self.base = base
        self.count = count
        self.tableCapacity = tableCapacity
        self.namesLength = namesLength
        self.logCapacity = logCapacity
        logTotal = base.load(fromByteOffset: SnapshotLayout.logTotal, as: UInt64.self)
        generation = base.load(fromByteOffset: SnapshotLayout.generation, as: UInt64.self)
        totals = at(.totals, SharedTotals.self)
        parents = at(.parent, Int32.self)
        sizes = at(.size, UInt32.self)
        changed = at(.changed, UInt32.self)
        newest = at(.newest, Int64.self)
        flags = at(.flags, UInt32.self)
        entries = at(.entries, UInt32.self)
        inodes = at(.inode, UInt64.self)
        nameStarts = at(.nameStart, UInt32.self)
        names = at(.names, UInt8.self)
        table = at(.table, SharedSlot.self)
        log = at(.log, SharedLogEntry.self)
    }

    /// Each root's record. Read only when asked, so a lookup allocates nothing.
    var roots: [Int32] {
        let rootCount = min(
            Int(truncatingIfNeeded: base.load(fromByteOffset: SnapshotLayout.rootCount, as: UInt64.self)),
            SnapshotLayout.maxRoots)
        return (0..<max(0, rootCount)).map {
            base.load(fromByteOffset: SnapshotLayout.roots + 4 * $0, as: Int32.self)
        }.filter { $0 >= 0 && Int($0) < count }
    }

    /// The record whose path has this key, by open addressing with linear probing.
    @inline(__always)
    func find(_ key: UInt64, _ nameLength: Int) -> Int32? {
        var slot = Int(truncatingIfNeeded: key.multipliedFullWidth(by: UInt64(tableCapacity)).high)
        for _ in 0..<tableCapacity {
            let entry = table[slot]
            if entry.key == key && Int(entry.nameLength) == nameLength {
                return entry.index < UInt32(count) ? Int32(bitPattern: entry.index) : nil
            }
            if entry.key == 0 { return nil }
            slot += 1
            if slot == tableCapacity { slot = 0 }
        }
        return nil
    }

    func name(_ index: Int32) -> UnsafeRawBufferPointer {
        let start = Int(nameStarts[Int(index)])
        let end = Int(nameStarts[Int(index) + 1])
        guard start <= end, end <= namesLength else { return UnsafeRawBufferPointer(start: nil, count: 0) }
        return UnsafeRawBufferPointer(start: names + start, count: end - start)
    }

    func folder(_ index: Int32) -> SharedIndex.Folder {
        let item = Int(index)
        let totals = totals[item]
        return SharedIndex.Folder(
            index: index, name: String(decoding: name(index), as: UTF8.self), bytes: totals.bytes,
            files: Int(totals.files), folders: Int(totals.folders), entries: Int(entries[item]),
            newest: newest[item], changed: UInt64(changed[item]), flags: flags[item])
    }

    func children(_ index: Int32) -> [Int32] {
        var children = [Int32]()
        let end = min(count, Int(index) + Int(sizes[Int(index)]))
        var position = Int(index) + 1
        while position < end {
            children.append(Int32(position))
            position += max(1, Int(sizes[position]))
        }
        return children
    }

    func path(_ index: Int32) -> String {
        var chain = [Int32]()
        var current = index
        while current >= 0 && Int(current) < count && chain.count <= count {
            chain.append(current)
            current = parents[Int(current)]
        }
        var bytes = [UInt8]()
        for (position, item) in chain.reversed().enumerated() {
            if position > 0 { bytes.append(UInt8(ascii: "/")) }
            bytes += name(item)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    func key(_ index: Int32) -> UInt64 {
        var chain = [Int32]()
        var current = index
        while current >= 0 && Int(current) < count && chain.count <= count {
            chain.append(current)
            current = parents[Int(current)]
        }
        var state = PathHash.seed
        for (position, item) in chain.reversed().enumerated() {
            state = position == 0 ? PathHash.path(name(item)).state : PathHash.absorb(state, name(item))
        }
        return PathHash.key(state)
    }

    /// Bytes each folder gained since `generation`, by key, or nil when the log no longer reaches back that far.
    func deltas(since generation: UInt64) -> [UInt64: Int64]? {
        let kept = min(logTotal, UInt64(logCapacity))
        let first = logTotal - kept
        if logTotal > UInt64(logCapacity) {
            let oldest = log[Int(first % UInt64(max(1, logCapacity)))]
            guard generation >= oldest.generation else { return nil }
        }
        var deltas = [UInt64: Int64]()
        var position = first
        while position < logTotal {
            let entry = log[Int(position % UInt64(max(1, logCapacity)))]
            if entry.generation > generation { deltas[entry.key, default: 0] += entry.after - entry.before }
            position += 1
        }
        return deltas
    }

    /// Finds `path` by names when its key misses: APFS matches names regardless of case and Unicode
    /// normalization, so a path spelled differently from the disk still finds its folder.
    func locate(_ path: UnsafeRawBufferPointer) -> Int32? {
        let wanted = String(decoding: path, as: UTF8.self)
        for root in roots {
            let rootPath = String(decoding: name(root), as: UTF8.self)
            let folded = SurveyCache.fold(wanted)
            let foldedRoot = SurveyCache.fold(rootPath)
            if folded == foldedRoot { return root }
            guard folded.hasPrefix(foldedRoot + "/") else { continue }
            var current = root
            let rest = wanted.split(separator: "/").dropFirst(rootPath.split(separator: "/").count)
            for component in rest {
                let target = SurveyCache.fold(String(component))
                guard
                    let child = children(current).first(where: {
                        SurveyCache.fold(String(decoding: name($0), as: UTF8.self)) == target
                    })
                else { return nil }
                current = child
            }
            return current
        }
        return nil
    }
}

// MARK: Hashing

/// Keys of paths, built component by component so the writer can derive a child's from its parent's in one step and
/// a reader hashes a path in one pass. Eight bytes at a time, with the length folded into the last word.
enum PathHash {
    static let seed: UInt64 = 0x243F_6A88_85A3_08D3

    @inline(__always)
    static func absorb(_ state: UInt64, _ bytes: UnsafeRawBufferPointer) -> UInt64 {
        var hash = state ^ 0x2F
        let count = bytes.count
        guard let base = bytes.baseAddress else { return hash }
        var offset = 0
        while offset + 8 <= count {
            hash = (hash ^ base.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) &* 0x9E37_79B9_7F4A_7C15
            hash ^= hash >> 29
            offset += 8
        }
        var tail = UInt64(truncatingIfNeeded: count) << 56
        var shift: UInt64 = 0
        while offset < count {
            tail |= UInt64(base.load(fromByteOffset: offset, as: UInt8.self)) << shift
            shift += 8
            offset += 1
        }
        hash = (hash ^ tail) &* 0xBF58_476D_1CE4_E5B9
        return hash ^ (hash >> 31)
    }

    /// The state for a whole path and the length of its last component. Empty components are skipped, so
    /// `/a//b/` hashes as `/a/b`.
    @inline(__always)
    static func path(_ bytes: UnsafeRawBufferPointer) -> (state: UInt64, last: Int) {
        var state = seed
        var last = 0
        guard let base = bytes.baseAddress else { return (state, 0) }
        var offset = 0
        let count = bytes.count
        while offset < count {
            let rest = count - offset
            let slash = memchr(base + offset, 0x2F, rest)
            let end = slash.map { UnsafeRawPointer($0) - base } ?? count
            if end > offset {
                state = absorb(state, UnsafeRawBufferPointer(start: base + offset, count: end - offset))
                last = end - offset
            }
            offset = end + 1
        }
        return (state, last)
    }

    /// The table key: the state mixed once more, never zero, which marks an empty slot.
    @inline(__always)
    static func key(_ state: UInt64) -> UInt64 {
        var x = state
        x ^= x >> 33
        x &*= 0xFF51_AFD7_ED55_8CCD
        x ^= x >> 33
        x &*= 0xC4CE_B9FE_1A85_EC53
        x ^= x >> 33
        return x == 0 ? 1 : x
    }
}

/// `disk-index.shared`: which shared memory object holds the snapshots and which process writes it.
struct SharedPointer: Codable {
    var name: String
    var pid: Int32
    var user: UInt32

    var alive: Bool { user == geteuid() && pid > 0 && (kill(pid, 0) == 0 || errno == EPERM) }

    static func read(_ file: URL) -> SharedPointer? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? PropertyListDecoder().decode(Self.self, from: data)
    }

    func write(_ file: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(self).write(to: file, options: .atomic)
        // Owner only, like the object it names.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
