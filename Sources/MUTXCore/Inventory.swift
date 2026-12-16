import Darwin
import Foundation

public enum InventoryScope: Hashable, Sendable {
    case recursive
    /// Shell filename patterns, applied to direct regular files only.
    case shallow([String])
}

public enum InventoryReview: Hashable, Sendable {
    case none, captures, logs, automationCaptures
}

public struct InventoryRoot: Identifiable, Hashable, Sendable {
    public let id: String
    public let url: URL
    public let scope: InventoryScope
    public let review: InventoryReview
    public let groupBuilds: Bool
    /// Also total the direct children by name family, for shared temporary folders.
    public let families: Bool
    /// Names of folders that macOS denies to every app wherever they are in the root, such as `TemporaryItems` in
    /// `$TMPDIR` and in each `$TMPDIR/<bundle id>`. A denied folder of such a name is listed as not measured instead
    /// of making the whole root incomplete.
    public let protectedNames: Set<String>

    public init(
        id: String, url: URL, scope: InventoryScope = .recursive,
        review: InventoryReview = .none, groupBuilds: Bool = false, families: Bool = false,
        protectedNames: Set<String> = []
    ) {
        self.id = id
        self.url = url
        self.scope = scope
        self.review = review
        self.groupBuilds = groupBuilds
        self.families = families
        self.protectedNames = protectedNames
    }
}

public struct InventoryItem: Identifiable, Hashable, Sendable, Codable {
    public var id: String { url.path }
    public let url: URL
    public let bytes: Int64
    public let fileCount: Int
    public let lastModified: Date?
    public let isDirectory: Bool
}

/// Direct children of a root whose names share a generated pattern, such as `archon-*` or `TemporaryDirectory.*`.
public struct InventoryFamily: Identifiable, Hashable, Sendable, Codable {
    public var id: String { name }
    /// A member's own name when it has no siblings in the family.
    public let name: String
    public let members: Int
    public let bytes: Int64
    public let fileCount: Int
    public let lastModified: Date?
}

public struct InventorySummary: Identifiable, Sendable {
    public var id: String { root.id }
    public let root: InventoryRoot
    public fileprivate(set) var bytes: Int64 = 0
    public fileprivate(set) var fileCount = 0
    public fileprivate(set) var lastModified: Date?
    /// UTC hour starts. This is the age distribution of surviving files, not growth.
    public fileprivate(set) var buckets: [Date: Int64] = [:]
    public fileprivate(set) var children: [InventoryItem] = []
    public fileprivate(set) var buildGroups: [InventoryItem] = []
    public fileprivate(set) var buildBytes: Int64 = 0
    public fileprivate(set) var candidates: [InventoryCandidate] = []
    public fileprivate(set) var candidateCount = 0
    public fileprivate(set) var candidateBytes: Int64 = 0
    public fileprivate(set) var childrenTruncated = false
    public fileprivate(set) var buildGroupsTruncated = false
    public fileprivate(set) var candidatesTruncated = false
    /// Largest name families among direct children, for roots that ask for them.
    public fileprivate(set) var families: [InventoryFamily] = []
    /// Folders named in `root.protectedNames` that macOS refused to read, at most 100. They don't make the summary
    /// incomplete.
    public fileprivate(set) var protected: [String] = []
    public fileprivate(set) var issues: [String] = []
    public fileprivate(set) var missing = false
    public var isComplete: Bool { !missing && issues.isEmpty }

    fileprivate mutating func record(_ issue: String) {
        if issues.count < 6 && !issues.contains(issue) { issues.append(issue) }
    }
}

extension InventorySummary {
    /// What a later launch shows while its first scan runs: totals, the age histogram and the largest entries the
    /// app already lists. Review candidates are left out because review always needs a fresh measurement.
    public struct Stored: Codable, Sendable {
        let bytes: Int64
        let fileCount: Int
        let lastModified: Date?
        /// Hours since 1970 and the bytes last modified in each. Hours older than a week are folded into UTC days.
        let hours: [Int]
        let hourBytes: [Int64]
        let children: [InventoryItem]
        let childrenTruncated: Bool
        let buildGroups: [InventoryItem]
        let buildGroupsTruncated: Bool
        let buildBytes: Int64
        let families: [InventoryFamily]
        let protected: [String]
        let issues: [String]
        let missing: Bool
    }

    public func stored(limit: Int = 50, now: Date) -> Stored {
        let recent = Int((now.timeIntervalSince1970 / 3600).rounded(.down)) - 8 * 24
        var folded = [Int: Int64]()
        for (date, bytes) in buckets {
            let hour = Int((date.timeIntervalSince1970 / 3600).rounded(.down))
            folded[hour >= recent ? hour : hour - ((hour % 24) + 24) % 24, default: 0] += bytes
        }
        let hours = folded.keys.sorted()
        return Stored(
            bytes: bytes, fileCount: fileCount, lastModified: lastModified, hours: hours,
            hourBytes: hours.map { folded[$0] ?? 0 }, children: Array(children.prefix(limit)),
            childrenTruncated: childrenTruncated || children.count > limit,
            buildGroups: Array(buildGroups.prefix(limit)),
            buildGroupsTruncated: buildGroupsTruncated || buildGroups.count > limit, buildBytes: buildBytes,
            families: Array(families.prefix(limit)), protected: protected, issues: issues, missing: missing)
    }

    public init(root: InventoryRoot, stored: Stored) {
        self.init(root: root)
        bytes = stored.bytes
        fileCount = stored.fileCount
        lastModified = stored.lastModified
        buckets = Dictionary(
            zip(stored.hours, stored.hourBytes).map { (Date(timeIntervalSince1970: Double($0) * 3600), $1) },
            uniquingKeysWith: +)
        children = stored.children
        childrenTruncated = stored.childrenTruncated
        buildGroups = stored.buildGroups
        buildGroupsTruncated = stored.buildGroupsTruncated
        buildBytes = stored.buildBytes
        families = stored.families
        protected = stored.protected
        issues = stored.issues
        missing = stored.missing
    }
}

public struct InventoryProgress: Sendable {
    /// The earliest root still being measured.
    public let root: String
    /// Measured so far in that root. Hard-linked files are added when the root finishes.
    public let bytes: Int64
    public let entries: Int
    /// Roots delivered so far, in any order.
    public let finished: Int
    public let total: Int
}

public enum Inventory {
    /// One walker per core. Directory listing is kernel-bound and mostly waits on metadata, so on a 10-core Mac
    /// under load 10 walkers indexed a large tree about 12% faster than 8. Past about 12, kernel time climbs for
    /// nothing, and on very wide Macs it collapses.
    public static let workers = min(ProcessInfo.processInfo.activeProcessorCount, 12)

    /// Synchronous, cancellable metadata walk. Specific child roots and shallow filters take precedence.
    public static func scan(
        _ roots: [InventoryRoot], now: Date = Date(), progress: @Sendable (String) -> Void = { _ in }
    ) throws -> [InventorySummary] {
        var current: String?
        return try scan(
            roots, now: now,
            observe: {
                if $0.root != current {
                    current = $0.root
                    progress($0.root)
                }
            }, completed: { _ in })
    }

    /// Walks roots and large subtrees concurrently. `observe` runs on the calling thread at least every quarter second.
    /// `completed` delivers each root's final summary on the calling thread as soon as it is done. A hard-linked file
    /// counts toward the first root, and the first path within it, that contains it, so a root holding hard-linked
    /// files waits for every earlier root.
    public static func scan(
        _ roots: [InventoryRoot], now: Date = Date(), workers: Int = workers,
        observe: (InventoryProgress) -> Void, completed: (InventorySummary) -> Void
    ) throws -> [InventorySummary] {
        _ = descriptorsReady
        let plan = ScanPlan()
        var results = roots.map { InventorySummary(root: $0) }
        for index in roots.indices {
            try Task.checkCancellation()
            if AppData.closed(roots[index].url.path) {
                results[index].record("Reading it needs Full Disk Access.")
                continue
            }
            do {
                let (fd, key) = try openRoot(roots[index].url)
                close(fd)
                plan.add(index, root: roots[index], key: key)
            } catch POSIXError.ENOENT {
                results[index].missing = true
            } catch {
                results[index].record(error.localizedDescription)
            }
        }
        let scan = Scan(roots: roots, plan: plan, now: now, workers: workers)
        for index in roots.indices.reversed() {
            guard let key = plan.keys[index], roots[index].scope != .recursive || plan.recursive[key] == index
            else { continue }
            scan.start(index)
        }
        var delivered = Array(repeating: false, count: roots.count)
        var finished = 0
        // The earliest root not yet delivered.
        var next = 0
        var reported = Date.distantPast
        func deliver() {
            for index in next..<roots.count where !delivered[index] {
                guard let part = scan.finished(index, inOrder: index == next) else { continue }
                results[index] = scan.summary(index, part, into: results[index])
                completed(results[index])
                delivered[index] = true
                finished += 1
                while next < roots.count && delivered[next] { next += 1 }
            }
        }
        func report() {
            guard next < roots.count else { return }
            let (bytes, entries) = scan.progress(next)
            observe(
                InventoryProgress(
                    root: roots[next].id, bytes: bytes, entries: entries, finished: finished, total: roots.count
                ))
            reported = Date()
        }
        report()
        defer {
            for unit in scan.pool.drain() where unit.fd >= 0 { close(unit.fd) }
        }
        try Task.checkCancellation()
        try scan.pool.run(
            { unit in Walker(scan, unit: unit).run() },
            tick: {
                try Task.checkCancellation()
                let before = finished
                deliver()
                if finished != before || Date().timeIntervalSince(reported) >= 0.25 { report() }
            })
        try Task.checkCancellation()
        deliver()
        try Task.checkCancellation()
        return results
    }

    /// Generated parts of a name become `*`: `archon-queue-17` and `archon-queue-9` share `archon-queue-*`, mktemp's
    /// `receipt.zJchUa` is `receipt.*` and Python's `tmpk3j_x9w` is `tmp*`. Names without generated parts, such as
    /// `com.apple.Safari` or `node-compile-cache`, stay whole.
    package static func family(_ name: String) -> String {
        let rest = name.utf8.dropFirst(3)
        if name.hasPrefix("tmp"), rest.count >= 6,
            rest.allSatisfy({ $0 == 95 || (48...57).contains($0) || (97...122).contains($0) })
        {
            return "tmp*"
        }
        var family = ""
        var segment = ""
        var starred = false
        func close() {
            if generated(segment) {
                // Adjacent generated parts collapse into one `*`, dropping the separator between them.
                if starred { family.removeLast() } else { family += "*" }
                starred = true
            } else {
                family += segment
                starred = false
            }
            segment = ""
        }
        for character in name {
            if character == "-" || character == "." || character == "_" {
                close()
                family.append(character)
            } else {
                segment.append(character)
            }
        }
        close()
        return family
    }

    /// Direct children of `folder` that belong to `family`, by name only, sorted and at most `limit`.
    package static func members(of family: InventoryFamily, in folder: URL, limit: Int = 500) -> [URL] {
        guard family.members > 1 else {
            var info = stat()
            let url = folder.appending(path: family.name)
            return lstat(url.path, &info) == 0 ? [url] : []
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { Self.family($0) == family.name }.sorted().prefix(limit).map {
            folder.appending(path: $0)
        }
    }

    /// Digits, or mktemp's mixed-case letters such as `QHUawb`. Words and Title-case names are not generated.
    private static func generated(_ segment: String) -> Bool {
        let bytes = segment.utf8
        if bytes.contains(where: { (48...57).contains($0) }) { return true }
        let upper = bytes.filter { (65...90).contains($0) }.count
        let title = upper == 1 && bytes.first.map { (65...90).contains($0) } == true
        return (6...10).contains(bytes.count) && upper > 0 && upper < bytes.count && !title
    }

    /// Review never offers files from a Git work tree: they may be tracked. That includes a work tree whose
    /// repository lives elsewhere, such as a bare dotfiles repository beside it that tracks home.
    static func insideGitWorkTree(_ url: URL) -> Bool {
        var path = url.path
        while path.count > 1 {
            var info = stat()
            if lstat(path + "/.git", &info) == 0 || holdsBareRepository(path) { return true }
            path = (path as NSString).deletingLastPathComponent
        }
        return false
    }

    /// A hidden direct child with Git's `HEAD` file and `objects` folder.
    private static func holdsBareRepository(_ path: String) -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return false }
        return names.contains { name in
            guard name.hasPrefix("."), name != ".git" else { return false }
            var head = stat()
            var objects = stat()
            return lstat(path + "/" + name + "/HEAD", &head) == 0 && head.st_mode & S_IFMT == S_IFREG
                && lstat(path + "/" + name + "/objects", &objects) == 0 && objects.st_mode & S_IFMT == S_IFDIR
        }
    }
}

struct DiskKey: Hashable, Sendable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
    }

    init(device: dev_t, inode: ino_t) {
        self.device = device
        self.inode = inode
    }
}

/// Opens a folder MUTX acts in or measures from, following no symbolic link anywhere in the path. It must belong to
/// the person, except `/private/tmp` and, with `anyOwner`, folders only measured, such as the system's own.
func openRoot(_ url: URL, anyOwner: Bool = false, access: Int32 = O_RDONLY) throws -> (Int32, DiskKey) {
    let path = url.path
    guard url.isFileURL, url.host?.isEmpty != false, path.hasPrefix("/"), !path.utf8.contains(0),
        !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
    else { throw POSIXError(.EINVAL) }
    let fd = open(path, access | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    var info = stat()
    guard fstat(fd, &info) == 0, anyOwner || info.st_uid == geteuid() || path == "/private/tmp" else {
        close(fd)
        throw POSIXError(.EACCES)
    }
    return (fd, DiskKey(info))
}

/// Opens a Trash folder to check, put back or remove one item by name. Without Full Disk Access macOS refuses to
/// open `~/.Trash` for reading, yet its owner may still search it, and that is all a named item needs. Reading the
/// folder first keeps the usual path; search-only (`O_SEARCH`) is the fallback, and the folder can't be listed.
func openTrash(_ url: URL) throws -> (Int32, DiskKey) {
    do {
        return try openRoot(url)
    } catch let error as POSIXError where error.code == .EPERM || error.code == .EACCES {
        return try openRoot(url, access: O_EXEC)
    }
}

/// Built before the walk and only read during it.
private final class ScanPlan: @unchecked Sendable {
    var keys: [Int: DiskKey] = [:]
    var recursive: [DiskKey: Int] = [:]
    var shallow: [DiskKey: [(Int, [String])]] = [:]

    func add(_ index: Int, root: InventoryRoot, key: DiskKey) {
        keys[index] = key
        switch root.scope {
        case .recursive:
            if recursive[key] == nil { recursive[key] = index }
        case .shallow(let patterns):
            shallow[key, default: []].append((index, patterns))
        }
    }
}

private struct Tally {
    var bytes: Int64 = 0
    var count = 0
    var latest: Date?

    mutating func add(_ other: Tally) {
        bytes += other.bytes
        count += other.count
        if let date = other.latest { latest = max(latest ?? date, date) }
    }

    func item(_ url: URL, directory: Bool) -> InventoryItem {
        InventoryItem(url: url, bytes: bytes, fileCount: count, lastModified: latest, isDirectory: directory)
    }
}

private protocol SizedEntry: Identifiable where ID == String {
    var bytes: Int64 { get }
}

extension InventoryCandidate: SizedEntry {}
extension InventoryItem: SizedEntry {}

/// Periodic pruning bounds memory without sorting an entire directory or maintaining a heap per folder.
private struct Largest<Entry: SizedEntry> {
    let limit: Int
    private var entries: [(id: String, item: Entry)] = []
    private var threshold: Int64 = 0
    /// Every entry offered, kept or not.
    private(set) var offered = 0

    init(_ limit: Int) { self.limit = limit }

    var truncated: Bool { offered > limit }

    mutating func add(bytes: Int64, _ value: @autoclosure () -> Entry) {
        offered += 1
        guard bytes >= threshold else { return }
        let item = value()
        entries.append((item.id, item))
        if entries.count == 2 * limit { trim() }
    }

    /// Exact, because each side kept at least its own largest `limit` entries.
    mutating func merge(_ other: Self) {
        for entry in other.entries { add(bytes: entry.item.bytes, entry.item) }
        offered += other.offered - other.entries.count
    }

    mutating func trim() {
        entries.sort { $0.item.bytes == $1.item.bytes ? $0.id < $1.id : $0.item.bytes > $1.item.bytes }
        if entries.count > limit { entries.removeLast(entries.count - limit) }
        threshold = entries.last?.item.bytes ?? 0
    }

    mutating func result() -> [Entry] {
        trim()
        return entries.map(\.item)
    }
}

private final class Slot {
    var tally = Tally()
}

/// A hard-linked file, counted once its root and every earlier root are done.
private struct LinkUse {
    let key: DiskKey
    let path: String
    let tally: Tally
    let hour: Int
    let child: String?
    let group: String?
    /// Listed as an item of its own, because its folder shows its children.
    let item: Bool
    let topLevel: Bool
}

/// What one unit of work found in one root. Units of the same root merge into one part.
private final class Part {
    var total = Tally()
    var entries = 0
    var hours: [Int: Int64] = [:]
    var children: [String: Slot] = [:]
    var groups: [String: Slot] = [:]
    var items = Largest<InventoryItem>(200)
    var topFiles: [String: Tally] = [:]
    var candidates = Largest<InventoryCandidate>(1_000)
    var candidateCount = 0
    var candidateBytes: Int64 = 0
    /// The first path of each hard-linked inode met in this part.
    var links: [DiskKey: LinkUse] = [:]
    var protected: [String] = []
    var issues: [String] = []

    func record(_ issue: String) {
        if issues.count < 6 && !issues.contains(issue) { issues.append(issue) }
    }

    func slot(_ table: ReferenceWritableKeyPath<Part, [String: Slot]>, _ path: String) -> Slot {
        if let slot = self[keyPath: table][path] { return slot }
        let slot = Slot()
        self[keyPath: table][path] = slot
        return slot
    }

    func merge(_ other: Part) {
        total.add(other.total)
        entries += other.entries
        hours.merge(other.hours, uniquingKeysWith: +)
        for table in [\Part.children, \Part.groups] {
            for (path, found) in other[keyPath: table] { slot(table, path).tally.add(found.tally) }
        }
        items.merge(other.items)
        for (name, tally) in other.topFiles { topFiles[name, default: Tally()].add(tally) }
        candidates.merge(other.candidates)
        candidateCount += other.candidateCount
        candidateBytes += other.candidateBytes
        for (key, use) in other.links where links[key].map({ use.path < $0.path }) ?? true { links[key] = use }
        protected += other.protected
        other.issues.forEach(record)
    }
}

/// A directory to walk. The root unit opens its root; split units arrive with their directory already open.
private struct Unit {
    let root: Int
    let fd: Int32
    let path: String
    let depth: Int
    let showChildren: Bool
    let inBuild: Bool
    let child: String?
    let group: String?
}

/// State shared by the workers of one scan. Everything mutable is guarded by `lock`.
private final class Scan: @unchecked Sendable {
    let roots: [InventoryRoot]
    let plan: ScanPlan
    let now: Date
    let pool: WorkPool<Unit>
    let reviewAllowed: [Bool]
    private let lock = NSLock()
    private var parts: [Part?]
    private var outstanding: [Int]
    private var bytes: [Int64]
    private var entries: [Int]
    private var linked = Set<DiskKey>()
    /// Read and written only on the calling thread, in root order.
    private var claimed = Set<DiskKey>()

    init(roots: [InventoryRoot], plan: ScanPlan, now: Date, workers: Int) {
        self.roots = roots
        self.plan = plan
        self.now = now
        pool = WorkPool(workers: workers)
        reviewAllowed = roots.map(Self.reviewAllowed)
        parts = roots.map { _ in Part() }
        outstanding = Array(repeating: 0, count: roots.count)
        bytes = Array(repeating: 0, count: roots.count)
        entries = Array(repeating: 0, count: roots.count)
    }

    /// Review never offers files in shared temporary folders, build output, protected folders or Git work trees.
    static func reviewAllowed(_ root: InventoryRoot) -> Bool {
        let path = root.url.path
        return root.review != .none && !root.groupBuilds && path != "/private/tmp"
            && !path.hasPrefix("/private/tmp/")
            && !root.url.pathComponents.contains { Walker.protectedFolders.contains($0.lowercased()) }
            && TidyPolicy.permitsReview(of: root.url)
            && !Inventory.insideGitWorkTree(root.url)
    }

    func start(_ index: Int) {
        outstanding[index] = 1
        pool.add(
            Unit(
                root: index, fd: -1, path: roots[index].url.path, depth: 0, showChildren: true, inBuild: false,
                child: nil, group: nil))
    }

    func split(_ unit: Unit) {
        lock.withLock { outstanding[unit.root] += 1 }
        pool.add(unit)
    }

    func finish(_ index: Int, _ part: Part) {
        lock.withLock {
            parts[index]?.merge(part)
            outstanding[index] -= 1
        }
    }

    func count(_ index: Int, bytes: Int64, entries: Int) {
        lock.withLock {
            self.bytes[index] += bytes
            self.entries[index] += entries
        }
    }

    func progress(_ index: Int) -> (Int64, Int) {
        lock.withLock { (bytes[index], entries[index]) }
    }

    /// False for a new inode once the scan has deferred too many distinct hard-linked inodes to keep in memory.
    func admitLink(_ key: DiskKey) -> Bool {
        lock.withLock {
            linked.contains(key) || (linked.count < 200_000 && linked.insert(key).inserted)
        }
    }

    /// The merged part of a root whose every unit is done, handed over once. Out of order only without hard links,
    /// which an earlier root may claim.
    func finished(_ index: Int, inOrder: Bool) -> Part? {
        lock.withLock {
            guard outstanding[index] == 0, let part = parts[index], inOrder || part.links.isEmpty else {
                return nil
            }
            parts[index] = nil
            return part
        }
    }

    func summary(_ index: Int, _ part: Part, into initial: InventorySummary) -> InventorySummary {
        Self.summary(roots[index], part, into: initial, claimed: &claimed)
    }

    /// The root's summary from what its walk found. Hard-linked files count toward the first root that claims them.
    static func summary(
        _ root: InventoryRoot, _ part: Part, into initial: InventorySummary, claimed: inout Set<DiskKey>
    ) -> InventorySummary {
        var summary = initial
        for use in part.links.values where claimed.insert(use.key).inserted {
            part.total.add(use.tally)
            part.hours[use.hour, default: 0] += use.tally.bytes
            if let child = use.child { part.slot(\.children, child).tally.add(use.tally) }
            if let group = use.group { part.slot(\.groups, group).tally.add(use.tally) }
            let url = URL(filePath: use.path, directoryHint: .notDirectory)
            if use.item { part.items.add(bytes: use.tally.bytes, use.tally.item(url, directory: false)) }
            if use.topLevel && root.families {
                part.topFiles[url.lastPathComponent, default: Tally()].add(use.tally)
            }
        }
        part.issues.forEach { summary.record($0) }
        summary.protected = Set(part.protected).sorted()
        summary.bytes = part.total.bytes
        summary.fileCount = part.total.count
        summary.lastModified = part.total.latest
        var hours = part.hours
        if hours.count > 100_000 {
            summary.record("The modification history exceeds 100,000 distinct hours.")
            hours = Dictionary(
                uniqueKeysWithValues: hours.sorted { $0.key > $1.key }.prefix(100_000).map { $0 })
        }
        summary.buckets = Dictionary(
            uniqueKeysWithValues: hours.map { (Date(timeIntervalSince1970: Double($0.key) * 3600), $0.value) })
        var children = part.items
        for (path, slot) in part.children {
            children.add(
                bytes: slot.tally.bytes,
                slot.tally.item(URL(filePath: path, directoryHint: .isDirectory), directory: true))
        }
        summary.children = children.result()
        summary.childrenTruncated = children.truncated
        var groups = Largest<InventoryItem>(200)
        for (path, slot) in part.groups {
            summary.buildBytes += slot.tally.bytes
            groups.add(
                bytes: slot.tally.bytes,
                slot.tally.item(URL(filePath: path, directoryHint: .isDirectory), directory: true))
        }
        summary.buildGroups = groups.result()
        summary.buildGroupsTruncated = groups.truncated
        summary.candidates = part.candidates.result()
        summary.candidatesTruncated = part.candidates.truncated
        summary.candidateCount = part.candidateCount
        summary.candidateBytes = part.candidateBytes
        if root.families && !root.groupBuilds {
            var members = part.topFiles.map { ($0.key, $0.value) }
            members += part.children.map { (($0.key as NSString).lastPathComponent, $0.value.tally) }
            let named = Dictionary(grouping: members) { Inventory.family($0.0) }
            summary.families = named.map { name, members in
                var total = Tally()
                members.forEach { total.add($0.1) }
                return InventoryFamily(
                    name: members.count == 1 ? members[0].0 : name, members: members.count, bytes: total.bytes,
                    fileCount: total.count, lastModified: total.latest)
            }
            .sorted { $0.bytes == $1.bytes ? $0.name < $1.name : $0.bytes > $1.bytes }
            .prefix(50).map { $0 }
        }
        return summary
    }
}

/// One open directory per level. Swift worker threads have small stacks, even on deep source trees.
private final class Frame {
    let fd: Int32
    let path: String
    let depth: Int
    let filters: [(Int, [String])]
    let showChildren: Bool
    let inBuild: Bool
    let child: (String, Slot)?
    let group: (String, Slot)?
    var pending: [(String, DiskKey)] = []

    init(
        _ fd: Int32, path: String, depth: Int, filters: [(Int, [String])], showChildren: Bool, inBuild: Bool,
        child: (String, Slot)?, group: (String, Slot)?
    ) {
        self.fd = fd
        self.path = path
        self.depth = depth
        self.filters = filters
        self.showChildren = showChildren
        self.inBuild = inBuild
        self.child = child
        self.group = group
    }

    deinit { close(fd) }
}

private struct Stopped: Error {}

private final class Walker {
    let scan: Scan
    let unit: Unit
    let index: Int
    let root: InventoryRoot
    let key: DiskKey
    let owner = geteuid()
    let part = Part()
    let reader = DirectoryReader()
    private var unreported: (bytes: Int64, entries: Int) = (0, 0)

    init(_ scan: Scan, unit: Unit) {
        self.scan = scan
        self.unit = unit
        index = unit.root
        root = scan.roots[unit.root]
        key = scan.plan.keys[unit.root]!
    }

    func run() {
        defer {
            scan.count(index, bytes: unreported.bytes, entries: unreported.entries)
            scan.finish(index, part)
        }
        var fd = unit.fd
        if fd < 0 {
            do {
                let (opened, current) = try openRoot(root.url)
                guard key == current else {
                    close(opened)
                    throw POSIXError(.ESTALE)
                }
                fd = opened
            } catch {
                part.record(error.localizedDescription)
                return
            }
        }
        let start = Frame(
            fd, path: unit.path, depth: unit.depth, filters: filters(fd), showChildren: unit.showChildren,
            inBuild: unit.inBuild, child: unit.child.map { ($0, part.slot(\.children, $0)) },
            group: unit.group.map { ($0, part.slot(\.groups, $0)) })
        var stack = [start]
        do {
            try list(start)
            while let current = stack.last {
                guard let (name, expected) = current.pending.popLast() else {
                    stack.removeLast()
                    continue
                }
                guard let child = try descend(name, expected: expected, in: current) else { continue }
                stack.append(child)
                try list(child)
            }
        } catch {
            // Stopped: the scan was cancelled and its results are discarded.
        }
    }

    private func filters(_ fd: Int32) -> [(Int, [String])] {
        var info = stat()
        guard !scan.plan.shallow.isEmpty, fstat(fd, &info) == 0 else { return [] }
        return scan.plan.shallow[DiskKey(info)] ?? []
    }

    private func list(_ folder: Frame) throws {
        let failure = try reader.read(folder.fd) { entry in try visit(entry, in: folder) }
        guard failure != 0 else { return }
        let name = (folder.path as NSString).lastPathComponent
        // Some protected folders open but refuse to list.
        if protects(name, failure) {
            protect(folder.path)
        } else {
            accessIssue(name, failure)
        }
    }

    private func visit(_ entry: DirectoryEntry, in folder: Frame) throws {
        part.entries += 1
        unreported.entries += 1
        if unreported.entries >= 4_096 {
            scan.count(index, bytes: unreported.bytes, entries: unreported.entries)
            unreported = (0, 0)
            if scan.pool.isStopped { throw Stopped() }
        }
        guard let name = entry.name else {
            part.record("Skipped an unreadable filename.")
            return
        }
        let selected = folder.filters.first { rule in rule.1.contains { fnmatch($0, name, 0) == 0 } }?.0
        if root.scope != .recursive && selected != index { return }
        guard entry.error == 0 else {
            accessIssue(name, entry.error, in: folder)
            return
        }
        let info = entry.info
        guard info.st_dev == key.device, info.st_uid == owner else { return }
        switch entry.type {
        case S_IFDIR:
            // Mount points and cloud-only folders are not local data; opening the latter would download it.
            guard root.scope == .recursive, !entry.isMountPoint, !entry.isDataless,
                scan.plan.recursive[DiskKey(info)] == nil
            else { return }
            if folder.depth >= 128 {
                part.record("Skipped folders deeper than 128 levels.")
            } else {
                folder.pending.append((name, DiskKey(info)))
            }
        case S_IFREG:
            guard selected == nil || selected == index else { return }
            record(name, in: folder, info: info)
        default:
            return
        }
    }

    /// Opens a subfolder and either returns it or, when another worker is idle, hands it to that worker.
    private func descend(_ name: String, expected: DiskKey, in parent: Frame) throws -> Frame? {
        let fd = openat(parent.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            accessIssue(name, errno, in: parent)
            return nil
        }
        var opened = stat()
        guard fstat(fd, &opened) == 0, DiskKey(opened) == expected, opened.st_uid == owner else {
            close(fd)
            part.record("A folder changed while scanning.")
            return nil
        }
        let path = parent.path + "/" + name
        let inBuild = parent.inBuild || (root.groupBuilds && Walker.buildFolders.contains(name))
        let drillDown = parent.depth == 0 && root.groupBuilds && !inBuild && !hasGitMarker(fd)
        let child = parent.showChildren && !drillDown ? path : parent.child?.0
        let group = inBuild && !parent.inBuild ? path : parent.group?.0
        if scan.pool.wantsWork {
            scan.split(
                Unit(
                    root: index, fd: fd, path: path, depth: parent.depth + 1, showChildren: drillDown,
                    inBuild: inBuild, child: child, group: group))
            return nil
        }
        return Frame(
            fd, path: path, depth: parent.depth + 1, filters: scan.plan.shallow[expected] ?? [],
            showChildren: drillDown, inBuild: inBuild,
            child: child.map { $0 == parent.child?.0 ? parent.child! : ($0, part.slot(\.children, $0)) },
            group: group.map { $0 == parent.group?.0 ? parent.group! : ($0, part.slot(\.groups, $0)) })
    }

    private func record(_ name: String, in folder: Frame, info: stat) {
        let tally = Tally(bytes: info.st_blocks * 512, count: 1, latest: modifiedDate(info))
        let hour = Int((Double(info.st_mtimespec.tv_sec) / 3600).rounded(.down))
        if info.st_nlink > 1 {
            let key = DiskKey(info)
            let path = folder.path + "/" + name
            if let kept = part.links[key], kept.path <= path { return }
            guard scan.admitLink(key) else {
                part.record("Skipped additional hard-linked files after 200,000 distinct inodes.")
                return
            }
            part.links[key] = LinkUse(
                key: key, path: path, tally: tally, hour: hour, child: folder.child?.0, group: folder.group?.0,
                item: folder.showChildren, topLevel: folder.depth == 0)
            return
        }
        unreported.bytes += tally.bytes
        part.total.add(tally)
        part.hours[hour, default: 0] += tally.bytes
        folder.child?.1.tally.add(tally)
        folder.group?.1.tally.add(tally)
        if folder.showChildren {
            part.items.add(
                bytes: tally.bytes,
                tally.item(
                    URL(filePath: folder.path + "/" + name, directoryHint: .notDirectory), directory: false))
        }
        guard folder.depth == 0 else { return }
        if root.families { part.topFiles[name, default: Tally()].add(tally) }
        if scan.reviewAllowed[index],
            let candidate = InventoryCandidate(root: root, key: key, name: name, info: info, now: scan.now)
        {
            part.candidateBytes += tally.bytes
            part.candidateCount += 1
            part.candidates.add(bytes: tally.bytes, candidate)
        }
    }

    private func hasGitMarker(_ fd: Int32) -> Bool {
        var info = stat()
        return fstatat(fd, ".git", &info, AT_SYMLINK_NOFOLLOW) == 0
    }

    /// An entry removed after its folder was listed is gone, not unmeasured; busy temporary folders do this constantly.
    /// A folder macOS protects from every app is expected and recorded apart from issues.
    private func accessIssue(_ name: String, _ code: Int32, in folder: Frame? = nil) {
        if let folder, protects(name, code) {
            protect(folder.path + "/" + name)
            return
        }
        guard part.issues.count < 6, code != ENOENT else { return }
        part.record("\(name) — \(POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO).localizedDescription)")
    }

    private func protects(_ name: String, _ code: Int32) -> Bool {
        (code == EPERM || code == EACCES) && root.protectedNames.contains(name)
    }

    private func protect(_ path: String) {
        if part.protected.count < 100 { part.protected.append(path) }
    }

    static let protectedFolders: Set<String> = Set(buildFolders.map { $0.lowercased() }).union([
        "worktrees", "sessions", "projects", ".git",
    ])

    static let buildFolders: Set<String> = [
        ".build", ".gradle", ".next", ".nuxt", ".turbo",
        "DerivedData", "build", "dist", "node_modules", "target",
    ]
}

// MARK: From the disk index

extension Inventory {
    /// Summaries of `roots` from the disk index, as `scan` would find them, or nil for each root the index can't
    /// answer for: outside its folders, reached through a link, holding a folder it never opened, or sharing a
    /// folder with a filename filter. Totals come from the index; the files listed by name (the largest files, name
    /// families and review candidates) come from listing the root and, for build roots, the folders it lists.
    /// Hard-linked files count toward the first root that holds them.
    static func summaries(_ roots: [InventoryRoot], index: DiskIndex, now: Date) -> [InventorySummary?] {
        var keys = [DiskKey?]()
        var recursive = [DiskKey: Int]()
        var shallow = [DiskKey: [(Int, [String])]]()
        for (position, root) in roots.enumerated() {
            var info = stat()
            let key = lstat(root.url.path, &info) == 0 ? DiskKey(info) : nil
            keys.append(key)
            guard let key else { continue }
            switch root.scope {
            case .recursive: if recursive[key] == nil { recursive[key] = position }
            case .shallow(let patterns): shallow[key, default: []].append((position, patterns))
            }
        }
        var claimed = Set<DiskKey>()
        var linked = Set<DiskKey>()
        return roots.enumerated().map { position, root in
            let counter = IndexedRoot(
                index: index, root: root, position: position, key: keys[position], recursive: recursive,
                shallow: shallow, now: now)
            guard let part = counter.part(linked: &linked) else { return nil }
            var summary = InventorySummary(root: root)
            guard let part else {
                summary.missing = true
                return summary
            }
            return Scan.summary(root, part, into: summary, claimed: &claimed)
        }
    }
}

/// One root counted from the disk index.
private struct IndexedRoot {
    typealias Flag = DiskIndex.Flag
    let index: DiskIndex
    let root: InventoryRoot
    let position: Int
    let key: DiskKey?
    let recursive: [DiskKey: Int]
    let shallow: [DiskKey: [(Int, [String])]]
    let now: Date
    let owner = geteuid()

    private struct Frame {
        let end: Int
        let depth: Int
        let showChildren: Bool
        let inBuild: Bool
        let child: (String, Slot)?
        let group: (String, Slot)?
    }

    /// The root's part; `.some(nil)` when the root is missing; nil when the index can't answer.
    func part(linked: inout Set<DiskKey>) -> Part?? {
        let path = root.url.path
        var info = stat()
        guard lstat(path, &info) == 0 else { return errno == ENOENT ? .some(nil) : nil }
        guard let key, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == owner || path == "/private/tmp",
            case .exact(let top) = index.locate(path)
        else { return nil }
        let record = index.records[Int(top)]
        guard !record.has(Flag.unopened | Flag.unreadable), record.inode == info.st_ino else { return nil }
        let part = Part()
        switch root.scope {
        case .recursive where shallow[key] != nil:
            // A filter on the root's own files; only a scan applies it.
            return nil
        case .shallow:
            guard list(path, depth: 0, into: part, child: nil, group: nil, totals: true, linked: &linked) else {
                return nil
            }
            return part
        case .recursive:
            // A second root for the same folder measures nothing, as in a scan.
            guard recursive[key] == position else { return part }
            return count(top, into: part, linked: &linked) ? part : nil
        }
    }

    private func count(_ top: Int32, into part: Part, linked: inout Set<DiskKey>) -> Bool {
        let device = key!.device
        var stack = [Frame]()
        var skip = 0
        let first = Int(top)
        for position in first..<first + Int(index.records[first].size) {
            while let last = stack.last, position >= last.end { stack.removeLast() }
            if position < skip { continue }
            let item = Int32(position)
            let record = index.records[position]
            var frame = Frame(
                end: position + Int(record.size), depth: 0, showChildren: true, inBuild: false, child: nil,
                group: nil)
            if let parent = stack.last {
                let name = index.name(item)
                if record.has(Flag.skipped | Flag.deep) { return false }
                let folderKey = DiskKey(device: device, inode: record.inode)
                if shallow[folderKey] != nil { return false }
                if record.has(Flag.failedEntry) {
                    issue(name, Int32(record.error), in: parent, item, part)
                    continue
                }
                if record.has(Flag.dataless | Flag.unwalked) || !record.has(Flag.owned)
                    || recursive[folderKey] != nil
                {
                    skip = frame.end
                    continue
                }
                if record.has(Flag.unreadable) {
                    issue(name, Int32(record.error), in: parent, item, part)
                    if record.has(Flag.refused) { continue }
                }
                guard parent.depth < 128 else {
                    part.record("Skipped folders deeper than 128 levels.")
                    skip = frame.end
                    continue
                }
                let inBuild = parent.inBuild || (root.groupBuilds && Walker.buildFolders.contains(name))
                let drillDown = parent.depth == 0 && root.groupBuilds && !inBuild && !record.has(Flag.git)
                let path = { index.path(item) }
                let child = parent.showChildren && !drillDown ? path() : parent.child?.0
                let group = inBuild && !parent.inBuild ? path() : parent.group?.0
                frame = Frame(
                    end: frame.end, depth: parent.depth + 1, showChildren: drillDown, inBuild: inBuild,
                    child: child.map {
                        $0 == parent.child?.0 ? parent.child! : ($0, part.slot(\.children, $0))
                    },
                    group: group.map { $0 == parent.group?.0 ? parent.group! : ($0, part.slot(\.groups, $0)) })
            }
            if record.has(Flag.unnamed) { part.record("Skipped an unreadable filename.") }
            part.entries += Int(record.entries)
            if record.ownedFiles > 0 {
                let tally = Tally(
                    bytes: record.ownedBytes, count: Int(record.ownedFiles),
                    latest: record.modified == .min ? nil : record.modified.nanosecondDate)
                part.total.add(tally)
                frame.child?.1.tally.add(tally)
                frame.group?.1.tally.add(tally)
            }
            for hour in index.hours[Int(record.hourStart)..<Int(record.hourStart + record.hourCount)] {
                part.hours[Int(hour.hour), default: 0] += hour.bytes
            }
            if frame.showChildren {
                // Files listed by name, and hard links with their names.
                guard
                    list(
                        index.path(item), depth: frame.depth, into: part, child: frame.child,
                        group: frame.group,
                        totals: false, linked: &linked)
                else { return false }
            } else {
                let folder = index.path(item) + "/"
                for link in index.links[Int(record.linkStart)..<Int(record.linkStart + record.linkCount)]
                where link.owned != 0 {
                    let seconds =
                        link.modified >= 0
                        ? link.modified / 1_000_000_000 : (link.modified + 1) / 1_000_000_000 - 1
                    add(
                        LinkUse(
                            key: DiskKey(device: device, inode: link.inode), path: folder,
                            tally: Tally(bytes: link.bytes, count: 1, latest: link.modified.nanosecondDate),
                            hour: Int((Double(seconds) / 3600).rounded(.down)), child: frame.child?.0,
                            group: frame.group?.0, item: false, topLevel: false), to: part, linked: &linked)
                }
            }
            if record.size > 1 { stack.append(frame) }
        }
        return true
    }

    /// Lists the folder at `path` for what the index doesn't keep by name. With `totals`, files also count toward
    /// the root's totals, for filtered roots the index can't total.
    private func list(
        _ path: String, depth: Int, into part: Part, child: (String, Slot)?, group: (String, Slot)?,
        totals: Bool,
        linked: inout Set<DiskKey>
    ) -> Bool {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return false }
        let filters = shallow[DiskKey(info)] ?? []
        let device = key!.device
        let review = depth == 0 && Scan.reviewAllowed(root)
        var uses = [LinkUse]()
        let failure = DirectoryReader().read(fd) { entry in
            guard let name = entry.name else { return }
            let selected = filters.first { rule in rule.1.contains { fnmatch($0, name, 0) == 0 } }?.0
            if root.scope != .recursive && selected != position { return }
            guard entry.error == 0, entry.type == S_IFREG, selected == nil || selected == position else {
                if totals && entry.error != 0 {
                    part.record(
                        "\(name) — \(POSIXError(POSIXErrorCode(rawValue: entry.error) ?? .EIO).localizedDescription)"
                    )
                }
                return
            }
            let info = entry.info
            guard info.st_dev == device, info.st_uid == owner else { return }
            let file = path + "/" + name
            let tally = Tally(bytes: info.st_blocks * 512, count: 1, latest: modifiedDate(info))
            let hour = Int((Double(info.st_mtimespec.tv_sec) / 3600).rounded(.down))
            if info.st_nlink > 1 {
                uses.append(
                    LinkUse(
                        key: DiskKey(info), path: file, tally: tally, hour: hour, child: child?.0,
                        group: group?.0,
                        item: true, topLevel: depth == 0))
                return
            }
            if totals {
                part.total.add(tally)
                part.hours[hour, default: 0] += tally.bytes
            }
            part.items.add(
                bytes: tally.bytes,
                tally.item(URL(filePath: file, directoryHint: .notDirectory), directory: false))
            guard depth == 0 else { return }
            if root.families { part.topFiles[name, default: Tally()].add(tally) }
            if review, let key,
                let candidate = InventoryCandidate(root: root, key: key, name: name, info: info, now: now)
            {
                part.candidateBytes += tally.bytes
                part.candidateCount += 1
                part.candidates.add(bytes: tally.bytes, candidate)
            }
        }
        guard failure == 0 else { return false }
        for use in uses { add(use, to: part, linked: &linked) }
        return true
    }

    /// The first path of each hard-linked inode in this root, as a scan keeps it.
    private func add(_ use: LinkUse, to part: Part, linked: inout Set<DiskKey>) {
        if let kept = part.links[use.key], kept.path <= use.path { return }
        guard linked.contains(use.key) || (linked.count < 200_000 && linked.insert(use.key).inserted) else {
            part.record("Skipped additional hard-linked files after 200,000 distinct inodes.")
            return
        }
        part.links[use.key] = use
    }

    /// As a scan reports a folder it couldn't read: protected by name, gone, or an issue.
    private func issue(_ name: String, _ code: Int32, in parent: Frame, _ item: Int32, _ part: Part) {
        if (code == EPERM || code == EACCES) && root.protectedNames.contains(name) {
            if part.protected.count < 100 { part.protected.append(index.path(item)) }
            return
        }
        guard part.issues.count < 6, code != ENOENT else { return }
        part.record("\(name) — \(POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO).localizedDescription)")
    }
}
