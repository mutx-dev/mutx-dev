import Darwin
import Foundation

/// What the disk index covers: home (one file system), `$TMPDIR` and `/private/tmp`, then the rest of the Data
/// volume, the same places Coverage measures. Temporary roots hold other users' files too, so there only the person's
/// own folders are opened. A root met inside another root is walked on its own, never as part of it, so `/Users`
/// leaves out home and `/private` leaves out both temporary folders: every folder is counted once.
package struct DiskIndexScope: Sendable, Equatable {
    package struct Root: Sendable, Equatable {
        package let path: String
        /// Folders of other users are recorded but never opened.
        package let ownedOnly: Bool
    }

    package let roots: [Root]
    /// Without it, folders whose reading would show a privacy prompt are recorded as skipped and never opened.
    package let fullDiskAccess: Bool
    let skipped: Set<String>
    let skippedExtensions: [String]

    /// `system` lists the Data volume's other roots; nil means `dataVolumeRoots()`. Deeper roots come first, so a
    /// path is always found under the closest root that holds it.
    package init(home: URL, temporary: URL, shared: URL, fullDiskAccess: Bool, system: [String]? = nil) {
        let home = StorageLocation.physical(home).path
        let first = [
            Root(path: home, ownedOnly: false),
            Root(path: StorageLocation.physical(temporary).path, ownedOnly: true),
            Root(path: StorageLocation.physical(shared).path, ownedOnly: true),
        ]
        let depth = { (path: String) in path.utf8.count { $0 == 47 } }
        var seen = Set(first.map(\.path))
        let others = (system ?? Self.dataVolumeRoots()).filter { seen.insert($0).inserted }
            .enumerated().sorted { (depth($1.element), $0.offset) < (depth($0.element), $1.offset) }
            .map { Root(path: $0.element, ownedOnly: false) }
        roots = first + others
        self.fullDiskAccess = fullDiskAccess
        skipped = fullDiskAccess ? [] : Set(CoverageReport.promptingFolders.map { home + "/" + $0 })
        skippedExtensions = fullDiskAccess ? [] : CoverageReport.promptingExtensions
    }

    /// Home and the temporary folders, which is all the app's Storage check measures.
    package static func storage(fullDiskAccess: Bool) -> Self {
        Self(
            home: FileManager.default.homeDirectoryForCurrentUser,
            temporary: FileManager.default.temporaryDirectory, shared: URL(filePath: "/private/tmp"),
            fullDiskAccess: fullDiskAccess, system: [])
    }

    /// One folder and everything in it, under its own index file: `mutx --index --scope` times the index against
    /// other tools on the same tree.
    package init(root: URL, fullDiskAccess: Bool) {
        roots = [Root(path: StorageLocation.physical(root).path, ownedOnly: false)]
        self.fullDiskAccess = fullDiskAccess
        let home = StorageLocation.physical(FileManager.default.homeDirectoryForCurrentUser).path
        skipped = fullDiskAccess ? [] : Set(CoverageReport.promptingFolders.map { home + "/" + $0 })
        skippedExtensions = fullDiskAccess ? [] : CoverageReport.promptingExtensions
    }

    /// Roots strictly inside `path`, also through the Data volume's own path. Each is walked on its own, so what
    /// the index records under `path` leaves them out.
    package static func nested(in path: String, roots: some Sequence<String>) -> [String] {
        let inside = path == "/" ? "/" : path + "/"
        return roots.filter { $0.hasPrefix(inside) || ("/System/Volumes/Data" + $0).hasPrefix(inside) }
    }

    /// Names the scope's files: a hash of the index format, Full Disk Access and every root.
    package var key: String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        func add(_ bytes: some Sequence<UInt8>) {
            for byte in bytes { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        }
        add("\(DiskIndex.version).\(MemoryLayout<DiskIndex.Record>.stride).\(fullDiskAccess)".utf8)
        for root in roots { add("\0\(root.ownedOnly)\0\(root.path)".utf8) }
        let hex = String(hash, radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }

    /// Roots after home and the temporary folders: where the Data volume shows at the top of the file system, as
    /// macOS lists it in `/usr/share/firmlinks` (`/Applications`, `/Library`, `/Users`, `/opt`, `/private`,
    /// `/usr/local` and a few more), then the volume itself, for what only it shows, such as Spotlight's store and
    /// FSEvents history. Only folders that exist, so a missing one never looks unreadable.
    package static func dataVolumeRoots(firmlinks: String = "/usr/share/firmlinks") -> [String] {
        let listed = (try? String(contentsOfFile: firmlinks, encoding: .utf8))?.split(separator: "\n")
            .compactMap {
                $0.split(separator: "\t").first.map(String.init)
            }.filter { $0.hasPrefix("/") }
        let fallback = ["/Applications", "/Library", "/Users", "/opt", "/private", "/usr/local"]
        return ((listed ?? fallback) + ["/System/Volumes/Data"]).filter { path in
            var info = stat()
            return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
        }
    }
}

/// One record per folder of the scope's roots: identity, parent, name, the allocated bytes, count and newest dates
/// of its direct files, and whether it could be read. Subtree totals are sums over a record's range: records are
/// kept in depth-first order, so a folder's subtree is the `size` records starting at it.
///
/// Built by a parallel walk (`build`), brought up to date with `apply` from FSEvents changes, saved and loaded with
/// `save` and `load`. Holds paths, sizes, dates and file identities, never contents. Only finding and reporting read
/// it; acting always measures the disk itself.
///
/// Reads may run concurrently with each other, never with `apply`.
package final class DiskIndex: @unchecked Sendable {
    /// The index of the survey running in this task, if any. Bound only while rules search.
    @TaskLocal package static var current: DiskIndex?
    /// The resident indexer's own index, bound while it answers a request, so `open` hands it out instead of
    /// loading the saved file.
    @TaskLocal package static var resident: DiskIndex?

    /// 88 bytes. Times are nanoseconds since 1970.
    struct Record {
        var inode: UInt64 = 0
        /// Newest max(mtime, ctime) of any direct entry, files, links and subfolders alike.
        var newest: Int64 = .min
        /// Newest mtime of the person's own single-link regular files.
        var modified: Int64 = .min
        /// Allocated bytes of single-link regular files, owned by the person or not.
        var ownedBytes: Int64 = 0
        var foreignBytes: Int64 = 0
        var parent: Int32 = -1
        /// Records in this folder's subtree, itself included.
        var size: UInt32 = 1
        var nameStart: UInt32 = 0
        /// Direct regular files with more than one link, in `links`.
        var linkStart: UInt32 = 0
        var linkCount: UInt32 = 0
        /// Bytes of the person's own single-link files by modification hour, in `hours`.
        var hourStart: UInt32 = 0
        var hourCount: UInt32 = 0
        var ownedFiles: UInt32 = 0
        var foreignFiles: UInt32 = 0
        /// Direct entries of every kind.
        var entries: UInt32 = 0
        var flags: UInt32 = 0
        var nameLength: UInt16 = 0
        /// The errno that made it unreadable.
        var error: UInt16 = 0

        func has(_ flag: UInt32) -> Bool { flags & flag != 0 }
    }

    /// A regular file with more than one hard link, counted once by whoever reads the index.
    struct Link {
        var inode: UInt64
        var bytes: Int64
        var modified: Int64
        var owned: UInt64
    }

    struct Hour {
        var hour: Int64
        var bytes: Int64
    }

    enum Flag {
        /// The folder belongs to the person.
        static let owned: UInt32 = 1 << 0
        /// Opening or listing it failed; `error` says why. A listing that failed part way keeps what it read.
        static let unreadable: UInt32 = 1 << 1
        /// An entry whose attributes couldn't be read, of unknown kind.
        static let failedEntry: UInt32 = 1 << 2
        /// Never opened: reading it would show a privacy prompt.
        static let skipped: UInt32 = 1 << 3
        /// Never opened: cloud-only, and opening would download it.
        static let dataless: UInt32 = 1 << 4
        /// Never opened: more than `depthLimit` levels below its root.
        static let deep: UInt32 = 1 << 5
        /// Never opened: another user's folder in a temporary root.
        static let unwalked: UInt32 = 1 << 6
        /// A direct entry's name protects whatever contains it (`TidyPolicy.keeps`).
        static let keep: UInt32 = 1 << 7
        /// A direct entry is named `.git`.
        static let git: UInt32 = 1 << 8
        /// Repository markers among direct entries: a `.git` folder or file, a `HEAD` file, `objects` and `refs`
        /// folders.
        static let markerGit: UInt32 = 1 << 9
        static let markerHead: UInt32 = 1 << 10
        static let markerObjects: UInt32 = 1 << 11
        static let markerRefs: UInt32 = 1 << 12
        /// A direct entry's name couldn't be read.
        static let unnamed: UInt32 = 1 << 13
        /// Dropped by `apply`; gone after the next compaction. Never saved.
        static let removed: UInt32 = 1 << 14
        /// With `unreadable`: it couldn't even be opened, so nothing in it was read.
        static let refused: UInt32 = 1 << 15

        /// Kinds of records that were never opened.
        static let unopened = failedEntry | skipped | dataless | deep | unwalked
    }

    static let depthLimit = 256
    /// Measured again from scratch once a day, so a change FSEvents can't attribute to a folder never lasts: a hard
    /// link made elsewhere to a file counted earlier changes only that file's ctime.
    static let lifetime: TimeInterval = 24 * 3600

    /// The saved index of `scope`. One file per scope and format, so builds that index different folders, or the
    /// same folders with and without Full Disk Access, keep files of their own instead of rebuilding over each
    /// other's.
    package static func fileName(for scope: DiskIndexScope) -> String { "disk-index-\(scope.key).bin" }

    let scope: DiskIndexScope
    /// The FSEvents database of the roots' volume.
    package internal(set) var volume: String
    /// Every change after this event id is still to be applied.
    package internal(set) var cursor: UInt64
    /// When the cold walk this index started from began.
    package internal(set) var created: Date
    /// Device and inode of each root when it was walked, zero when it couldn't be opened.
    var rootKeys: [DiskKey?]
    var records: [Record] = []
    var names: [UInt8] = []
    var links: [Link] = []
    var hours: [Hour] = []
    /// Record of each scope root, nil when it has none.
    private(set) var rootRecords: [Int32?] = []
    /// Link and hour entries that folders read again replaced. Until `compact` drops them, records keep their
    /// order and ranges, so reads are unaffected; only saving needs them gone.
    private(set) var garbage = 0
    /// Records marked removed since the index was created, so `apply` can tell a change of structure.
    private var removals = 0

    init(scope: DiskIndexScope, volume: String, cursor: UInt64, created: Date) {
        self.scope = scope
        self.volume = volume
        self.cursor = cursor
        self.created = created
        rootKeys = scope.roots.map { _ in nil }
    }

    package var directories: Int { records.count }

    // MARK: Names and paths

    func name(_ index: Int32) -> String {
        let record = records[Int(index)]
        let start = Int(record.nameStart)
        return String(decoding: names[start..<start + Int(record.nameLength)], as: UTF8.self)
    }

    func path(_ index: Int32) -> String {
        var chain = [Int32]()
        var current = index
        while current >= 0 {
            chain.append(current)
            current = records[Int(current)].parent
        }
        var bytes = [UInt8]()
        for (position, item) in chain.reversed().enumerated() {
            if position > 0 { bytes.append(UInt8(ascii: "/")) }
            let record = records[Int(item)]
            let start = Int(record.nameStart)
            bytes += names[start..<start + Int(record.nameLength)]
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    func depth(_ index: Int32) -> Int {
        var depth = 0
        var current = records[Int(index)].parent
        while current >= 0 {
            depth += 1
            current = records[Int(current)].parent
        }
        return depth
    }

    /// The root of the scope a record belongs to.
    func root(of index: Int32) -> Int? {
        var current = index
        while records[Int(current)].parent >= 0 { current = records[Int(current)].parent }
        return rootRecords.firstIndex(of: current)
    }

    /// Direct children of a record, in a compacted index.
    func children(_ index: Int32) -> [Int32] {
        var children = [Int32]()
        var position = Int(index) + 1
        let end = Int(index) + Int(records[Int(index)].size)
        while position < end {
            children.append(Int32(position))
            position += Int(records[position].size)
        }
        return children
    }

    enum Place: Equatable {
        /// The folder's own record.
        case exact(Int32)
        /// The deepest recorded folder above the path; the rest isn't recorded.
        case within(Int32)
        case outside
    }

    /// Where `path` falls, by the names FSEvents and the walk report. Names that differ only in case or Unicode
    /// normalization match too, as on APFS.
    func locate(_ path: String) -> Place {
        for (position, root) in scope.roots.enumerated() {
            guard let record = rootRecords[position] else { continue }
            if path == root.path { return .exact(record) }
            guard path.hasPrefix(root.path + "/") else { continue }
            var current = record
            for component in path.dropFirst(root.path.utf8.count + 1).split(separator: "/") {
                guard !records[Int(current)].has(Flag.unopened),
                    let child = child(of: current, named: component)
                else { return .within(current) }
                current = child
            }
            return .exact(current)
        }
        return .outside
    }

    private func child(of parent: Int32, named component: Substring) -> Int32? {
        let wanted = Array(component.utf8)
        let ascii = wanted.allSatisfy { $0 < 0x80 }
        return records.withUnsafeBufferPointer { records in
            names.withUnsafeBufferPointer { names in
                func name(_ record: Record) -> UnsafeBufferPointer<UInt8> {
                    let start = Int(record.nameStart)
                    return UnsafeBufferPointer(rebasing: names[start..<start + Int(record.nameLength)])
                }
                let end = Int(parent) + Int(records[Int(parent)].size)
                var position = Int(parent) + 1
                while position < end {
                    let record = records[position]
                    if !record.has(Flag.removed), name(record).elementsEqual(wanted) { return Int32(position) }
                    position += Int(record.size)
                }
                // APFS ignores case and Unicode normalization; rare, so only after an exact miss, and for plain
                // ASCII names without building strings.
                let folded = ascii ? "" : SurveyCache.fold(String(component))
                position = Int(parent) + 1
                while position < end {
                    let record = records[position]
                    defer { position += Int(record.size) }
                    guard !record.has(Flag.removed) else { continue }
                    let candidate = name(record)
                    if ascii {
                        guard candidate.count == wanted.count else { continue }
                        if zip(candidate, wanted).allSatisfy({ Self.lower($0) == Self.lower($1) }) {
                            return Int32(position)
                        }
                    } else if SurveyCache.fold(String(decoding: candidate, as: UTF8.self)) == folded {
                        return Int32(position)
                    }
                }
                return nil
            }
        }
    }

    private static func lower(_ byte: UInt8) -> UInt8 { byte >= 65 && byte <= 90 ? byte + 32 : byte }

    // MARK: Compaction

    /// Puts live records in depth-first order from the roots, drops removed ones and anything not reachable, and
    /// recomputes subtree sizes and the link and hour ranges.
    func compact() {
        let (order, newRoots) = depthFirstOrder()
        let count = records.count
        var position = [Int32](repeating: -1, count: count)
        for (new, old) in order.enumerated() { position[Int(old)] = Int32(new) }
        var newRecords = [Record]()
        newRecords.reserveCapacity(order.count)
        var newNames = [UInt8]()
        newNames.reserveCapacity(names.count)
        var newLinks = [Link]()
        newLinks.reserveCapacity(links.count)
        var newHours = [Hour]()
        newHours.reserveCapacity(hours.count)
        for old in order {
            var record = records[Int(old)]
            record.parent = record.parent >= 0 ? position[Int(record.parent)] : -1
            record.size = 1
            let nameStart = Int(record.nameStart)
            record.nameStart = UInt32(newNames.count)
            newNames += names[nameStart..<nameStart + Int(record.nameLength)]
            let linkStart = Int(record.linkStart)
            record.linkStart = UInt32(newLinks.count)
            newLinks += links[linkStart..<linkStart + Int(record.linkCount)]
            let hourStart = Int(record.hourStart)
            record.hourStart = UInt32(newHours.count)
            newHours += hours[hourStart..<hourStart + Int(record.hourCount)]
            newRecords.append(record)
        }
        for index in stride(from: newRecords.count - 1, through: 0, by: -1) {
            let parent = Int(newRecords[index].parent)
            if parent >= 0 { newRecords[parent].size += newRecords[index].size }
        }
        records = newRecords
        names = newNames
        links = newLinks
        hours = newHours
        rootRecords = newRoots
        garbage = 0
    }

    /// Live records in depth-first order from the roots, and each root's new position. Its child lists are freed
    /// before `compact` allocates the new arrays.
    private func depthFirstOrder() -> (order: [Int32], roots: [Int32?]) {
        let count = records.count
        var childCount = [Int32](repeating: 0, count: count + 1)
        for record in records where record.parent >= 0 && !record.has(Flag.removed) {
            childCount[Int(record.parent)] += 1
        }
        var childStart = [Int32](repeating: 0, count: count + 1)
        for index in 0..<count { childStart[index + 1] = childStart[index] + childCount[index] }
        var fill = childStart
        var childList = [Int32](repeating: 0, count: Int(childStart[count]))
        for (index, record) in records.enumerated() where record.parent >= 0 && !record.has(Flag.removed) {
            let parent = Int(record.parent)
            childList[Int(fill[parent])] = Int32(index)
            fill[parent] += 1
        }
        var order = [Int32]()
        order.reserveCapacity(count)
        var newRoots = [Int32?](repeating: nil, count: scope.roots.count)
        var stack = [Int32]()
        var tops = [String: Int32]()
        for (index, record) in records.enumerated() where record.parent < 0 && !record.has(Flag.removed) {
            tops[name(Int32(index))] = Int32(index)
        }
        for (position, root) in scope.roots.enumerated() {
            guard let root = tops.removeValue(forKey: root.path) else { continue }
            newRoots[position] = Int32(order.count)
            stack.append(root)
            while let item = stack.popLast() {
                order.append(item)
                let start = Int(childStart[Int(item)])
                let end = Int(childStart[Int(item) + 1])
                // Reversed, so children come out in the order they were recorded.
                var child = end - 1
                while child >= start {
                    if !records[Int(childList[child])].has(Flag.removed) { stack.append(childList[child]) }
                    child -= 1
                }
            }
        }
        return (order, newRoots)
    }

    /// Compacts only when replaced link and hour entries are left, keeping every record where it is.
    package func compactIfNeeded() {
        if garbage > 0 { compact() }
    }

    /// Notes link and hour entries a folder read again no longer uses, compacting once they pile up.
    func discard(_ count: Int) {
        garbage += count
        if garbage > max(65_536, (links.count + hours.count) / 4) { compact() }
    }

    /// How many records have been marked removed, to tell whether `apply` changed the index's structure.
    var removalCount: Int { removals }

    /// Finds the roots' records again after loading a compacted index.
    func findRoots() {
        rootRecords = scope.roots.map { root in
            var index = 0
            while index < records.count {
                if records[index].parent < 0 && name(Int32(index)) == root.path { return Int32(index) }
                index += Int(records[index].size)
            }
            return nil
        }
    }

    /// Marks a record and everything below it removed. Only on a compacted index, before records are appended.
    func remove(_ index: Int32) {
        let start = Int(index)
        removals += 1
        for item in start..<start + Int(records[start].size) { records[item].flags |= Flag.removed }
    }

    // MARK: Queries

    /// What a walk of `url` would report, from the index, or nil when the index can't say: the path isn't a
    /// recorded folder, is reached through a link, or holds something the index never opened that a walk would.
    func walk(_ url: URL, limit: Int) -> TreeWalk? {
        let path = url.path
        guard path.hasPrefix("/"), case .exact(let index) = locate(path) else { return nil }
        let top = records[Int(index)]
        guard !top.has(Flag.unopened), !top.has(Flag.unreadable),
            DiskIndexScope.nested(in: path, roots: scope.roots.map(\.path)).isEmpty
        else { return nil }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_ino == top.inode, info.st_mode & S_IFMT == S_IFDIR,
            let resolved = realpath(path, nil)
        else { return nil }
        defer { free(resolved) }
        guard String(cString: resolved) == path else { return nil }
        var walk = TreeWalk()
        var newest = max(PathIdentity(info).modified, PathIdentity(info).changed)
        var seen = Set<UInt64>()
        let end = Int(index) + Int(top.size)
        walk.entries = Int(top.size)
        for item in Int(index)..<end {
            let record = records[item]
            if item > Int(index) {
                if record.has(Flag.skipped | Flag.deep | Flag.unwalked) { return nil }
                if record.has(Flag.failedEntry) {
                    walk.complete = false
                    continue
                }
                if record.has(Flag.dataless) {
                    walk.dataless = true
                    continue
                }
            }
            if record.has(Flag.unnamed) { return nil }
            if record.has(Flag.unreadable) { walk.complete = false }
            if record.has(Flag.keep) { walk.kept = true }
            if record.has(Flag.git) { walk.checkout = true }
            walk.bytes &+= record.ownedBytes &+ record.foreignBytes
            walk.files += Int(record.ownedFiles) + Int(record.foreignFiles)
            walk.entries += Int(record.entries)
            newest = max(newest, record.newest)
            for link in links[Int(record.linkStart)..<Int(record.linkStart + record.linkCount)]
            where seen.insert(link.inode).inserted {
                walk.bytes &+= link.bytes
                walk.files += 1
            }
        }
        guard walk.entries <= limit else { return nil }
        let seconds = newest >= 0 ? newest / 1_000_000_000 : (newest + 1) / 1_000_000_000 - 1
        walk.newestSeconds = Int(seconds)
        walk.newestNanoseconds = Int(newest - seconds * 1_000_000_000)
        return walk
    }

    /// Bytes and files of the folder at `path` and everything below it, as a walk would count them.
    package func subtree(_ path: String) -> (bytes: Int64, files: Int, complete: Bool)? {
        walk(URL(filePath: path), limit: .max).map { ($0.bytes, $0.files, $0.complete) }
    }

    /// A folder whose direct numbers differ between two indexes of the same roots, for checking one against a cold
    /// walk. Nil numbers mean the folder isn't recorded on that side.
    package struct Difference: Sendable {
        package let path: String
        package let bytes: Int64?
        package let otherBytes: Int64?
        package let files: Int?
        package let otherFiles: Int?
    }

    /// Folders whose direct bytes, files or readability differ from `other`, largest byte difference first.
    package func differences(from other: DiskIndex) -> [Difference] {
        func table(_ index: DiskIndex) -> [String: (Int64, Int, UInt32)] {
            var table = [String: (Int64, Int, UInt32)](minimumCapacity: index.records.count)
            var paths = [String]()
            for (position, record) in index.records.enumerated() {
                let path =
                    record.parent < 0
                    ? index.name(Int32(position))
                    : paths[Int(record.parent)] + "/" + index.name(Int32(position))
                paths.append(path)
                let links = index.links[Int(record.linkStart)..<Int(record.linkStart + record.linkCount)]
                table[path] = (
                    record.ownedBytes + record.foreignBytes + links.reduce(0) { $0 + $1.bytes },
                    Int(record.ownedFiles + record.foreignFiles) + links.count,
                    record.flags & (Flag.unreadable | Flag.unopened)
                )
            }
            return table
        }
        let mine = table(self)
        let theirs = table(other)
        var found = [Difference]()
        for path in Set(mine.keys).union(theirs.keys) {
            let a = mine[path]
            let b = theirs[path]
            if let a, let b, a == b { continue }
            found.append(Difference(path: path, bytes: a?.0, otherBytes: b?.0, files: a?.1, otherFiles: b?.1))
        }
        return found.sorted {
            abs(($0.bytes ?? 0) - ($0.otherBytes ?? 0)) > abs(($1.bytes ?? 0) - ($1.otherBytes ?? 0))
        }
    }

    /// Allocated bytes of everything recorded, each hard-linked file once.
    package var bytes: Int64 {
        var total: Int64 = 0
        var seen = Set<UInt64>()
        for record in records {
            total &+= record.ownedBytes &+ record.foreignBytes
            // A small replay appends replacement links without compacting the old ranges.
            guard record.linkCount > 0 else { continue }
            for link in links[Int(record.linkStart)..<Int(record.linkStart + record.linkCount)]
            where seen.insert(link.inode).inserted {
                total &+= link.bytes
            }
        }
        return total
    }

    var activeLinkCount: Int {
        guard garbage > 0, !links.isEmpty else { return links.count }
        return records.reduce(0) { $0 + Int($1.linkCount) }
    }
}

extension Int64 {
    /// A nanosecond time as a `Date`, the same value `modifiedDate` gives for the seconds and nanoseconds.
    var nanosecondDate: Date {
        let seconds = self >= 0 ? self / 1_000_000_000 : (self + 1) / 1_000_000_000 - 1
        return Date(
            timeIntervalSince1970: Double(seconds) + Double(self - seconds * 1_000_000_000) / 1e9)
    }
}
