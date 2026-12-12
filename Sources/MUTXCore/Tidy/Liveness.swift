import Darwin
import Foundation

/// Which processes currently use which paths. Captured once per survey and again before acting.
///
/// A path is held when a holder's path is the path itself or lies inside it. Ancestors don't count: an agent whose
/// working directory is `~/Developer` holds `~/Developer` and its parents, not every project below it. Paths compare
/// physically (`/private/tmp`), case-insensitively and by whole components, so `/a/b` never holds `/a/bc`.
package struct Liveness: Sendable {
    package struct Holder: Sendable, Hashable {
        package let pid: Int32
        package let name: String
        /// The path the process holds: its working directory, an open file, or a Bollard workload directory.
        package let path: String
        package init(pid: Int32, name: String, path: String) {
            self.pid = pid
            self.name = name
            self.path = path
        }
    }
    package struct Summary: Sendable, Codable, Hashable {
        package let processes: Int
        package let paths: Int
        /// False when some of the user's processes could not be inspected. Rules must then treat everything as held.
        package let complete: Bool
        /// True when Bollard's workloads are part of the census.
        package let bollard: Bool
        /// Why Bollard was requested but couldn't be read. Its absence never makes the census incomplete.
        package let bollardProblem: String?
        /// Open files whose path macOS hides (data vaults of system agents). Counted so the census stays honest.
        package let hidden: Int
        package init(
            processes: Int, paths: Int, complete: Bool, bollard: Bool, bollardProblem: String? = nil,
            hidden: Int = 0
        ) {
            self.processes = processes
            self.paths = paths
            self.complete = complete
            self.bollard = bollard
            self.bollardProblem = bollardProblem
            self.hidden = hidden
        }
    }

    package let holders: [Holder]
    package let programs: Set<String>
    package let summary: Summary
    /// Normalized holder paths, sorted bytewise, with the index of their holder.
    private let index: [(key: [UInt8], holder: Int)]

    package init(
        holders: [Holder], programs: Set<String>, complete: Bool, bollard: Bool = false,
        bollardProblem: String? = nil, hidden: Int = 0
    ) {
        self.holders = holders
        self.programs = programs
        summary = Summary(
            processes: Set(holders.map(\.pid)).count, paths: holders.count, complete: complete,
            bollard: bollard,
            bollardProblem: bollardProblem, hidden: hidden)
        index = holders.indices.map { (Self.key(holders[$0].path), $0) }
            .sorted { $0.key.lexicographicallyPrecedes($1.key) }
    }

    /// Capture every working directory and open file of the user's processes, plus Bollard workloads if enabled.
    package static func capture(bollard: Bool) async -> Liveness {
        var activity: Result<BollardActivity, any Error>?
        if bollard {
            do { activity = .success(try await BollardActivity.read()) } catch { activity = .failure(error) }
        }
        return combine(census(), activity)
    }

    static func combine(_ census: Census, _ activity: Result<BollardActivity, any Error>?) -> Liveness {
        var holders = census.holders
        var problem: String?
        if case .success(let found) = activity {
            for workload in found.workloads {
                holders += workload.directories.map { Holder(pid: workload.pid, name: workload.name, path: $0) }
            }
        } else if case .failure(let error) = activity {
            problem = error.localizedDescription
        }
        return Liveness(
            holders: holders, programs: census.programs, complete: census.complete,
            bollard: (try? activity?.get()) != nil, bollardProblem: problem, hidden: census.hidden)
    }

    /// The first holder of `url` itself or of something inside it.
    /// When the census is incomplete, returns a synthetic holder so callers fail closed.
    package func holder(of url: URL) -> Holder? {
        guard summary.complete else { return Holder(pid: 0, name: "unknown", path: url.path) }
        let key = Self.key(url.path)
        if key == [UInt8(ascii: "/")] { return holders.first }
        var at = lowerBound(key)
        if at < index.count, index[at].key == key { return holders[index[at].holder] }
        let inside = key + [UInt8(ascii: "/")]
        at = lowerBound(inside)
        return at < index.count && index[at].key.starts(with: inside) ? holders[index[at].holder] : nil
    }

    /// True when a process whose executable name is in `names` is running.
    package func running(_ names: Set<String>) -> Bool { !programs.isDisjoint(with: names) }

    private func lowerBound(_ key: [UInt8]) -> Int {
        var low = 0
        var high = index.count
        while low < high {
            let middle = (low + high) / 2
            if index[middle].key.lexicographicallyPrecedes(key) { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// APFS is normalization- and usually case-insensitive, so equal names must compare equal here.
    private static func key(_ path: String) -> [UInt8] {
        var path = StorageLocation.physical(URL(filePath: path)).path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return Array(path.precomposedStringWithCanonicalMapping.lowercased().utf8)
    }
}

/// One pass over the current user's processes with libproc.
struct Census: Sendable {
    var holders: [Liveness.Holder] = []
    var programs: Set<String> = []
    var complete = true
    var hidden = 0
}

extension Liveness {
    /// Interpreters whose script name says more than the executable, such as `node …/playwright` or `python -m pytest`.
    private static let interpreters: Set<String> = ["node", "python", "python3", "ruby", "perl", "bun", "deno"]

    static func census() -> Census {
        var result = Census()
        let uid = getuid()
        var pids: [pid_t] = []
        // The list can grow between sizing and reading; retry until it fits with room to spare.
        for _ in 0..<4 {
            let needed = proc_listpids(UInt32(PROC_UID_ONLY), UInt32(uid), nil, 0)
            guard needed > 0 else { break }
            var buffer = [pid_t](repeating: 0, count: Int(needed) / MemoryLayout<pid_t>.size + 256)
            let got = proc_listpids(
                UInt32(PROC_UID_ONLY), UInt32(uid), &buffer, Int32(buffer.count * MemoryLayout<pid_t>.size))
            guard got > 0 else { break }
            let count = Int(got) / MemoryLayout<pid_t>.size
            if count < buffer.count {
                pids = buffer.prefix(count).filter { $0 > 0 }
                break
            }
        }
        guard !pids.isEmpty else {
            result.complete = false
            return result
        }
        for pid in pids {
            switch inspect(pid, uid: uid) {
            case .gone: continue
            case .failed: result.complete = false
            case .inspected(let name, let paths, let hidden, let script):
                result.programs.insert(name)
                if let script { result.programs.insert(script) }
                result.hidden += hidden
                result.holders += Set(paths).map { Liveness.Holder(pid: pid, name: name, path: $0) }
            }
        }
        return result
    }

    private enum Inspection {
        case gone, failed
        case inspected(name: String, paths: [String], hidden: Int, script: String?)
    }

    private static func inspect(_ pid: pid_t, uid: uid_t) -> Inspection {
        func lost() -> Inspection { errno == ESRCH ? .gone : .failed }
        var info = proc_bsdinfo()
        let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize else { return lost() }
        guard info.pbi_uid == uid, info.pbi_status != UInt32(SZOMB) else { return .gone }
        var name = string(info.pbi_name)
        if name.isEmpty { name = string(info.pbi_comm) }

        var directory = proc_vnodepathinfo()
        let directorySize = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &directory, directorySize) == directorySize else {
            return lost()
        }
        var paths = [string(directory.pvi_cdir.vip_path)].filter { !$0.isEmpty }

        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed >= 0 else { return lost() }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 64)
        let listed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, Int32(descriptors.count * stride))
        guard listed >= 0 else { return lost() }
        var hidden = 0
        let fileSize = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        for descriptor in descriptors.prefix(Int(listed) / stride)
        where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var file = vnode_fdinfowithpath()
            if proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &file, fileSize) == fileSize {
                let path = string(file.pvip.vip_path)
                if !path.isEmpty { paths.append(path) }
            } else if errno == ESRCH {
                return .gone
            } else if errno == EPERM {
                // macOS withholds paths inside data vaults even from the owner. Those are system locations no
                // rule targets, so they are counted rather than failing the whole census.
                hidden += 1
            } else if errno != EBADF {
                return .failed
            }
        }
        let script = interpreters.contains(name.lowercased()) ? Self.script(pid) : nil
        return .inspected(name: name, paths: paths, hidden: hidden, script: script)
    }

    /// The script or module an interpreter runs, from KERN_PROCARGS2: `argc`, the executable path, then argv.
    private static func script(_ pid: pid_t) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        var fields = buffer.prefix(size).dropFirst(MemoryLayout<Int32>.size).split(
            separator: 0, omittingEmptySubsequences: true
        ).map { String(decoding: $0, as: UTF8.self) }
        guard !fields.isEmpty else { return nil }
        fields.removeFirst()  // the executable path
        var arguments = fields.prefix(Int(max(0, argc))).dropFirst()
        while let argument = arguments.popFirst() {
            if argument == "-m" { return arguments.first }
            if !argument.hasPrefix("-") { return URL(filePath: argument).lastPathComponent }
        }
        return nil
    }

    private static func string<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
