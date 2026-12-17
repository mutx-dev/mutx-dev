import Darwin
import Foundation
import os

/// Which processes currently use which paths. Captured once per survey and again before acting.
///
/// A path is held when a holder's path is the path itself or lies inside it. Ancestors don't count: an agent whose
/// working directory is `~/Developer` holds `~/Developer` and its parents, not every project below it. The one
/// exception is a dependency or build folder (`node_modules`, `.venv`, `.build`, `target`, …): a process working in
/// the project that owns it holds it, because a running server loads from it without keeping files open.
/// Paths compare physically (`/private/tmp`), case-insensitively and by whole components, so `/a/b` never holds `/a/bc`.
package struct Liveness: Sendable {
    package struct Holder: Sendable, Hashable {
        package let pid: Int32
        package let name: String
        /// The path the process holds: its working directory, executable, an open or mapped file, or a Bollard
        /// workload directory.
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
        /// Open files whose path macOS hides from system agents in the sealed system volume (data vaults). Counted so
        /// the census stays honest; hidden files of any other program make the census incomplete.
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
    /// Normalized holder paths, back to back.
    private let keys: [UInt8]
    /// Where each key lies in `keys` and whose it is, in bytewise order of the keys.
    private let index: [Entry]
    private struct Entry {
        let start: Int
        let count: Int
        let holder: Int
    }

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
        var keys = [UInt8]()
        var index = [Entry]()
        index.reserveCapacity(holders.count)
        for (position, holder) in holders.enumerated() {
            let key = Self.key(holder.path)
            index.append(Entry(start: keys.count, count: key.count, holder: position))
            keys += key
        }
        // libc sorts one buffer: a busy Mac has up to a hundred thousand holders, and sorting them as Swift arrays
        // took seconds in debug builds. Equal keys keep their holders' order.
        keys.withUnsafeBufferPointer { keys in
            index.withUnsafeMutableBufferPointer { index in
                qsort_b(index.baseAddress, index.count, MemoryLayout<Entry>.stride) { left, right in
                    let left = left!.load(as: Entry.self)
                    let right = right!.load(as: Entry.self)
                    let order = Self.order(Self.key(left, in: keys), Self.key(right, in: keys))
                    return order != 0 ? order : left.holder < right.holder ? -1 : 1
                }
            }
        }
        self.keys = keys
        self.index = index
    }

    private static func key(_ entry: Entry, in keys: UnsafeBufferPointer<UInt8>) -> UnsafeBufferPointer<UInt8> {
        UnsafeBufferPointer(start: keys.baseAddress.map { $0 + entry.start }, count: entry.count)
    }

    /// Bytewise order, a prefix before what extends it.
    private static func order(_ left: UnsafeBufferPointer<UInt8>, _ right: UnsafeBufferPointer<UInt8>) -> Int32
    {
        let order = memcmp(left.baseAddress, right.baseAddress, min(left.count, right.count))
        return order != 0 ? order : left.count == right.count ? 0 : left.count < right.count ? -1 : 1
    }

    /// Capture every working directory and open file of the user’s processes, plus Bollard workloads if enabled.
    package static func capture(bollard: Bool) async -> Liveness {
        // Bollard answers in seconds, so it is asked while the processes are read, not before.
        async let workloads: Result<BollardActivity, any Error>? = bollard ? BollardActivity.result() : nil
        let census = census()
        return combine(census, await workloads)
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
        if let exact = first(key) { return exact }
        if let inside = first(key + [UInt8(ascii: "/")], prefix: true) { return inside }
        guard let parent = Self.dependencyParent(key) else { return nil }
        return first(parent)
    }

    private static func dependencyParent(_ key: [UInt8]) -> [UInt8]? {
        guard let slash = key.lastIndex(of: UInt8(ascii: "/")),
            Self.dependencies.contains(String(decoding: key[(slash + 1)...], as: UTF8.self))
        else { return nil }
        return slash == 0 ? [UInt8(ascii: "/")] : Array(key[..<slash])
    }

    /// Folders a project's running processes load from without holding them open. Lowercase, like the keys.
    private static let dependencies: Set<String> = [
        "node_modules", ".venv", "venv", ".build", "target", ".next", ".nuxt", "dist", "build", ".turbo",
        "vendor", "deriveddata", ".gradle", "__pycache__", ".tox",
    ]

    /// The holder of the first key equal to `key`, or with `prefix`, the first key that starts with it.
    private func first(_ key: [UInt8], prefix: Bool = false) -> Holder? {
        keys.withUnsafeBufferPointer { keys in
            key.withUnsafeBufferPointer { key in
                var low = 0
                var high = index.count
                while low < high {
                    let middle = (low + high) / 2
                    if Self.order(Self.key(index[middle], in: keys), key) < 0 {
                        low = middle + 1
                    } else {
                        high = middle
                    }
                }
                guard low < index.count else { return nil }
                let found = Self.key(index[low], in: keys)
                let match =
                    prefix
                    ? found.count >= key.count && memcmp(found.baseAddress, key.baseAddress, key.count) == 0
                    : Self.order(found, key) == 0
                return match ? holders[index[low].holder] : nil
            }
        }
    }

    /// True when a process whose executable name is in `names` is running.
    package func running(_ names: Set<String>) -> Bool {
        !programs.isDisjoint(with: names)
    }

    /// APFS is normalization- and usually case-insensitive, so equal names must compare equal here.
    static func key(_ path: String) -> [UInt8] {
        if let key = plainKey(path) { return key }
        return foldedKey(path)
    }

    /// The general form, through Foundation.
    static func foldedKey(_ path: String) -> [UInt8] {
        var path = StorageLocation.physical(URL(filePath: path)).path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return Array(path.precomposedStringWithCanonicalMapping.lowercased().utf8)
    }

    /// `foldedKey` without Foundation, for an absolute path of printable ASCII whose components are all names: no
    /// empty, `.` or `..` component and no trailing slash. Nil for any other path. Nearly every path a process holds
    /// is one, and folding tens of thousands of them through Foundation took seconds on a busy Mac. The checks are
    /// libc's and the standard library's, which stay fast in debug builds.
    static func plainKey(_ path: String) -> [UInt8]? {
        guard path != "/" else { return Array(path.utf8) }
        let plain = path.withCString { bytes in
            bytes[0] == CChar(UInt8(ascii: "/")) && strspn(bytes, printable) == path.utf8.count
                && strstr(bytes, "//") == nil && strstr(bytes, "/./") == nil && strstr(bytes, "/../") == nil
        }
        guard plain, !path.hasSuffix("/"), !path.hasSuffix("/."), !path.hasSuffix("/..") else { return nil }
        let physical = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") || path == "/tmp"
        return Array(((physical ? "/private" : "") + path.lowercased()).utf8)
    }

    /// Every printable ASCII character, for `strspn`.
    private static let printable = (0x20...0x7e).map { CChar($0) } + [0]
}

/// One pass over the current user's processes with libproc.
struct Census: Sendable {
    var holders: [Liveness.Holder] = []
    var programs: Set<String> = []
    var complete = true
    var hidden = 0
}

extension Liveness {
    /// Interpreters whose script name says more than the executable, such as `node …/playwright`, `python -m pytest`
    /// or `java … org.gradle.launcher.daemon.bootstrap.GradleDaemon`.
    private static let interpreters: Set<String> = ["node", "python", "ruby", "perl", "bun", "deno", "java"]

    /// Names a process answers to in `running(_:)`: its executable and, for an interpreter, the script it runs.
    /// Package managers run as `node`, `python` or `java`, so `yarn`, `pnpm`, `pip` and a Gradle daemon are found by
    /// script. Each name also counts without a script extension or version suffix (`yarn.js`, `pnpm.cjs`, `pip3.12`,
    /// `python3.12`), so callers list one plain name per tool.
    static func programs(name: String, arguments: () -> [String]?) -> Set<String> {
        var names: Set<String> = [name, plain(name)]
        if interpreters.contains(plain(name).lowercased()), let arguments = arguments(),
            let script = script(arguments, java: plain(name).lowercased() == "java")
        {
            names.formUnion([script, plain(script)])
        }
        return names
    }

    /// `yarn.js` → `yarn`, `python3.12` → `python`, `pip3` → `pip`.
    static func plain(_ name: String) -> String {
        var name = Substring(name)
        for suffix in [".js", ".cjs", ".mjs", ".py"] where name.hasSuffix(suffix) {
            name = name.dropLast(suffix.count)
            break
        }
        let stem = name.reversed().drop { $0.isNumber || $0 == "." }.reversed()
        return stem.isEmpty ? String(name) : String(stem)
    }

    /// Java options whose value is the next argument, so it isn't mistaken for the main class.
    private static let javaValues: Set<String> = [
        "-cp", "-classpath", "--class-path", "-p", "--module-path", "--upgrade-module-path", "--add-modules",
        "--add-opens", "--add-exports", "--add-reads", "--patch-module", "--limit-modules",
        "--enable-native-access",
    ]

    /// The script or module in an interpreter's argv (without the executable): the first argument that isn't an
    /// option. For Java, the main class's simple name or the `-jar` file.
    static func script(_ arguments: [String], java: Bool = false) -> String? {
        var arguments = arguments[...]
        while let argument = arguments.popFirst() {
            if argument == "-m" || (java && (argument == "-jar" || argument == "--module")) {
                return arguments.first.map { java ? URL(filePath: $0).lastPathComponent : $0 }
            }
            if java && javaValues.contains(argument) {
                _ = arguments.popFirst()
                continue
            }
            if !argument.hasPrefix("-") {
                guard java else { return URL(filePath: argument).lastPathComponent }
                return argument.split(separator: "/").last?.split(separator: ".").last.map(String.init)
            }
        }
        return nil
    }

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
        // Each process is read with its own libproc calls, so several cores share them. A busy Mac has hundreds of
        // processes and a hundred thousand open and mapped files; one at a time that took several seconds. Half the
        // cores stay free for the person's own work and for whatever else MUTX is checking.
        let listed = pids
        let workers = min(listed.count, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
        let next = OSAllocatedUnfairLock(initialState: 0)
        let inspections = [Inspection](unsafeUninitializedCapacity: listed.count) { buffer, count in
            nonisolated(unsafe) let slots = buffer.baseAddress
            DispatchQueue.concurrentPerform(iterations: workers) { _ in
                while true {
                    let index = next.withLock { value in
                        defer { value += 1 }
                        return value
                    }
                    guard index < listed.count else { return }
                    (slots! + index).initialize(to: inspect(listed[index], uid: uid))
                }
            }
            count = listed.count
        }
        for (pid, inspection) in zip(listed, inspections) {
            switch inspection {
            case .gone: continue
            case .failed: result.complete = false
            case .inspected(let name, let paths, let hidden, let programs):
                result.programs.formUnion(programs)
                result.hidden += hidden
                result.holders += Set(paths).map { Liveness.Holder(pid: pid, name: name, path: $0) }
            }
        }
        return result
    }

    private enum Inspection: Sendable {
        case gone, failed
        case inspected(name: String, paths: [String], hidden: Int, programs: Set<String>)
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

        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        var executable: String?
        // ENOENT: the executable was deleted or replaced on disk, so there is no path left to hold.
        if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
            executable = String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        } else if errno != ENOENT {
            return lost()
        }
        if let executable { paths.append(executable) }
        let system = executable.map { path in Self.sealed.contains { path.hasPrefix($0) } } == true

        guard let descriptors = Self.descriptors(pid) else { return lost() }
        var hidden = 0
        let fileSize = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        for descriptor in descriptors where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var file = vnode_fdinfowithpath()
            if proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &file, fileSize) == fileSize {
                let path = string(file.pvip.vip_path)
                if !path.isEmpty { paths.append(path) }
            } else if errno == ESRCH {
                return .gone
            } else if errno == EPERM && system {
                // macOS withholds paths inside data vaults even from the owner. For system agents those are system
                // locations no rule targets, so they are counted rather than failing the whole census.
                hidden += 1
            } else if errno != EBADF {
                return .failed
            }
        }
        guard let mapped = Self.mapped(pid) else { return lost() }
        paths += mapped
        let programs = Self.programs(name: name) { Self.arguments(pid) }
        return .inspected(name: name, paths: paths, hidden: hidden, programs: programs)
    }

    /// Executables here come from the sealed, read-only system volume.
    private static let sealed = ["/System/", "/usr/libexec/", "/usr/sbin/", "/usr/bin/", "/sbin/", "/bin/"]

    /// Every descriptor of `pid`. Nil when the list can't be read.
    private static func descriptors(_ pid: pid_t) -> [proc_fdinfo]? {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0))
        guard needed >= 0 else { return nil }
        var capacity = needed / stride + 64
        // A full buffer may mean descriptors were opened since sizing; grow until the list fits.
        while true {
            var buffer = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
            let listed = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &buffer, Int32(capacity * stride)))
            guard listed >= 0 else { return nil }
            if listed / stride < capacity { return Array(buffer.prefix(listed / stride)) }
            capacity *= 2
        }
    }

    /// Files mapped into `pid`, such as dylibs and native Node modules loaded and then closed. System libraries are
    /// left out: no rule targets them and every process maps them.
    private static func mapped(_ pid: pid_t) -> [String]? {
        var paths = Set<String>()
        var address: UInt64 = 0
        let size = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
        while true {
            var region = proc_regionwithpathinfo()
            // PROC_PIDREGIONPATHINFO2 (22) visits only file-backed regions, about twenty times fewer calls than
            // PROC_PIDREGIONPATHINFO. It returns 0 with EINVAL past the last region.
            let got = proc_pidinfo(pid, 22, address, &region, size)
            if got != size { return got == 0 && errno == EINVAL ? paths.sorted() : nil }
            let path = string(region.prp_vip.vip_path)
            if !path.isEmpty && !path.hasPrefix("/System/") && !path.hasPrefix("/usr/lib/") {
                paths.insert(path)
            }
            let next = region.prp_prinfo.pri_address &+ region.prp_prinfo.pri_size
            guard next > address else { return paths.sorted() }
            address = next
        }
    }

    /// The arguments after the executable, from KERN_PROCARGS2: `argc`, the executable path, then argv.
    private static func arguments(_ pid: pid_t) -> [String]? {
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
        return Array(fields.prefix(Int(max(0, argc))).dropFirst())
    }

    private static func string<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { bytes in
            guard let start = bytes.baseAddress else { return "" }
            let length = memchr(start, 0, bytes.count).map { UnsafeRawPointer($0) - start } ?? bytes.count
            return String(decoding: bytes.prefix(length), as: UTF8.self)
        }
    }
}
