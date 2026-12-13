import Darwin
import Foundation

/// Size and freshness of a directory tree, measured without following symlinks or crossing devices.
package struct TreeStats: Sendable, Hashable {
    /// Allocated bytes (st_blocks × 512), each hard-linked inode counted once.
    package var bytes: Int64 = 0
    package var files = 0
    /// Newest modification or status change of any entry, the root included. Copies and extractions can backdate
    /// mtime, but ctime always records when the entry last changed on this disk.
    package var newest: Date?
    /// False when the walk hit an unreadable entry, the entry limit, the deadline or task cancellation.
    package var complete = true
    /// True when something below the root carries a keep marker or protected name (`TidyPolicy.keeps(_:)`), so the
    /// tree as a whole must not be removed.
    package var kept = false

    package init() {}

    /// Walk `url` with fts (physical, one device). Stops at `limit` entries, `deadline` or cancellation of the current
    /// task, marking the result incomplete. Cloud-only folders are skipped and nothing is downloaded.
    package static func measure(_ url: URL, limit: Int = 5_000_000, deadline: Date? = nil) -> TreeStats {
        TreeWalk.of(url, limit: limit, deadline: deadline).stats
    }
}

/// One walk of a tree, everything rules read from it, and what a later survey needs to trust it again. During a
/// survey a complete walk is kept in `SurveyCache.current`; it is reused while FSEvents reports nothing changed
/// below the root, the root's own identity is the same and every hard-linked file inside is unchanged.
struct TreeWalk: Codable, Sendable {
    var bytes: Int64 = 0
    var files = 0
    var entries = 0
    /// Newest of each entry's mtime and ctime, as seconds and nanoseconds.
    var newestSeconds: Int?
    var newestNanoseconds = 0
    var complete = true
    var kept = false
    /// A `.git` entry sits somewhere below the root.
    var checkout = false
    /// A cloud-only folder was skipped rather than listed.
    var dataless = false
    var root: PathIdentity?
    /// Hard-linked files, which can change through a link outside the tree without an event inside it: inode,
    /// mtime and ctime in nanoseconds and blocks, packed. Checked by inode through `/.vol` before reuse.
    var links = Links()

    struct Links: Codable, Sendable, Equatable {
        var count = 0
        var packed = Data()

        mutating func add(_ info: stat) {
            count += 1
            let identity = PathIdentity(info)
            for value in [
                Int64(bitPattern: info.st_ino), identity.modified, identity.changed, Int64(info.st_blocks),
            ] {
                withUnsafeBytes(of: value.littleEndian) { packed.append(contentsOf: $0) }
            }
        }

        /// Every linked file still has the inode, times and blocks it had. One lstat per file, by inode.
        func unchanged(on device: Int32) -> Bool {
            packed.withUnsafeBytes { raw in
                var info = stat()
                var offset = 0
                while offset + 32 <= raw.count {
                    func field(_ index: Int) -> Int64 {
                        Int64(
                            littleEndian: raw.loadUnaligned(fromByteOffset: offset + index * 8, as: Int64.self))
                    }
                    let inode = UInt64(bitPattern: field(0))
                    guard lstat("/.vol/\(device)/\(inode)", &info) == 0, info.st_ino == inode else {
                        return false
                    }
                    let identity = PathIdentity(info)
                    guard identity.modified == field(1), identity.changed == field(2),
                        Int64(info.st_blocks) == field(3)
                    else { return false }
                    offset += 32
                }
                return true
            }
        }
    }

    var stats: TreeStats {
        var stats = TreeStats()
        stats.bytes = bytes
        stats.files = files
        stats.newest = newestSeconds.map {
            Date(timeIntervalSince1970: TimeInterval($0) + TimeInterval(newestNanoseconds) / 1e9)
        }
        stats.complete = complete
        stats.kept = kept
        return stats
    }

    /// The walk for `url`, from the survey's cache when nothing changed since it was kept, else from the survey's
    /// disk index or the resident indexer's shared one when it can answer, else from the disk.
    static func of(_ url: URL, limit: Int = 5_000_000, deadline: Date? = nil) -> TreeWalk {
        guard let cache = SurveyCache.current, let place = cache.place(url.path) else {
            return indexed(url, limit: limit) ?? walk(url, limit: limit, deadline: deadline)
        }
        if let kept = cache.walk(place.key), kept.root == place.identity, kept.entries <= limit,
            kept.links.unchanged(on: place.identity.device)
        {
            return kept
        }
        if let indexed = indexed(url, limit: limit) { return indexed }
        var fresh = walk(url, limit: limit, deadline: deadline)
        fresh.root = place.identity
        if fresh.complete && fresh.links.count <= SurveyCache.linkLimit { cache.remember(fresh, at: place.key) }
        return fresh
    }

    private static func indexed(_ url: URL, limit: Int) -> TreeWalk? {
        DiskIndex.current?.walk(url, limit: limit) ?? SharedIndex.current?.walk(url, limit: limit)
    }

    static func walk(_ url: URL, limit: Int, deadline: Date?) -> TreeWalk {
        var walk = TreeWalk()
        let path = url.path
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            walk.complete = false
            return walk
        }
        var seen = Set<UInt64>()
        let previous = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        setiopolicy_np(
            IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer {
            if previous >= 0 {
                setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, previous)
            }
        }
        let options = FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR
        let paths = [strdup(path), nil]
        defer { free(paths[0]) }
        guard let stream = fts_open(paths.map { UnsafeMutablePointer($0) }, options, nil) else {
            walk.complete = false
            return walk
        }
        defer { fts_close(stream) }
        var newest: (Int, Int)?
        while let entry = fts_read(stream) {
            walk.entries += 1
            if walk.entries > limit
                || (walk.entries & 1023 == 0 && (Task.isCancelled || deadline.map { Date() > $0 } == true))
            {
                walk.complete = false
                break
            }
            let info = Int32(entry.pointee.fts_info)
            switch info {
            case FTS_DNR, FTS_ERR, FTS_NS:
                walk.complete = false
                continue
            case FTS_DP:
                continue
            default: break
            }
            if entry.pointee.fts_level > 0, let path = entry.pointee.fts_path {
                let name = Self.name(path, Int(entry.pointee.fts_pathlen))
                if TidyPolicy.keeps(name) { walk.kept = true }
                if name == ".git" { walk.checkout = true }
            }
            guard let st = entry.pointee.fts_statp?.pointee else { continue }
            if info == FTS_D && st.st_flags & UInt32(SF_DATALESS) != 0 {
                fts_set(stream, entry, FTS_SKIP)
                walk.dataless = true
            }
            let modified = (Int(st.st_mtimespec.tv_sec), st.st_mtimespec.tv_nsec)
            let status = (Int(st.st_ctimespec.tv_sec), st.st_ctimespec.tv_nsec)
            let changed = status > modified ? status : modified
            if newest.map({ changed > $0 }) ?? true { newest = changed }
            if st.st_nlink > 1 && (st.st_mode & S_IFMT) != S_IFDIR {
                guard seen.insert(UInt64(st.st_ino)).inserted else { continue }
                if walk.links.count <= SurveyCache.linkLimit { walk.links.add(st) }
            }
            walk.bytes &+= Int64(st.st_blocks) * 512
            if (st.st_mode & S_IFMT) == S_IFREG { walk.files += 1 }
        }
        walk.newestSeconds = newest?.0
        walk.newestNanoseconds = newest?.1 ?? 0
        return walk
    }

    private static func name(_ path: UnsafeMutablePointer<CChar>, _ length: Int) -> String {
        let bytes = UnsafeRawBufferPointer(start: path, count: length)
        let start = bytes.lastIndex(of: UInt8(ascii: "/")).map { $0 + 1 } ?? 0
        return String(decoding: bytes[start...], as: UTF8.self)
    }
}

/// Identity of a path at discovery time. Any change means someone touched it since.
package enum Fingerprint {
    /// "dev:ino:mtime_ns:ctime_ns" from lstat. Throws for symlinks and missing paths.
    package static func of(_ url: URL) throws -> String {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT) }
        guard (st.st_mode & S_IFMT) != S_IFLNK else { throw Failure("It’s a symbolic link.") }
        let m = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        let c = Int64(st.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(st.st_ctimespec.tv_nsec)
        return "\(st.st_dev):\(st.st_ino):\(m):\(c)"
    }

    /// Throws `Failure` unless `url` still has `fingerprint`.
    package static func verify(_ url: URL, _ fingerprint: String) throws {
        guard try of(url) == fingerprint else { throw Failure("It changed after MUTX found it.") }
    }
}

extension TidyContext {
    /// Why `url` must not be touched, or nil when the shared gates pass: owned by the user, no symlink in the path,
    /// not protected, not live. Rules add their own evidence on top.
    package func blocker(for url: URL) -> String? {
        let path = url.path
        guard path.hasPrefix("/"), !path.utf8.contains(0),
            !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else { return "The path isn’t absolute." }
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            return errno == ELOOP ? "The path contains a symbolic link." : "It can’t be opened."
        }
        var st = stat()
        let owned = fstat(fd, &st) == 0 && st.st_uid == geteuid()
        close(fd)
        guard owned else { return "It belongs to another user." }
        if policy.protects(url) { return "It’s protected." }
        if let holder = liveness.holder(of: url) {
            return holder.pid == 0
                ? "MUTX couldn’t check every process, so it treats this as in use."
                : "In use by \(holder.name) (\(holder.pid))."
        }
        return nil
    }
}

/// One directory entry from getattrlistbulk(2), shaped as the `stat` fields the scanners read.
struct DirectoryEntry {
    var name: String?
    var info = stat()
    /// Nonzero when the kernel could not read this entry's attributes.
    var error: Int32 = 0
    var isMountPoint = false
    var type: mode_t { info.st_mode & S_IFMT }
    var isDataless: Bool { info.st_flags & UInt32(SF_DATALESS) != 0 }
}

/// Lists a directory with one system call per batch instead of a stat per entry. One reader per thread.
final class DirectoryReader {
    private static let capacity = 256 * 1024
    private let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
    private var request = attrlist()

    init() {
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr =
            attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_DEVID) | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_MODTIME)
            | attrgroup_t(ATTR_CMN_CHGTIME) | attrgroup_t(ATTR_CMN_OWNERID) | attrgroup_t(ATTR_CMN_ACCESSMASK)
            | attrgroup_t(ATTR_CMN_FLAGS) | attrgroup_t(ATTR_CMN_FILEID)
        request.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)
        request.fileattr =
            attrgroup_t(ATTR_FILE_LINKCOUNT) | attrgroup_t(ATTR_FILE_ALLOCSIZE)
            | attrgroup_t(ATTR_FILE_DATALENGTH)
    }

    deinit { buffer.deallocate() }

    /// Calls `body` for every entry of the open directory `fd`. Returns 0, or the errno that ended the listing early.
    func read(_ fd: Int32, _ body: (inout DirectoryEntry) throws -> Void) rethrows -> Int32 {
        var entry = DirectoryEntry()
        while true {
            let count = getattrlistbulk(fd, &request, buffer, Self.capacity, 0)
            if count < 0 {
                if errno == EINTR { continue }
                return errno
            }
            if count == 0 { return 0 }
            var cursor = UnsafeRawPointer(buffer)
            for _ in 0..<count {
                Self.parse(cursor, into: &entry)
                try body(&entry)
                cursor += Int(cursor.loadUnaligned(as: UInt32.self))
            }
        }
    }

    /// Without FSOPT_PACK_INVAL_ATTRS only the attributes in the returned set are packed, in bit order.
    private static func parse(_ start: UnsafeRawPointer, into entry: inout DirectoryEntry) {
        var field = start + 4
        let returned = field.loadUnaligned(as: attribute_set_t.self)
        field += MemoryLayout<attribute_set_t>.size
        func has(_ bits: attrgroup_t, _ flag: Int32) -> Bool { bits & attrgroup_t(flag) != 0 }
        func take<T>(_: T.Type) -> T {
            defer { field += MemoryLayout<T>.size }
            return field.loadUnaligned(as: T.self)
        }
        let common = returned.commonattr
        entry = DirectoryEntry()
        if common & attrgroup_t(ATTR_CMN_ERROR) != 0 { entry.error = Int32(bitPattern: take(UInt32.self)) }
        if has(common, ATTR_CMN_NAME) {
            let reference = field.loadUnaligned(as: attrreference_t.self)
            entry.name = String(
                validatingCString: (field + Int(reference.attr_dataoffset)).assumingMemoryBound(to: CChar.self))
            field += MemoryLayout<attrreference_t>.size
        }
        if has(common, ATTR_CMN_DEVID) { entry.info.st_dev = take(dev_t.self) }
        var type = mode_t(0)
        if has(common, ATTR_CMN_OBJTYPE) {
            switch take(fsobj_type_t.self) {
            case fsobj_type_t(VREG.rawValue): type = S_IFREG
            case fsobj_type_t(VDIR.rawValue): type = S_IFDIR
            case fsobj_type_t(VLNK.rawValue): type = S_IFLNK
            default: type = S_IFIFO
            }
        }
        if has(common, ATTR_CMN_MODTIME) { entry.info.st_mtimespec = take(timespec.self) }
        if has(common, ATTR_CMN_CHGTIME) { entry.info.st_ctimespec = take(timespec.self) }
        if has(common, ATTR_CMN_OWNERID) { entry.info.st_uid = take(uid_t.self) }
        if has(common, ATTR_CMN_ACCESSMASK) {
            entry.info.st_mode = mode_t(truncatingIfNeeded: take(UInt32.self)) & 0o7777
        }
        entry.info.st_mode |= type
        if has(common, ATTR_CMN_FLAGS) { entry.info.st_flags = take(UInt32.self) }
        if has(common, ATTR_CMN_FILEID) { entry.info.st_ino = take(UInt64.self) }
        if has(returned.dirattr, ATTR_DIR_MOUNTSTATUS) {
            entry.isMountPoint = take(UInt32.self) & UInt32(DIR_MNTSTATUS_MNTPOINT) != 0
        }
        let file = returned.fileattr
        if has(file, ATTR_FILE_LINKCOUNT) {
            entry.info.st_nlink = nlink_t(truncatingIfNeeded: take(UInt32.self))
        }
        if has(file, ATTR_FILE_ALLOCSIZE) { entry.info.st_blocks = blkcnt_t(take(off_t.self) / 512) }
        if has(file, ATTR_FILE_DATALENGTH) { entry.info.st_size = take(off_t.self) }
    }
}

/// A bounded set of threads sharing a job stack. Jobs may add more jobs; `run` returns once none are left.
final class WorkPool<Job>: @unchecked Sendable {
    let workers: Int
    private let condition = NSCondition()
    private var jobs: [Job] = []
    private var busy = 0
    private var waiting = 0
    private var stopped = false

    init(workers: Int) { self.workers = max(1, workers) }

    func add(_ job: Job) {
        condition.lock()
        jobs.append(job)
        condition.signal()
        condition.unlock()
    }

    /// True when a worker sits idle, so splitting off a subtree would add parallelism.
    var wantsWork: Bool {
        condition.lock()
        defer { condition.unlock() }
        return waiting > jobs.count
    }

    var isStopped: Bool {
        condition.lock()
        defer { condition.unlock() }
        return stopped
    }

    /// Runs `process` on `workers` threads at the caller's quality of service. `tick` runs on the calling
    /// thread about ten times a second; if it throws, the pool stops and the error is rethrown once every worker returns.
    /// Dedicated threads, because the caller blocks: queued blocks could starve behind blocked pool threads.
    func run(_ process: @escaping @Sendable (Job) -> Void, tick: () throws -> Void) throws {
        let group = DispatchGroup()
        let priority = Thread.current.qualityOfService
        for _ in 0..<workers {
            group.enter()
            let thread = Thread {
                self.work(process)
                group.leave()
            }
            thread.qualityOfService = priority
            thread.start()
        }
        do {
            while group.wait(timeout: .now() + 0.1) == .timedOut { try tick() }
        } catch {
            stop()
            group.wait()
            throw error
        }
    }

    /// Jobs a stopped pool never ran, so their owner can release them.
    func drain() -> [Job] {
        condition.lock()
        defer { condition.unlock() }
        defer { jobs.removeAll() }
        return jobs
    }

    func stop() {
        condition.lock()
        stopped = true
        condition.broadcast()
        condition.unlock()
    }

    private func work(_ process: (Job) -> Void) {
        // Listing must never download cloud-only files or folders.
        setiopolicy_np(
            IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        condition.lock()
        while !stopped {
            if let job = jobs.popLast() {
                busy += 1
                condition.unlock()
                process(job)
                condition.lock()
                busy -= 1
            } else if busy == 0 {
                break
            } else {
                waiting += 1
                condition.wait()
                waiting -= 1
            }
        }
        condition.broadcast()
        condition.unlock()
    }
}

/// Each worker holds one descriptor per directory level, more than the default limit of 256 allows.
let descriptorsReady: Void = {
    var limit = rlimit()
    guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
    let wanted = min(limit.rlim_max, rlim_t(OPEN_MAX), 4_096)
    if limit.rlim_cur < wanted {
        limit.rlim_cur = wanted
        setrlimit(RLIMIT_NOFILE, &limit)
    }
}()
