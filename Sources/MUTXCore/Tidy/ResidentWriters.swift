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
        /// Nil unless `wantsPath` asked for it.
        package var path: String?
    }

    /// `FWRITE` in `fi_openflags`; the user-space headers only define it for the kernel.
    private static let write: UInt32 = 0x0002

    /// What a listing learned about one process, so the next can skip it while it writes nothing.
    package struct Process: Sendable {
        let started: UInt64
        let writes: UInt64
        let files: [File]
    }

    /// Every regular file open for writing by a process of `user`, once each. Processes that exit while they're
    /// inspected are skipped; the list only steers which folders are read again, so a missed file just waits for its
    /// close.
    ///
    /// Listing costs a system call per descriptor, tens of thousands on a busy Mac. With `previous`, a process whose
    /// logical writes haven't moved since that listing keeps the files it had then, unasked; writes through a
    /// mapping don't count there, so callers pass nil now and then. A path costs a name lookup too, so it's read
    /// only for the files `wantsPath` asks about.
    package static func list(
        user: uid_t = getuid(), previous: [pid_t: Process]? = nil, wantsPath: (File) -> Bool = { _ in true }
    ) -> (files: [File], processes: [pid_t: Process]) {
        var files = [Key: File]()
        var fresh = Set<Key>()
        var processes = [pid_t: Process]()
        let size = Int32(MemoryLayout<vnode_fdinfo>.size)
        let pathSize = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        for pid in self.processes(user: user) {
            let usage = writes(pid)
            if let usage, let known = previous?[pid], known.started == usage.started,
                known.writes == usage.writes
            {
                processes[pid] = known
                for file in known.files {
                    let key = Key(device: file.device, inode: file.inode)
                    if files[key] == nil { files[key] = file }
                }
                continue
            }
            guard let descriptors = descriptors(pid) else { continue }
            var own = [File]()
            for descriptor in descriptors where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
                var info = vnode_fdinfo()
                guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEINFO, &info, size) == size,
                    info.pfi.fi_openflags & write != 0
                else { continue }
                let stat = info.pvi.vi_stat
                guard UInt32(stat.vst_mode) & UInt32(S_IFMT) == UInt32(S_IFREG) else { continue }
                let key = Key(device: Int32(bitPattern: stat.vst_dev), inode: stat.vst_ino)
                var file = File(device: key.device, inode: key.inode, bytes: stat.vst_blocks * 512)
                if fresh.contains(key), let listed = files[key], listed.path != nil || !wantsPath(file) {
                    own.append(listed)
                    continue
                }
                if wantsPath(file) {
                    var named = vnode_fdinfowithpath()
                    guard
                        proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &named, pathSize)
                            == pathSize
                    else { continue }
                    let path = withUnsafeBytes(of: named.pvip.vip_path) {
                        String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
                    }
                    guard path.hasPrefix("/") else { continue }
                    file.path = path
                }
                files[key] = file
                fresh.insert(key)
                own.append(file)
            }
            if let usage { processes[pid] = Process(started: usage.started, writes: usage.writes, files: own) }
        }
        return (Array(files.values), processes)
    }

    /// When a process started and how many bytes it has written, through any descriptor.
    private static func writes(_ pid: pid_t) -> (started: UInt64, writes: UInt64)? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0 else { return nil }
        return (info.ri_proc_start_abstime, info.ri_logical_writes)
    }

    private struct Key: Hashable {
        let device: Int32
        let inode: UInt64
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
