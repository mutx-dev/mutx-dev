import Darwin
import Foundation

/// Size and freshness of a directory tree, measured without following symlinks or crossing devices.
package struct TreeStats: Sendable, Hashable {
    /// Allocated bytes (st_blocks × 512), each hard-linked inode counted once.
    package var bytes: Int64 = 0
    package var files = 0
    /// Newest modification time of any entry, the root included.
    package var newest: Date?
    /// False when the walk hit an unreadable entry, the entry limit or the deadline.
    package var complete = true

    package init() {}

    /// Walk `url` with fts (physical, one device). Stops at `limit` entries or `deadline`, marking the result incomplete.
    package static func measure(_ url: URL, limit: Int = 5_000_000, deadline: Date? = nil) -> TreeStats {
        var stats = TreeStats()
        let path = url.path
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            stats.complete = false
            return stats
        }
        var seen = Set<UInt64>()
        let options = FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR
        let paths = [strdup(path), nil]
        defer { free(paths[0]) }
        guard let stream = fts_open(paths.map { UnsafeMutablePointer($0) }, options, nil) else {
            stats.complete = false
            return stats
        }
        defer { fts_close(stream) }
        var count = 0
        while let entry = fts_read(stream) {
            count += 1
            if count > limit || (count & 1023 == 0 && deadline.map { Date() > $0 } == true) {
                stats.complete = false
                break
            }
            let info = Int32(entry.pointee.fts_info)
            switch info {
            case FTS_DNR, FTS_ERR, FTS_NS:
                stats.complete = false
                continue
            case FTS_DP:
                continue
            default: break
            }
            guard let st = entry.pointee.fts_statp?.pointee else { continue }
            let modified = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
            if stats.newest.map({ modified > $0 }) ?? true { stats.newest = modified }
            if st.st_nlink > 1 && (st.st_mode & S_IFMT) != S_IFDIR {
                guard seen.insert(UInt64(st.st_ino)).inserted else { continue }
            }
            stats.bytes &+= Int64(st.st_blocks) * 512
            if (st.st_mode & S_IFMT) == S_IFREG { stats.files += 1 }
        }
        return stats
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
