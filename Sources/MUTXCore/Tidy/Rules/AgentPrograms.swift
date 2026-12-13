import Darwin
import Foundation

/// What the user's processes are running, for rules whose targets are programs rather than data.
enum AgentPrograms {
    /// Executable paths and absolute arguments (scripts such as `node …/_npx/<hash>/…/server.js`) of every process
    /// the user owns. Nil when some process couldn't be read, so callers fail closed.
    @Sendable static func running() -> [String]? {
        let uid = getuid()
        let needed = proc_listpids(UInt32(PROC_UID_ONLY), UInt32(uid), nil, 0)
        guard needed > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(needed) / MemoryLayout<pid_t>.size + 256)
        let got = proc_listpids(
            UInt32(PROC_UID_ONLY), UInt32(uid), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        let count = Int(got) / MemoryLayout<pid_t>.size
        // A full buffer means the list grew past it, so some processes went unseen.
        guard got > 0, count < pids.count else { return nil }
        var paths = [String]()
        for pid in pids.prefix(count) where pid > 0 {
            guard let found = arguments(pid) else {
                if kill(pid, 0) != 0 && errno == ESRCH { continue }
                return nil
            }
            paths += found.filter { $0.hasPrefix("/") }
        }
        return paths
    }

    /// The executable path and argv from KERN_PROCARGS2: `argc`, the executable path, padding, then argv.
    static func arguments(_ pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc = Int(max(0, buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }))
        let fields = buffer.prefix(size).dropFirst(MemoryLayout<Int32>.size)
            .split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
        return Array(fields.prefix(argc + 1))
    }
}
