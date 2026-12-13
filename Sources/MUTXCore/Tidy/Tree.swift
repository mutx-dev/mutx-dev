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

/// What removing a tree would give back, apart from its apparent size: APFS clones share blocks, a local snapshot
/// keeps what it captured, and a hard link elsewhere keeps its file. Measured with APFS's private size (bytes that
/// would be freed immediately if the file were deleted), which lists about 2.6 times slower than a plain walk, so
/// only for findings about to be planned or acted on.
package struct Freeable: Codable, Sendable, Hashable {
    /// Allocated bytes, each hard-linked file once, as a plain walk counts them.
    package var apparent: Int64 = 0
    /// Bytes removing it frees once nothing holds them: after Trash is emptied, for items moved there.
    package var bytes: Int64 = 0
    /// Bytes clones elsewhere still share.
    package var cloned: Int64 = 0
    /// Bytes only a local snapshot keeps.
    package var snapshotted: Int64 = 0
    /// Bytes of hard-linked files with a link outside the tree.
    package var linked: Int64 = 0
    /// False when it couldn't be measured in time or read whole; `bytes` is then the apparent size.
    package var measured = true

    package init() {}

    /// Apparent size only, for a finding that couldn't be measured.
    package static func unmeasured(_ bytes: Int64) -> Freeable {
        var freeable = Freeable()
        freeable.apparent = bytes
        freeable.bytes = bytes
        freeable.measured = false
        return freeable
    }

    /// Why it frees less than it shows, such as "the rest is shared with clones", or nil when it frees it all.
    package var reason: String? {
        guard measured else { return "MUTX couldn’t measure what it frees in time, so this is its full size" }
        let parts = [
            cloned > 0 ? "shared with clones" : nil, snapshotted > 0 ? "kept by a local snapshot" : nil,
            linked > 0 ? "hard-linked elsewhere" : nil,
        ].compactMap(\.self)
        guard !parts.isEmpty else { return nil }
        let listed =
            parts.count == 1
            ? parts[0] : parts.dropLast().joined(separator: ", ") + " or " + parts[parts.count - 1]
        return "the rest is " + listed
    }

    /// Walks `url` without following links or crossing devices. Nil when something in it can't be read, or it has
    /// more than `limit` entries or isn't done by `deadline`, so the caller falls back to the apparent size.
    /// Cloud-only folders are skipped and nothing is downloaded.
    package static func measure(_ url: URL, deadline: Date, limit: Int = 2_000_000) -> Freeable? {
        let path = url.path
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        let previous = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        setiopolicy_np(
            IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer {
            if previous >= 0 {
                setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, previous)
            }
        }
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        var tally = Tally()
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            guard let entry = file(path, info) else { return nil }
            tally.add(entry)
        case S_IFDIR:
            guard walk(path, device: info.st_dev, deadline: deadline, limit: limit, into: &tally) else {
                return nil
            }
        default:
            return Freeable()
        }
        return tally.result()
    }

    /// One file's numbers, read with getattrlist.
    private static func file(_ path: String, _ info: stat) -> DirectoryEntry? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        request.forkattr =
            attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) | attrgroup_t(ATTR_CMNEXT_CLONEID)
            | attrgroup_t(ATTR_CMNEXT_EXT_FLAGS)
            | attrgroup_t(ATTR_CMNEXT_CLONE_REFCNT)
        var buffer = [UInt8](repeating: 0, count: 128)
        let options = UInt32(FSOPT_NOFOLLOW) | UInt32(FSOPT_ATTR_CMN_EXTENDED)
        guard getattrlist(path, &request, &buffer, buffer.count, options) == 0 else { return nil }
        var entry = DirectoryEntry()
        entry.info = info
        buffer.withUnsafeBytes { raw in
            var field = raw.baseAddress! + 4
            let returned = field.loadUnaligned(as: attribute_set_t.self)
            field += MemoryLayout<attribute_set_t>.size
            func take<T>(_: T.Type) -> T {
                defer { field += MemoryLayout<T>.size }
                return field.loadUnaligned(as: T.self)
            }
            let extended = returned.forkattr
            if extended & attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) != 0 {
                entry.privateSize = Int64(take(off_t.self))
            }
            if extended & attrgroup_t(ATTR_CMNEXT_CLONEID) != 0 { entry.cloneID = take(UInt64.self) }
            if extended & attrgroup_t(ATTR_CMNEXT_EXT_FLAGS) != 0 { entry.extendedFlags = take(UInt64.self) }
            if extended & attrgroup_t(ATTR_CMNEXT_CLONE_REFCNT) != 0 { entry.clones = take(UInt32.self) }
        }
        return entry
    }

    private static func walk(_ path: String, device: dev_t, deadline: Date, limit: Int, into tally: inout Tally)
        -> Bool
    {
        let reader = DirectoryReader(privateSize: true)
        var pending = [path]
        var entries = 0
        while let folder = pending.popLast() {
            let fd = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var stopped = false
            let failure = reader.read(fd) { entry in
                entries += 1
                if entries > limit || (entries & 1023 == 0 && (Date() > deadline || Task.isCancelled)) {
                    stopped = true
                }
                guard !stopped, let name = entry.name else { return }
                if entry.error != 0 {
                    stopped = true
                    return
                }
                guard entry.info.st_dev == device else { return }
                switch entry.type {
                case S_IFDIR where !entry.isMountPoint && !entry.isDataless:
                    pending.append(folder + "/" + name)
                case S_IFREG where !entry.isDataless:
                    tally.add(entry)
                default:
                    break
                }
            }
            if failure != 0 || stopped || Date() > deadline { return false }
        }
        return true
    }

    /// Hard-linked files and full clones count only once all their links or clones are inside.
    private struct Tally {
        var freeable = Freeable()
        var links = [UInt64: (seen: Int, links: Int, entry: DirectoryEntry)]()
        var groups = [UInt64: (seen: Int, clones: Int, bytes: Int64)]()

        mutating func add(_ entry: DirectoryEntry) {
            let links = Int(entry.info.st_nlink)
            guard links <= 1 else {
                let known = self.links[entry.info.st_ino]
                self.links[entry.info.st_ino] = ((known?.seen ?? 0) + 1, links, entry)
                return
            }
            count(entry)
        }

        private mutating func count(_ entry: DirectoryEntry) {
            let bytes = Int64(entry.info.st_blocks) * 512
            freeable.apparent += bytes
            if entry.clones > 1 && entry.cloneID != 0 {
                let known = groups[entry.cloneID]
                groups[entry.cloneID] = ((known?.seen ?? 0) + 1, Int(entry.clones), bytes)
                return
            }
            let own = min(bytes, max(0, entry.privateSize ?? bytes))
            freeable.bytes += own
            if entry.extendedFlags & UInt64(EF_MAY_SHARE_BLOCKS) != 0 {
                freeable.cloned += bytes - own
            } else {
                freeable.snapshotted += bytes - own
            }
        }

        mutating func result() -> Freeable {
            for (seen, links, entry) in links.values {
                if seen >= links {
                    count(entry)
                } else {
                    let bytes = Int64(entry.info.st_blocks) * 512
                    freeable.apparent += bytes
                    freeable.linked += bytes
                }
            }
            for (seen, clones, bytes) in groups.values {
                // Every full clone of this data is inside, so its blocks go with them, once.
                if seen >= clones {
                    freeable.bytes += bytes
                    freeable.cloned += bytes * Int64(seen - 1)
                } else {
                    freeable.cloned += bytes * Int64(seen)
                }
            }
            return freeable
        }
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
    /// With a reader made for private sizes: bytes no clone or snapshot shares, the data stream's clone id, how
    /// many full clones share it and the extended flags (`EF_*`).
    var privateSize: Int64?
    var cloneID: UInt64 = 0
    var clones: UInt32 = 0
    var extendedFlags: UInt64 = 0
    var type: mode_t { info.st_mode & S_IFMT }
    var isDataless: Bool { info.st_flags & UInt32(SF_DATALESS) != 0 }
}

/// Lists a directory with one system call per batch instead of a stat per entry. One reader per thread.
final class DirectoryReader {
    private static let capacity = 256 * 1024
    private let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
    private var request = attrlist()

    /// With `privateSize`, files also report APFS's private size, clone id, clone count and extended flags, which
    /// makes listing about 2.6 times slower: only for candidates, never for the index.
    init(privateSize: Bool = false) {
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        if privateSize {
            request.forkattr =
                attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) | attrgroup_t(ATTR_CMNEXT_CLONEID)
                | attrgroup_t(ATTR_CMNEXT_EXT_FLAGS) | attrgroup_t(ATTR_CMNEXT_CLONE_REFCNT)
        }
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
        // Extended common attributes come last, in the fork group's place.
        let extended = returned.forkattr
        if has(extended, ATTR_CMNEXT_PRIVATESIZE) { entry.privateSize = Int64(take(off_t.self)) }
        if has(extended, ATTR_CMNEXT_CLONEID) { entry.cloneID = take(UInt64.self) }
        if has(extended, ATTR_CMNEXT_EXT_FLAGS) { entry.extendedFlags = take(UInt64.self) }
        if has(extended, ATTR_CMNEXT_CLONE_REFCNT) { entry.clones = take(UInt32.self) }
    }
}

/// A bounded set of threads sharing a job stack. Jobs may add more jobs; `run` returns once none are left.
/// The worker a pool thread runs as, so `WorkPool.open` can tell when the pool wrote it off. Its fields are only
/// touched under the pool's condition lock.
private final class PoolWorker: @unchecked Sendable {
    var abandoned = false
    var blockedPath: String?
    var blockedSince: UInt64 = 0
}

private let poolWorkerKey = "dev.mutx.workpool.worker"

final class WorkPool<Job>: @unchecked Sendable {
    let workers: Int
    /// How long one open may wait before its worker is written off and replaced. macOS holds open() while it
    /// asks for a permission (Media & Apple Music, Photos, other apps' data), and a process with no window, such
    /// as the resident indexer, waits on that request indefinitely.
    var stallLimit: TimeInterval = 1
    private let condition = NSCondition()
    private var jobs: [Job] = []
    private var busy = 0
    private var waiting = 0
    private var stopped = false
    /// Workers that will still take jobs: neither finished nor written off.
    private var running = 0
    private var active: [PoolWorker] = []
    private var written: [String] = []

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

    /// Folders whose open was still waiting when its worker was written off. They aren't walked.
    var stalled: [String] {
        condition.lock()
        defer { condition.unlock() }
        return written
    }

    /// Opens `path` through `call`, which returns a descriptor or -1. Returns the descriptor and errno, or nil
    /// when the pool wrote this worker off while it waited; the caller then stops, and a late descriptor is closed.
    func open(_ path: String, _ call: () -> Int32) -> (fd: Int32, error: Int32)? {
        guard let worker = Thread.current.threadDictionary[poolWorkerKey] as? PoolWorker else {
            let fd = call()
            return (fd, errno)
        }
        condition.lock()
        worker.blockedPath = path
        worker.blockedSince = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        condition.unlock()
        let fd = call()
        let code = errno
        condition.lock()
        worker.blockedPath = nil
        let gone = worker.abandoned
        condition.unlock()
        if gone {
            if fd >= 0 { close(fd) }
            return nil
        }
        return (fd, code)
    }

    /// Runs `process` on `workers` threads at the caller's quality of service. `tick` runs on the calling
    /// thread about ten times a second; if it throws, the pool stops and the error is rethrown once every worker returns.
    /// Dedicated threads, because the caller blocks: queued blocks could starve behind blocked pool threads.
    /// A worker stuck in `open` past `stallLimit` is written off and replaced, so one permission request can't
    /// hold the walk.
    func run(_ process: @escaping @Sendable (Job) -> Void, tick: () throws -> Void) throws {
        let priority = Thread.current.qualityOfService
        condition.lock()
        for _ in 0..<workers { spawn(process, priority) }
        condition.unlock()
        do {
            while true {
                condition.lock()
                if running > 0 {
                    writeOffStalled(process, priority)
                    _ = condition.wait(until: Date(timeIntervalSinceNow: 0.1))
                }
                let done = running == 0
                condition.unlock()
                if done { break }
                try tick()
            }
        } catch {
            stop()
            condition.lock()
            while running > 0 { condition.wait() }
            condition.unlock()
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

    /// Called with the lock held.
    private func spawn(_ process: @escaping @Sendable (Job) -> Void, _ priority: QualityOfService) {
        let worker = PoolWorker()
        running += 1
        active.append(worker)
        let thread = Thread {
            Thread.current.threadDictionary[poolWorkerKey] = worker
            self.work(process, worker)
        }
        thread.qualityOfService = priority
        thread.start()
    }

    /// Called with the lock held. The written-off worker's job counts as finished; its folder stays unwalked.
    private func writeOffStalled(_ process: @escaping @Sendable (Job) -> Void, _ priority: QualityOfService) {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let limit = UInt64(stallLimit * 1_000_000_000)
        for worker in active {
            guard let path = worker.blockedPath, now - worker.blockedSince > limit else { continue }
            worker.abandoned = true
            written.append(path)
            active.removeAll { $0 === worker }
            running -= 1
            busy -= 1
            if !stopped { spawn(process, priority) }
        }
        condition.broadcast()
    }

    private func work(_ process: (Job) -> Void, _ worker: PoolWorker) {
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
                // Written off while it ran: the pool already counted the job and replaced this thread.
                if worker.abandoned { break }
                busy -= 1
            } else if busy == 0 {
                break
            } else {
                waiting += 1
                condition.wait()
                waiting -= 1
            }
        }
        if !worker.abandoned {
            running -= 1
            active.removeAll { $0 === worker }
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
