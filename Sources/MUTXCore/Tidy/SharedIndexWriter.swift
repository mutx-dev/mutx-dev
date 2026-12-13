import Darwin
import Foundation
import MUTXShared

/// Publishes the resident indexer's `DiskIndex` for `SharedIndex` readers. Used from the resident's one queue.
///
/// A change of structure (folders added or removed) is published whole into the slot readers aren't using. A change
/// that only replaced folders' own numbers, such as a growing file, recomputes those folders and their ancestors
/// and writes just their entries, after bringing the slot up to the other one if it fell behind a whole publish.
final class SharedIndexWriter {
    static let logCapacity = 16_384

    let directory: URL
    let scope: DiskIndexScope
    private var region: Region?
    private(set) var generation: UInt64 = 0
    /// Bumped by every whole publish; a slot can take a partial publish only when it holds the same structure.
    private var epoch = 0
    private var slotEpoch = [-1, -1]
    /// Records each slot is missing from partial publishes that went to the other one.
    private var dirty: [Set<Int32>] = [[], []]
    private var log: [SharedLogEntry] = []
    private var logTotal: UInt64 = 0
    private var logWritten: [UInt64] = [0, 0]
    /// Per record of the structure last published whole.
    private var keys: [UInt64] = []
    private var lastLengths: [UInt32] = []
    private var linkCounts: [UInt32] = []
    /// Hard-linked bytes and files each subtree counts once, which sums over children can't give.
    private var extra: [Int32: (bytes: Int64, files: UInt32)] = [:]
    private var stamps: [Int32] = []
    private var states: [UInt64] = []
    /// Object names are unique per process, however many writers it has.
    private static let names = NameCounter()
    private var statValues = [UInt64](repeating: 0, count: SharedLayout.Stat.allCases.count)
    private(set) var incrementalPublishes = 0

    init(directory: URL, scope: DiskIndexScope) {
        self.directory = directory
        self.scope = scope
        // A writer that crashed left its object behind.
        if let stale = SharedPointer.read(pointerFile), stale.user == geteuid(), !stale.alive {
            shm_unlink(stale.name)
            try? FileManager.default.removeItem(at: pointerFile)
        }
    }

    deinit { retire() }

    var pointerFile: URL { directory.appending(path: SharedIndex.pointerName) }
    var sharedBytes: Int { region?.length ?? 0 }

    /// The shared memory object: a header page and two slots of `slotCapacity` bytes.
    final class Region {
        let name: String
        let base: UnsafeMutableRawPointer
        let length: Int
        let slotCapacity: Int

        init(name: String, base: UnsafeMutableRawPointer, length: Int, slotCapacity: Int) {
            self.name = name
            self.base = base
            self.length = length
            self.slotCapacity = slotCapacity
        }

        deinit { munmap(base, length) }

        var current: UnsafeMutablePointer<UInt64> {
            base.advanced(by: SharedLayout.current).assumingMemoryBound(to: UInt64.self)
        }

        func slot(_ index: Int) -> UnsafeMutableRawPointer {
            base.advanced(by: SharedLayout.headerSize + index * slotCapacity)
        }

        func sequence(_ index: Int) -> UnsafeMutablePointer<UInt64> {
            base.advanced(by: SharedLayout.slot(index)).assumingMemoryBound(to: UInt64.self)
        }
    }

    // MARK: Lifecycle

    private func makeRegion(slotCapacity wanted: Int) throws -> Region {
        let page = SharedLayout.page
        let capacity = (wanted + page - 1) / page * page
        // Names are limited to 31 bytes.
        let name = "/mutx.\(geteuid()).\(getpid()).\(Self.names.next())"
        shm_unlink(name)
        let fd = mutx_shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        let length = SharedLayout.headerSize + 2 * capacity
        guard ftruncate(fd, off_t(length)) == 0,
            let raw = mmap(nil, length, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0), raw != MAP_FAILED
        else {
            let code = errno
            shm_unlink(name)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        raw.storeBytes(of: SharedLayout.magicValue, toByteOffset: SharedLayout.magic, as: UInt64.self)
        raw.storeBytes(of: SharedLayout.versionValue, toByteOffset: SharedLayout.version, as: UInt32.self)
        raw.storeBytes(of: geteuid(), toByteOffset: SharedLayout.user, as: UInt32.self)
        raw.storeBytes(of: UInt64(getpid()), toByteOffset: SharedLayout.pid, as: UInt64.self)
        raw.storeBytes(of: UInt64(length), toByteOffset: SharedLayout.size, as: UInt64.self)
        for slot in 0..<2 {
            raw.storeBytes(
                of: UInt64(SharedLayout.headerSize + slot * capacity),
                toByteOffset: SharedLayout.slot(slot) + 8,
                as: UInt64.self)
            raw.storeBytes(of: UInt64(capacity), toByteOffset: SharedLayout.slot(slot) + 16, as: UInt64.self)
        }
        SharedLayout.writeScope(raw, scope)
        let region = Region(name: name, base: raw, length: length, slotCapacity: capacity)
        beat(region)
        return region
    }

    /// Marks the published object retired, so readers stop using it, and removes it and its pointer.
    func retire() {
        guard let region else { return }
        mutx_store_release(region.current, mutx_load_relaxed(region.current) | SharedLayout.retired)
        shm_unlink(region.name)
        if SharedPointer.read(pointerFile)?.name == region.name {
            try? FileManager.default.removeItem(at: pointerFile)
        }
        self.region = nil
    }

    /// Tells readers the writer is alive.
    func beat() { region.map(beat) }

    private func beat(_ region: Region) {
        let now = UInt64(max(0, Date().timeIntervalSince1970 * 1e9))
        region.base.storeBytes(of: now, toByteOffset: SharedLayout.heartbeat, as: UInt64.self)
    }

    /// Writes the writer's numbers for `--index` and the MCP status.
    func report(_ values: [SharedLayout.Stat: UInt64]) {
        for (stat, value) in values { statValues[stat.rawValue] = value }
        guard let region else { return }
        let stats = region.base.advanced(by: SharedLayout.stats)
        let sequence = stats.assumingMemoryBound(to: UInt64.self)
        let start = mutx_load_relaxed(sequence)
        mutx_store_relaxed(sequence, start | 1)
        mutx_fence_release()
        for (position, value) in statValues.enumerated() {
            stats.storeBytes(of: value, toByteOffset: 8 + 8 * position, as: UInt64.self)
        }
        mutx_store_release(sequence, (start | 1) + 1)
    }

    // MARK: Publishing

    /// Publishes the index as the next generation. With `touched`, the folders whose own numbers alone changed
    /// since the last publish, it updates only them and their ancestors when it can. Returns whether it could.
    @discardableResult
    func publish(_ index: DiskIndex, touched: Set<Int32>?, cursor: UInt64, uncertain: Bool) throws -> Bool {
        let count = index.records.count
        guard count > 0 else { return false }
        generation += 1
        if let touched, let region, keys.count == count, slotEpoch.contains(epoch),
            touched.allSatisfy({
                Int($0) < count && linkCounts[Int($0)] == 0 && index.records[Int($0)].linkCount == 0
            })
        {
            try publishChanges(index, touched: touched, region: region, cursor: cursor, uncertain: uncertain)
            incrementalPublishes += 1
            return true
        }
        try publishWhole(index, cursor: cursor, uncertain: uncertain)
        return false
    }

    private func appendLog(_ key: UInt64, before: Int64, after: Int64) {
        guard before != after else { return }
        let entry = SharedLogEntry(key: key, generation: generation, before: before, after: after)
        if log.count < Self.logCapacity {
            log.append(entry)
        } else {
            log[Int(logTotal % UInt64(Self.logCapacity))] = entry
        }
        logTotal += 1
    }

    private func writeLog(into slot: UnsafeMutableRawPointer, layout: SnapshotLayout, from written: UInt64) {
        let entries = slot.advanced(by: layout.offsets[SnapshotLayout.Array.log.rawValue])
            .assumingMemoryBound(to: SharedLogEntry.self)
        let capacity = UInt64(Self.logCapacity)
        var position = max(written, logTotal > capacity ? logTotal - capacity : 0)
        while position < logTotal {
            entries[Int(position % capacity)] = log[Int(position % capacity)]
            position += 1
        }
        slot.storeBytes(of: logTotal, toByteOffset: SnapshotLayout.logTotal, as: UInt64.self)
    }

    private func writeHeader(
        _ slot: UnsafeMutableRawPointer, count: Int, layout: SnapshotLayout, namesLength: Int, cursor: UInt64,
        uncertain: Bool, roots: [Int32]
    ) {
        func store(_ value: UInt64, _ offset: Int) {
            slot.storeBytes(of: value, toByteOffset: offset, as: UInt64.self)
        }
        store(generation, SnapshotLayout.generation)
        store(UInt64(count), SnapshotLayout.count)
        store(UInt64(SnapshotLayout.tableCapacity(for: count)), SnapshotLayout.tableCapacity)
        store(UInt64(namesLength), SnapshotLayout.namesLength)
        store(UInt64(Self.logCapacity), SnapshotLayout.logCapacity)
        store(UInt64(max(0, Date().timeIntervalSince1970 * 1e9)), SnapshotLayout.published)
        store(cursor, SnapshotLayout.cursor)
        store(uncertain ? 1 : 0, SnapshotLayout.flags)
        store(UInt64(min(roots.count, SnapshotLayout.maxRoots)), SnapshotLayout.rootCount)
        for array in SnapshotLayout.Array.allCases {
            store(UInt64(layout.offsets[array.rawValue]), SnapshotLayout.offsets + 8 * array.rawValue)
        }
        for (position, root) in roots.prefix(SnapshotLayout.maxRoots).enumerated() {
            slot.storeBytes(of: root, toByteOffset: SnapshotLayout.roots + 4 * position, as: Int32.self)
        }
    }

    private func begin(_ region: Region, _ slot: Int) -> UInt64 {
        let sequence = region.sequence(slot)
        let start = mutx_load_relaxed(sequence) | 1
        mutx_store_relaxed(sequence, start)
        mutx_fence_release()
        return start
    }

    private func finish(_ region: Region, _ slot: Int, _ start: UInt64) {
        mutx_store_release(region.sequence(slot), start + 1)
        mutx_store_release(region.current, generation << 2 | UInt64(slot))
    }

    /// Own contribution of a record to its subtree's flags: what makes a walk of it stop or come out incomplete.
    private static func own(_ flags: UInt32) -> UInt32 {
        typealias Flag = DiskIndex.Flag
        var result = flags & 0xFFFF
        if flags & Flag.unnamed != 0 { result |= SharedLayout.opaque }
        if flags & Flag.unreadable != 0 { result |= SharedLayout.incomplete }
        if flags & Flag.keep != 0 && flags & Flag.unopened == 0 { result |= SharedLayout.kept }
        if flags & Flag.git != 0 { result |= SharedLayout.checkout }
        return result
    }

    /// What a child's flags add to its parent's: everything aggregated, and what the child itself is if it was
    /// never opened.
    private static func inherited(_ flags: UInt32) -> UInt32 {
        typealias Flag = DiskIndex.Flag
        let aggregate =
            SharedLayout.opaque | SharedLayout.incomplete | SharedLayout.kept | SharedLayout.checkout
            | SharedLayout.dataless
        var result = flags & aggregate
        if flags & (Flag.skipped | Flag.deep | Flag.unwalked) != 0 { result |= SharedLayout.opaque }
        if flags & Flag.failedEntry != 0 { result |= SharedLayout.incomplete }
        if flags & Flag.dataless != 0 { result |= SharedLayout.dataless }
        return result
    }

    private static func ownTotals(_ record: DiskIndex.Record) -> SharedTotals {
        SharedTotals(
            bytes: record.ownedBytes &+ record.foreignBytes, files: record.ownedFiles &+ record.foreignFiles,
            folders: record.has(DiskIndex.Flag.failedEntry) ? 0 : 1)
    }

    private func publishWhole(_ index: DiskIndex, cursor: UInt64, uncertain: Bool) throws {
        let records = index.records
        let count = records.count
        let namesLength = records.reduce(0) { $0 + Int($1.nameLength) }
        let tableCapacity = SnapshotLayout.tableCapacity(for: count)
        let layout = SnapshotLayout(
            count: count, namesLength: namesLength, tableCapacity: tableCapacity, logCapacity: Self.logCapacity)
        // The previous snapshot, for what changed. It stays readable until this one replaces it.
        let previousRegion = region
        let previousSlot = previousRegion.map { Int(mutx_load_relaxed($0.current) & 1) }
        let previous = previousRegion.flatMap { region in
            previousSlot.flatMap {
                SharedSnapshot(UnsafeRawPointer(region.slot($0)), capacity: region.slotCapacity)
            }
        }
        let previousKeys = keys
        var target: Region
        var slot: Int
        if let existing = region, layout.total <= existing.slotCapacity {
            target = existing
            slot = 1 - (previousSlot ?? 1)
        } else {
            target = try makeRegion(slotCapacity: layout.total + layout.total / 2)
            slot = 0
        }
        epoch += 1
        let start = begin(target, slot)
        let base = target.slot(slot)
        func array<T>(_ kind: SnapshotLayout.Array, _: T.Type) -> UnsafeMutablePointer<T> {
            base.advanced(by: layout.offsets[kind.rawValue]).assumingMemoryBound(to: T.self)
        }
        let totals = array(.totals, SharedTotals.self)
        let parents = array(.parent, Int32.self)
        let sizes = array(.size, UInt32.self)
        let changed = array(.changed, UInt32.self)
        let newest = array(.newest, Int64.self)
        let flags = array(.flags, UInt32.self)
        let entries = array(.entries, UInt32.self)
        let inodes = array(.inode, UInt64.self)
        let nameStarts = array(.nameStart, UInt32.self)
        let names = array(.names, UInt8.self)
        let table = array(.table, SharedSlot.self)

        states = [UInt64](repeating: 0, count: count)
        var newKeys = [UInt64](repeating: 0, count: count)
        var lengths = [UInt32](repeating: 0, count: count)
        var counts = [UInt32](repeating: 0, count: count)
        var position = 0
        index.names.withUnsafeBytes { pool in
            for item in 0..<count {
                let record = records[item]
                parents[item] = record.parent
                sizes[item] = record.size
                inodes[item] = record.inode
                nameStarts[item] = UInt32(position)
                let name = UnsafeRawBufferPointer(
                    rebasing: pool[Int(record.nameStart)..<Int(record.nameStart) + Int(record.nameLength)])
                if !name.isEmpty {
                    UnsafeMutableRawPointer(names + position).copyMemory(
                        from: name.baseAddress!, byteCount: name.count)
                }
                position += name.count
                totals[item] = Self.ownTotals(record)
                entries[item] = 1 &+ record.entries
                newest[item] = record.newest
                flags[item] = Self.own(record.flags)
                counts[item] = record.linkCount
                if record.parent < 0 {
                    let whole = PathHash.path(name)
                    states[item] = whole.state
                    lengths[item] = UInt32(whole.last)
                } else {
                    states[item] = PathHash.absorb(states[Int(record.parent)], name)
                    lengths[item] = UInt32(record.nameLength)
                }
                newKeys[item] = PathHash.key(states[item])
            }
        }
        nameStarts[count] = UInt32(position)
        for item in stride(from: count - 1, to: 0, by: -1) {
            let parent = Int(parents[item])
            guard parent >= 0 else { continue }
            totals[parent].bytes &+= totals[item].bytes
            totals[parent].files &+= totals[item].files
            totals[parent].folders &+= totals[item].folders
            entries[parent] &+= entries[item]
            newest[parent] = max(newest[parent], newest[item])
            flags[parent] |= Self.inherited(flags[item])
        }
        // Each hard-linked file once per subtree, as a walk of that subtree counts it.
        extra = [:]
        if !index.links.isEmpty {
            var groups = [UInt64: (bytes: Int64, records: [Int32])]()
            for item in 0..<count where records[item].linkCount > 0 {
                let record = records[item]
                for link in index.links[Int(record.linkStart)..<Int(record.linkStart + record.linkCount)] {
                    groups[link.inode, default: (link.bytes, [])].records.append(Int32(item))
                }
            }
            stamps = [Int32](repeating: -1, count: count)
            var group: Int32 = 0
            for (_, found) in groups {
                for record in found.records {
                    var current = record
                    while current >= 0 && stamps[Int(current)] != group {
                        stamps[Int(current)] = group
                        extra[current, default: (0, 0)].bytes &+= found.bytes
                        extra[current, default: (0, 0)].files &+= 1
                        current = parents[Int(current)]
                    }
                }
                group += 1
            }
            for (record, added) in extra {
                totals[Int(record)].bytes &+= added.bytes
                totals[Int(record)].files &+= added.files
            }
        }
        // The lookup table.
        memset(table, 0, tableCapacity * MemoryLayout<SharedSlot>.stride)
        for item in 0..<count {
            let key = newKeys[item]
            var probe = Int(truncatingIfNeeded: key.multipliedFullWidth(by: UInt64(tableCapacity)).high)
            while table[probe].key != 0 {
                probe += 1
                if probe == tableCapacity { probe = 0 }
            }
            table[probe] = SharedSlot(key: key, index: UInt32(item), nameLength: lengths[item])
        }
        // What changed since the previous snapshot, with ancestors following their descendants.
        let generation32 = UInt32(truncatingIfNeeded: generation)
        var existed = [Bool](repeating: false, count: count)
        for item in 0..<count {
            guard let previous, let old = previous.find(newKeys[item], Int(lengths[item])) else {
                changed[item] = generation32
                let parent = Int(parents[item])
                // A new subtree is logged at its top only.
                if previous != nil, parent >= 0, existed[parent] {
                    appendLog(newKeys[item], before: 0, after: totals[item].bytes)
                }
                continue
            }
            existed[item] = true
            let before = previous.totals[Int(old)]
            if before == totals[item] {
                changed[item] = previous.changed[Int(old)]
            } else {
                changed[item] = generation32
                appendLog(newKeys[item], before: before.bytes, after: totals[item].bytes)
            }
        }
        for item in stride(from: count - 1, to: 0, by: -1) where changed[item] == generation32 {
            let parent = Int(parents[item])
            if parent >= 0 { changed[parent] = generation32 }
        }
        func present(_ key: UInt64) -> Bool {
            var probe = Int(truncatingIfNeeded: key.multipliedFullWidth(by: UInt64(tableCapacity)).high)
            while table[probe].key != 0 {
                if table[probe].key == key { return true }
                probe += 1
                if probe == tableCapacity { probe = 0 }
            }
            return false
        }
        if let previous, previousKeys.count == previous.count {
            for old in 0..<previous.count where !present(previousKeys[old]) {
                let parent = Int(previous.parents[old])
                if parent >= 0 && present(previousKeys[parent]) {
                    appendLog(previousKeys[old], before: previous.totals[old].bytes, after: 0)
                }
            }
        }
        writeLog(into: base, layout: layout, from: 0)
        writeHeader(
            base, count: count, layout: layout, namesLength: namesLength, cursor: cursor, uncertain: uncertain,
            roots: index.rootRecords.compactMap { $0 })
        finish(target, slot, start)
        keys = newKeys
        lastLengths = lengths
        linkCounts = counts
        slotEpoch[slot] = epoch
        dirty[slot] = []
        logWritten[slot] = logTotal
        if target !== previousRegion {
            // Readers find the new object through the pointer, then the old one is retired.
            region = target
            slotEpoch[1 - slot] = -1
            try SharedPointer(name: target.name, pid: getpid(), user: geteuid()).write(pointerFile)
            report([:])
            if let previousRegion {
                mutx_store_release(
                    previousRegion.current, mutx_load_relaxed(previousRegion.current) | SharedLayout.retired)
                shm_unlink(previousRegion.name)
            }
        }
    }

    private func publishChanges(
        _ index: DiskIndex, touched: Set<Int32>, region: Region, cursor: UInt64, uncertain: Bool
    ) throws {
        let records = index.records
        let count = records.count
        let active = Int(mutx_load_relaxed(region.current) & 1)
        let slot = 1 - active
        guard
            let current = SharedSnapshot(UnsafeRawPointer(region.slot(active)), capacity: region.slotCapacity),
            current.count == count
        else {
            try publishWhole(index, cursor: cursor, uncertain: uncertain)
            return
        }
        let layout = SnapshotLayout(
            count: count, namesLength: current.namesLength, tableCapacity: current.tableCapacity,
            logCapacity: Self.logCapacity)
        let start = begin(region, slot)
        let base = region.slot(slot)
        if slotEpoch[slot] != epoch {
            // The slot holds an older structure: copy the current snapshot over it first.
            base.copyMemory(from: UnsafeRawPointer(region.slot(active)), byteCount: layout.total)
            slotEpoch[slot] = epoch
            dirty[slot] = []
            logWritten[slot] = logWritten[active]
        }
        func array<T>(_ kind: SnapshotLayout.Array, _: T.Type) -> UnsafeMutablePointer<T> {
            base.advanced(by: layout.offsets[kind.rawValue]).assumingMemoryBound(to: T.self)
        }
        let totals = array(.totals, SharedTotals.self)
        let changed = array(.changed, UInt32.self)
        let newest = array(.newest, Int64.self)
        let flags = array(.flags, UInt32.self)
        let entries = array(.entries, UInt32.self)

        var affected = Set<Int32>()
        for folder in touched {
            var item = folder
            while item >= 0 && affected.insert(item).inserted { item = current.parents[Int(item)] }
        }
        struct Values {
            var totals: SharedTotals
            var entries: UInt32
            var newest: Int64
            var flags: UInt32
        }
        var fresh = [Int32: Values]()
        let generation32 = UInt32(truncatingIfNeeded: generation)
        // Children come after their parent, so descending order computes every child first.
        for item in affected.sorted(by: >) {
            let record = records[Int(item)]
            var values = Values(
                totals: Self.ownTotals(record), entries: 1 &+ record.entries, newest: record.newest,
                flags: Self.own(record.flags))
            for child in current.children(item) {
                let known =
                    fresh[child]
                    ?? Values(
                        totals: current.totals[Int(child)], entries: current.entries[Int(child)],
                        newest: current.newest[Int(child)], flags: current.flags[Int(child)])
                let linked = fresh[child] == nil ? extra[child] : nil
                values.totals.bytes &+= known.totals.bytes &- (linked?.bytes ?? 0)
                values.totals.files &+= known.totals.files &- (linked?.files ?? 0)
                values.totals.folders &+= known.totals.folders
                values.entries &+= known.entries
                values.newest = max(values.newest, known.newest)
                values.flags |= Self.inherited(known.flags)
            }
            // Stored without this subtree's own hard-link share, so a parent can sum it like any other child.
            fresh[item] = values
        }
        for (item, var values) in fresh {
            if let linked = extra[item] {
                values.totals.bytes &+= linked.bytes
                values.totals.files &+= linked.files
            }
            fresh[item] = values
        }
        for item in dirty[slot] where fresh[item] == nil && Int(item) < count {
            totals[Int(item)] = current.totals[Int(item)]
            entries[Int(item)] = current.entries[Int(item)]
            newest[Int(item)] = current.newest[Int(item)]
            flags[Int(item)] = current.flags[Int(item)]
            changed[Int(item)] = current.changed[Int(item)]
        }
        for (item, values) in fresh {
            let position = Int(item)
            let before = current.totals[position]
            totals[position] = values.totals
            entries[position] = values.entries
            newest[position] = values.newest
            flags[position] = values.flags
            if before == values.totals {
                changed[position] = current.changed[position]
            } else {
                changed[position] = generation32
                appendLog(keys[position], before: before.bytes, after: values.totals.bytes)
            }
        }
        writeLog(into: base, layout: layout, from: logWritten[slot])
        writeHeader(
            base, count: count, layout: layout, namesLength: current.namesLength, cursor: cursor,
            uncertain: uncertain, roots: current.roots)
        finish(region, slot, start)
        dirty[slot] = []
        dirty[active].formUnion(affected)
        logWritten[slot] = logTotal
    }
}

private final class NameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}
