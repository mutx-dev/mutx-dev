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

    public init(
        id: String, url: URL, scope: InventoryScope = .recursive,
        review: InventoryReview = .none, groupBuilds: Bool = false
    ) {
        self.id = id
        self.url = url
        self.scope = scope
        self.review = review
        self.groupBuilds = groupBuilds
    }
}

public struct InventoryItem: Identifiable, Hashable, Sendable {
    public var id: String { url.path }
    public let url: URL
    public let bytes: Int64
    public let fileCount: Int
    public let lastModified: Date?
    public let isDirectory: Bool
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
    public fileprivate(set) var issues: [String] = []
    public fileprivate(set) var missing = false
    public var isComplete: Bool { !missing && issues.isEmpty }

    fileprivate mutating func record(_ issue: String) {
        if issues.count < 6 && !issues.contains(issue) { issues.append(issue) }
    }
}

public enum Inventory {
    /// Synchronous, cancellable metadata walk. Specific child roots and shallow filters take precedence.
    public static func scan(
        _ roots: [InventoryRoot], now: Date = Date(), progress: @Sendable (String) -> Void = { _ in }
    ) throws -> [InventorySummary] {
        let plan = ScanPlan()
        var results = roots.map { InventorySummary(root: $0) }
        for index in roots.indices {
            try Task.checkCancellation()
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
        for index in roots.indices {
            try Task.checkCancellation()
            progress(roots[index].id)
            guard let key = plan.keys[index] else { continue }
            let walker = Walker(index: index, root: roots[index], key: key, plan: plan, now: now)
            results[index] = try walker.run()
        }
        try Task.checkCancellation()
        return results
    }
}

struct DiskKey: Hashable, Sendable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
    }
}

func openRoot(_ url: URL) throws -> (Int32, DiskKey) {
    let path = url.path
    guard url.isFileURL, url.host?.isEmpty != false, path.hasPrefix("/"), !path.utf8.contains(0),
        !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
    else { throw POSIXError(.EINVAL) }
    let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == geteuid() || path == "/private/tmp" else {
        close(fd)
        throw POSIXError(.EACCES)
    }
    return (fd, DiskKey(info))
}

private final class ScanPlan {
    var keys: [Int: DiskKey] = [:]
    var recursive: [DiskKey: Int] = [:]
    var shallow: [DiskKey: [(Int, [String])]] = [:]
    var hardLinks: Set<DiskKey> = []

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
    private(set) var truncated = false

    init(_ limit: Int) { self.limit = limit }

    mutating func add(bytes: Int64, _ value: @autoclosure () -> Entry) {
        if entries.count >= limit { truncated = true }
        guard bytes >= threshold else { return }
        let item = value()
        entries.append((item.id, item))
        if entries.count == 2 * limit { trim() }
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

/// One open directory per level. Swift worker threads have small stacks, even on deep source trees.
private final class Folder {
    let fd: Int32
    let stream: UnsafeMutablePointer<DIR>
    let url: URL
    let filters: [(Int, [String])]
    let showChildren: Bool
    let inBuild: Bool
    var total = Tally()

    init?(_ fd: Int32, url: URL, filters: [(Int, [String])], showChildren: Bool, inBuild: Bool) {
        guard let stream = fdopendir(fd) else { return nil }
        self.fd = fd
        self.stream = stream
        self.url = url
        self.filters = filters
        self.showChildren = showChildren
        self.inBuild = inBuild
    }

    deinit { closedir(stream) }
}

private final class Walker {
    let index: Int
    let root: InventoryRoot
    let key: DiskKey
    let plan: ScanPlan
    let now: Date
    let owner = geteuid()
    let reviewAllowed: Bool
    var summary: InventorySummary
    var children = Largest<InventoryItem>(200)
    var groups = Largest<InventoryItem>(200)
    var candidates = Largest<InventoryCandidate>(1_000)
    var visited = 0

    init(index: Int, root: InventoryRoot, key: DiskKey, plan: ScanPlan, now: Date) {
        self.index = index
        self.root = root
        self.key = key
        self.plan = plan
        self.now = now
        reviewAllowed =
            root.review != .none && !root.groupBuilds && !root.url.path.hasPrefix("/private/tmp/")
            && !root.url.pathComponents.contains { Self.protectedFolders.contains($0.lowercased()) }
        summary = InventorySummary(root: root)
    }

    func run() throws -> InventorySummary {
        if root.scope == .recursive && plan.recursive[key] != index { return summary }
        do {
            let (fd, current) = try openRoot(root.url)
            guard key == current else {
                close(fd)
                throw POSIXError(.ESTALE)
            }
            let total = try walk(fd)
            summary.bytes = total.bytes
            summary.fileCount = total.count
            summary.lastModified = total.latest
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            summary.record(error.localizedDescription)
        }
        summary.children = children.result()
        summary.childrenTruncated = children.truncated
        summary.buildGroups = groups.result()
        summary.buildGroupsTruncated = groups.truncated
        summary.candidates = candidates.result()
        summary.candidatesTruncated = candidates.truncated
        return summary
    }

    private func walk(_ fd: Int32) throws -> Tally {
        guard
            let start = Folder(
                fd, url: root.url, filters: plan.shallow[key] ?? [], showChildren: true, inBuild: false
            )
        else {
            accessIssue(root.url.lastPathComponent)
            close(fd)
            return Tally()
        }
        try Task.checkCancellation()
        var stack = [start]
        while let current = stack.last {
            errno = 0
            guard let entry = readdir(current.stream) else {
                if errno != 0 { accessIssue(current.url.lastPathComponent) }
                stack.removeLast()
                if let parent = stack.last { finish(current, in: parent) }
                continue
            }
            visited += 1
            if visited.isMultiple(of: 256) { try Task.checkCancellation() }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }
            guard let name else {
                summary.record("Skipped an unreadable filename.")
                continue
            }
            if name == "." || name == ".." { continue }
            let selected = current.filters.first { rule in rule.1.contains { fnmatch($0, name, 0) == 0 } }?.0
            if root.scope != .recursive && selected != index { continue }
            var info = stat()
            guard fstatat(current.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                accessIssue(name)
                continue
            }
            guard info.st_dev == key.device, info.st_uid == owner else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                guard root.scope == .recursive, plan.recursive[DiskKey(info)] == nil else { continue }
                if stack.count > 128 {
                    summary.record("Skipped folders deeper than 128 levels.")
                } else if let child = openChild(
                    name, in: current, expected: DiskKey(info), atRoot: current === start)
                {
                    stack.append(child)
                }
            case S_IFREG:
                guard selected == nil || selected == index, includeLink(info) else { continue }
                record(name, in: current, info: info, atRoot: current === start)
            default:
                continue
            }
        }
        return start.total
    }

    private func openChild(_ name: String, in parent: Folder, expected: DiskKey, atRoot: Bool) -> Folder? {
        let fd = openat(parent.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            accessIssue(name)
            return nil
        }
        var opened = stat()
        guard fstat(fd, &opened) == 0, DiskKey(opened) == expected, opened.st_uid == owner else {
            close(fd)
            summary.record("A folder changed while scanning.")
            return nil
        }
        let inBuild = parent.inBuild || (root.groupBuilds && Self.buildFolders.contains(name))
        let drillDown = atRoot && root.groupBuilds && !inBuild && !hasGitMarker(fd)
        guard
            let child = Folder(
                fd, url: parent.url.appendingPathComponent(name, isDirectory: true),
                filters: plan.shallow[expected] ?? [], showChildren: drillDown, inBuild: inBuild
            )
        else {
            accessIssue(name)
            close(fd)
            return nil
        }
        return child
    }

    private func finish(_ folder: Folder, in parent: Folder) {
        let total = folder.total
        parent.total.add(total)
        if parent.showChildren && !folder.showChildren {
            children.add(bytes: total.bytes, total.item(folder.url, directory: true))
        }
        if folder.inBuild && !parent.inBuild {
            summary.buildBytes += total.bytes
            groups.add(bytes: total.bytes, total.item(folder.url, directory: true))
        }
    }

    private func record(_ name: String, in folder: Folder, info: stat, atRoot: Bool) {
        let bytes = info.st_blocks * 512
        let modified = modifiedDate(info)
        let tally = Tally(bytes: bytes, count: 1, latest: modified)
        folder.total.add(tally)
        let hour = Date(timeIntervalSince1970: floor(Double(info.st_mtimespec.tv_sec) / 3600) * 3600)
        if summary.buckets.count < 100_000 || summary.buckets[hour] != nil {
            summary.buckets[hour, default: 0] += bytes
        } else {
            summary.record("The modification history exceeds 100,000 distinct hours.")
        }
        if folder.showChildren {
            children.add(
                bytes: bytes,
                tally.item(folder.url.appendingPathComponent(name, isDirectory: false), directory: false)
            )
        }
        if atRoot, reviewAllowed,
            let candidate = InventoryCandidate(root: root, key: key, name: name, info: info, now: now)
        {
            summary.candidateBytes += bytes
            summary.candidateCount += 1
            candidates.add(bytes: bytes, candidate)
        }
    }

    private func hasGitMarker(_ fd: Int32) -> Bool {
        var info = stat()
        return fstatat(fd, ".git", &info, AT_SYMLINK_NOFOLLOW) == 0
    }

    private func includeLink(_ info: stat) -> Bool {
        if info.st_nlink == 1 { return true }
        let key = DiskKey(info)
        if plan.hardLinks.contains(key) { return false }
        guard plan.hardLinks.count < 200_000 else {
            summary.record("Skipped additional hard-linked files after 200,000 distinct inodes.")
            return false
        }
        plan.hardLinks.insert(key)
        return true
    }

    private func accessIssue(_ name: String) {
        guard summary.issues.count < 6 else { return }
        let message = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO).localizedDescription
        summary.record("\(name) — \(message)")
    }

    private static let protectedFolders: Set<String> = Set(buildFolders.map { $0.lowercased() }).union([
        "worktrees", "sessions", "projects", ".git",
    ])

    private static let buildFolders: Set<String> = [
        ".build", ".gradle", ".next", ".nuxt", ".turbo",
        "DerivedData", "build", "dist", "node_modules", "target",
    ]
}
