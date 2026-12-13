import Darwin
import Foundation

/// Every path any process on the Mac holds: working directories, executables, open and mapped files. The helper
/// takes one as root before it moves anything, so a process of another user or of the system counts too.
package struct SystemCensus: Sendable {
    /// Normalized, sorted bytewise.
    private let keys: [[UInt8]]
    /// False when some process couldn't be inspected. Then everything counts as held.
    package let complete: Bool

    package init(paths: [String], complete: Bool) {
        keys = paths.map(Self.key).sorted { $0.lexicographicallyPrecedes($1) }
        self.complete = complete
    }

    /// True when a process holds `path` or anything inside it, or the census is incomplete.
    package func holds(_ path: String) -> Bool {
        guard complete else { return true }
        let key = Self.key(path)
        var low = 0
        var high = keys.count
        while low < high {
            let middle = (low + high) / 2
            if keys[middle].lexicographicallyPrecedes(key) { low = middle + 1 } else { high = middle }
        }
        guard low < keys.count else { return false }
        return keys[low] == key || keys[low].starts(with: key + [UInt8(ascii: "/")])
    }

    /// Paths through the data volume's firmlink name the same files as their short form.
    private static func key(_ path: String) -> [UInt8] {
        var path = path
        if path.hasPrefix("/System/Volumes/Data/") { path.removeFirst("/System/Volumes/Data".count) }
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return Array(path.precomposedStringWithCanonicalMapping.lowercased().utf8)
    }

    /// Inspects `pids`, or every process when nil.
    package static func capture(pids: [pid_t]? = nil) -> SystemCensus {
        guard let pids = pids ?? all() else { return SystemCensus(paths: [], complete: false) }
        var paths: [String] = []
        var complete = true
        for pid in pids where pid > 0 {
            switch inspect(pid) {
            case .gone: continue
            case .failed: complete = false
            case .held(let found): paths += found
            }
        }
        return SystemCensus(paths: paths, complete: complete)
    }

    private static func all() -> [pid_t]? {
        for _ in 0..<4 {
            let needed = proc_listallpids(nil, 0)
            guard needed > 0 else { return nil }
            var buffer = [pid_t](repeating: 0, count: Int(needed) + 256)
            let got = proc_listallpids(&buffer, Int32(buffer.count * MemoryLayout<pid_t>.size))
            guard got > 0 else { return nil }
            if Int(got) < buffer.count { return Array(buffer.prefix(Int(got))) }
        }
        return nil
    }

    private enum Inspection {
        case gone, failed
        case held([String])
    }

    /// Executables here come from the sealed system volume. macOS hides some of their open files even from root.
    private static let sealed = ["/System/", "/usr/libexec/", "/usr/sbin/", "/usr/bin/", "/sbin/", "/bin/"]

    private static func inspect(_ pid: pid_t) -> Inspection {
        func lost() -> Inspection { errno == ESRCH ? .gone : .failed }
        var paths: [String] = []
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        var executable: String?
        if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
            executable = String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
            paths.append(executable ?? "")
        } else if errno != ENOENT {
            return lost()
        }
        let system = executable.map { path in sealed.contains { path.hasPrefix($0) } } == true

        var directory = proc_vnodepathinfo()
        let directorySize = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &directory, directorySize) == directorySize else {
            return lost()
        }
        paths.append(string(directory.pvi_cdir.vip_path))

        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0))
        guard needed >= 0 else { return lost() }
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: needed / stride + 64)
        let listed = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, Int32(descriptors.count * stride)))
        guard listed >= 0 else { return lost() }
        let fileSize = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        for descriptor in descriptors.prefix(listed / stride)
        where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var file = vnode_fdinfowithpath()
            if proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &file, fileSize) == fileSize {
                paths.append(string(file.pvip.vip_path))
            } else if errno == ESRCH {
                return .gone
            } else if !(errno == EBADF || (errno == EPERM && system)) {
                return .failed
            }
        }

        var address: UInt64 = 0
        let regionSize = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
        while true {
            var region = proc_regionwithpathinfo()
            // PROC_PIDREGIONPATHINFO2 (22) visits only file-backed regions. It returns 0 with EINVAL past the last.
            let got = proc_pidinfo(pid, 22, address, &region, regionSize)
            if got != regionSize {
                if (got == 0 && errno == EINVAL) || (errno == EPERM && system) { break }
                return lost()
            }
            let path = string(region.prp_vip.vip_path)
            if !path.hasPrefix("/System/") && !path.hasPrefix("/usr/lib/") { paths.append(path) }
            let next = region.prp_prinfo.pri_address &+ region.prp_prinfo.pri_size
            guard next > address else { break }
            address = next
        }
        return .held(paths.filter { !$0.isEmpty })
    }

    private static func string<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
