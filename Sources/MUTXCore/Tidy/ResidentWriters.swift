import Darwin
import Foundation

/// Regular files the person's processes hold open for writing. FSEvents reports a file's new contents only when the
/// last writer closes or unmaps it, so a session log or database that stays open would never grow in the index.
/// The resident indexer lists them every few seconds and reads again the folders of those whose allocation changed.
package enum OpenWriters {
    package struct File: Hashable, Sendable {
        package let device: Int32
        package let inode: UInt64
        /// Allocated bytes, from the vnode's own stat when it was listed.
        package let bytes: Int64
        package let path: String
    }

    /// `FWRITE` in `fi_openflags`; the user-space headers only define it for the kernel.
    private static let write: UInt32 = 0x0002

    /// Every regular file open for writing by a process of `user`. Processes that exit while they're inspected are
    /// skipped; the list only steers which folders are read again, so a missed file just waits for its close.
    package static func list(user: uid_t = getuid()) -> [File] {
        var files = Set<File>()
        for pid in processes(user: user) {
            guard let descriptors = descriptors(pid) else { continue }
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            for descriptor in descriptors where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
                var info = vnode_fdinfowithpath()
                guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size,
                    info.pfi.fi_openflags & write != 0
                else { continue }
                let stat = info.pvip.vip_vi.vi_stat
                guard UInt32(stat.vst_mode) & UInt32(S_IFMT) == UInt32(S_IFREG) else { continue }
                let path = withUnsafeBytes(of: info.pvip.vip_path) {
                    String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
                }
                guard path.hasPrefix("/") else { continue }
                files.insert(
                    File(
                        device: Int32(bitPattern: stat.vst_dev), inode: stat.vst_ino,
                        bytes: stat.vst_blocks * 512,
                        path: path))
            }
        }
        return Array(files)
    }

    private static func processes(user: uid_t) -> [pid_t] {
        for _ in 0..<4 {
            let needed = proc_listpids(UInt32(PROC_UID_ONLY), UInt32(user), nil, 0)
            guard needed > 0 else { return [] }
            var buffer = [pid_t](repeating: 0, count: Int(needed) / MemoryLayout<pid_t>.size + 256)
            let got = proc_listpids(
                UInt32(PROC_UID_ONLY), UInt32(user), &buffer, Int32(buffer.count * MemoryLayout<pid_t>.size))
            guard got > 0 else { return [] }
            let count = Int(got) / MemoryLayout<pid_t>.size
            if count < buffer.count { return buffer.prefix(count).filter { $0 > 0 } }
        }
        return []
    }

    private static func descriptors(_ pid: pid_t) -> [proc_fdinfo]? {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0))
        guard needed > 0 else { return nil }
        var capacity = needed / stride + 32
        while true {
            var buffer = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
            let listed = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &buffer, Int32(capacity * stride)))
            guard listed > 0 else { return nil }
            if listed / stride < capacity { return Array(buffer.prefix(listed / stride)) }
            capacity *= 2
        }
    }
}
