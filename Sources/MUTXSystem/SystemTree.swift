import Darwin
import Foundation

/// What a walk of one folder found: allocated size, the newest change and whether anything inside is kept.
/// Never follows symbolic links or crosses into another volume.
package struct SystemTree: Sendable, Equatable {
    package var bytes: Int64 = 0
    /// The newest modification or status change of any entry, the root included.
    package var newest: Date?
    /// False when an entry couldn't be read or the deadline passed.
    package var complete = true
    /// True when an entry's name protects what contains it (`.mutx-keep`, `UNREAD…`, Time Machine).
    package var kept = false
    package var entries = 0

    package init() {}

    package static func measure(_ path: String, deadline: Date = .distantFuture) -> SystemTree {
        var tree = SystemTree()
        guard let copy = strdup(path) else {
            tree.complete = false
            return tree
        }
        defer { free(copy) }
        var roots: [UnsafeMutablePointer<CChar>?] = [copy, nil]
        guard let fts = fts_open(&roots, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil) else {
            tree.complete = false
            return tree
        }
        defer { fts_close(fts) }
        var linked = Set<[UInt64]>()
        while let entry = fts_read(fts) {
            let info = Int32(entry.pointee.fts_info)
            if info == FTS_DP { continue }
            if info == FTS_DNR || info == FTS_ERR || info == FTS_NS || info == FTS_NSOK {
                tree.complete = false
                continue
            }
            if tree.entries & 1023 == 0, Date() > deadline {
                tree.complete = false
                break
            }
            tree.entries += 1
            if let path = entry.pointee.fts_path {
                let bytes = UnsafeRawBufferPointer(start: path, count: Int(entry.pointee.fts_pathlen))
                let start = bytes.lastIndex(of: UInt8(ascii: "/")).map { $0 + 1 } ?? 0
                if SystemKeep.keeps(String(decoding: bytes[start...], as: UTF8.self)) { tree.kept = true }
            }
            guard let stat = entry.pointee.fts_statp?.pointee else { continue }
            let changed = max(Self.date(stat.st_mtimespec), Self.date(stat.st_ctimespec))
            if tree.newest.map({ changed > $0 }) ?? true { tree.newest = changed }
            if stat.st_mode & S_IFMT != S_IFDIR, stat.st_nlink > 1 {
                guard linked.insert([UInt64(stat.st_dev), stat.st_ino]).inserted else { continue }
            }
            tree.bytes &+= Int64(stat.st_blocks) * 512
        }
        return tree
    }

    package static func date(_ time: timespec) -> Date {
        Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1e9)
    }
}

/// Names that protect whatever contains them. MUTX's policy uses the same list.
package enum SystemKeep {
    package static func keeps(_ name: String) -> Bool {
        if name == ".mutx-keep" || name.hasPrefix("UNREAD") { return true }
        let folded = name.lowercased()
        return folded == "archives-offline" || folded == "backups.backupdb" || folded.hasSuffix(".backupbundle")
            || folded == ".timemachine"
    }

    /// True when `path` or a folder above it holds a `.mutx-keep` marker, or one can't be checked.
    package static func marked(above path: String) -> Bool {
        var folder = (path as NSString).deletingLastPathComponent
        while true {
            var info = stat()
            let marker = folder == "/" ? "/.mutx-keep" : folder + "/.mutx-keep"
            if lstat(marker, &info) == 0 || (errno != ENOENT && errno != ENOTDIR) { return true }
            guard folder != "/" else { return false }
            folder = (folder as NSString).deletingLastPathComponent
        }
    }
}

/// "dev:ino:mtime_ns:ctime_ns", the identity every MUTX finding carries.
package enum SystemFingerprint {
    package static func of(_ info: stat) -> String {
        let m = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        let c = Int64(info.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(info.st_ctimespec.tv_nsec)
        return "\(info.st_dev):\(info.st_ino):\(m):\(c)"
    }
}
