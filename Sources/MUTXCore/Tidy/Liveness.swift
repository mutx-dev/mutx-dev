import Darwin
import Foundation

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
    /// Normalized holder paths, sorted bytewise, with the index of their holder.
    private let index: [(key: [UInt8], holder: Int)]
    /// A final action check can answer only its requested paths. Any other query must fail closed.
    private var checked: [[UInt8]]?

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
        // memcmp rather than lexicographicallyPrecedes: a busy Mac has tens of thousands of holders, and the generic
        // comparison made this sort take seconds in debug builds.
        index = holders.indices.map { (Self.key(holders[$0].path), $0) }
            .sorted { Self.precedes($0.key, $1.key) }
    }

    /// Bytewise order, a prefix before what extends it.
    private static func precedes(_ left: [UInt8], _ right: [UInt8]) -> Bool {
        left.withUnsafeBufferPointer { left in
            right.withUnsafeBufferPointer { right in
                let order = memcmp(left.baseAddress, right.baseAddress, min(left.count, right.count))
                return order != 0 ? order < 0 : left.count < right.count
            }
        }
    }

    /// Capture every working directory and open file of the user's processes, plus Bollard workloads if enabled.
    package static func capture(bollard: Bool) async -> Liveness {
        await capture(bollard: bollard, scope: nil)
    }

    /// Final recheck for an individual action. Still inspect every process, descriptor and mapping.
    /// This skips interpreter arguments and building a searchable index of every unrelated open file.
    static func capture(bollard: Bool, checking urls: [URL]) async -> Liveness {
        await capture(bollard: bollard, scope: Scope(urls))
    }

    private static func capture(bollard: Bool, scope: Scope?) async -> Liveness {
        var activity: Result<BollardActivity, any Error>?
        if bollard {
            do { activity = .success(try await BollardActivity.read()) } catch { activity = .failure(error) }
        }
        return combine(census(scope), activity, scope: scope)
    }

    static func combine(
        _ census: Census, _ activity: Result<BollardActivity, any Error>?, checking urls: [URL]? = nil
    ) -> Liveness {
        combine(census, activity, scope: urls.map(Scope.init))
    }

    private static func combine(
        _ census: Census, _ activity: Result<BollardActivity, any Error>?, scope: Scope?
    ) -> Liveness {
        var holders = census.holders
        var problem: String?
        if case .success(let found) = activity {
            for workload in found.workloads {
                holders += workload.directories.map { Holder(pid: workload.pid, name: workload.name, path: $0) }
            }
        } else if case .failure(let error) = activity {
            problem = error.localizedDescription
        }
        if let scope { holders = holders.filter { scope.matches($0.path) } }
        var result = Liveness(
            holders: holders, programs: scope == nil ? census.programs : [], complete: census.complete,
            bollard: (try? activity?.get()) != nil, bollardProblem: problem, hidden: census.hidden)
        result.checked = scope?.targets
        return result
    }

    /// The first holder of `url` itself or of something inside it.
    /// When the census is incomplete, returns a synthetic holder so callers fail closed.
    package func holder(of url: URL) -> Holder? {
        guard summary.complete else { return Holder(pid: 0, name: "unknown", path: url.path) }
        let key = Self.key(url.path)
        if let checked, !checked.contains(key) { return Holder(pid: 0, name: "unknown", path: url.path) }
        if key == [UInt8(ascii: "/")] { return holders.first }
        if let exact = exactly(key) { return exact }
        let inside = key + [UInt8(ascii: "/")]
        let at = lowerBound(inside)
        if at < index.count && index[at].key.starts(with: inside) { return holders[index[at].holder] }
        guard let parent = Self.dependencyParent(key) else { return nil }
        return exactly(parent)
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

    private func exactly(_ key: [UInt8]) -> Holder? {
        let at = lowerBound(key)
        return at < index.count && index[at].key == key ? holders[index[at].holder] : nil
    }

    /// True when a process whose executable name is in `names` is running.
    package func running(_ names: Set<String>) -> Bool {
        checked != nil ? !names.isEmpty : !programs.isDisjoint(with: names)
    }

    private func lowerBound(_ key: [UInt8]) -> Int {
        var low = 0
        var high = index.count
        while low < high {
            let middle = (low + high) / 2
            if Self.precedes(index[middle].key, key) { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// APFS is normalization- and usually case-insensitive, so equal names must compare equal here.
    private static func key(_ path: String) -> [UInt8] {
        var path = StorageLocation.physical(URL(filePath: path)).path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return Array(path.precomposedStringWithCanonicalMapping.lowercased().utf8)
    }

    private struct Scope: Sendable {
        let targets: [[UInt8]]
        let parents: [[UInt8]]
        let prefix: [UInt8]

        init(_ urls: [URL]) {
            targets = urls.map { Liveness.key($0.path) }
            parents = targets.compactMap(Liveness.dependencyParent)
            // Only reject obvious ASCII mismatches before decoding libproc's fixed-size buffers.
            // Every possible match shares this prefix, including a project's dependency parent.
            var common = Array((targets.first ?? []).prefix { $0 < 128 })
            for path in targets + parents {
                var count = 0
                while count < min(common.count, path.count), common[count] == path[count] { count += 1 }
                common.removeLast(common.count - count)
            }
            prefix = common
        }

        func possible(_ bytes: UnsafeRawBufferPointer) -> Bool {
            guard prefix.count > 1, bytes.count >= prefix.count, bytes[0] == UInt8(ascii: "/") else {
                return true
            }
            // Foundation can expand /tmp and /var to /private. Non-ASCII names need full normalization.
            if bytes[1] == UInt8(ascii: "t") || bytes[1] == UInt8(ascii: "v") || bytes[1] == UInt8(ascii: "/") {
                return true
            }
            for i in prefix.indices {
                let byte = bytes[i]
                if byte >= 128 { return true }
                let lower = (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte + 32 : byte
                if prefix[i] != lower { return false }
            }
            return true
        }

        func matches(_ path: String) -> Bool {
            if path.utf8.withContiguousStorageIfAvailable({ possible(UnsafeRawBufferPointer($0)) }) == false {
                return false
            }
            let key = Liveness.key(path)
            if parents.contains(key) { return true }
            return targets.contains { target in
                target == [UInt8(ascii: "/")]
                    || (key.starts(with: target)
                        && (key.count == target.count || key[target.count] == UInt8(ascii: "/")))
            }
        }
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

    private static func census(_ scope: Scope?) -> Census {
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
            switch inspect(pid, uid: uid, scope: scope) {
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

    private enum Inspection {
        case gone, failed
        case inspected(name: String, paths: [String], hidden: Int, programs: Set<String>)
    }

    private static func inspect(_ pid: pid_t, uid: uid_t, scope: Scope?) -> Inspection {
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
        var paths = [string(directory.pvi_cdir.vip_path, scope: scope)].filter { !$0.isEmpty }

        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        var executable: String?
        // ENOENT: the executable was deleted or replaced on disk, so there is no path left to hold.
        if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
            executable = String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        } else if errno != ENOENT {
            return lost()
        }
        if let executable, scope?.matches(executable) != false { paths.append(executable) }
        let system = executable.map { path in Self.sealed.contains { path.hasPrefix($0) } } == true

        guard let descriptors = Self.descriptors(pid) else { return lost() }
        var hidden = 0
        let fileSize = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        for descriptor in descriptors where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var file = vnode_fdinfowithpath()
            if proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &file, fileSize) == fileSize {
                let path = string(file.pvip.vip_path, scope: scope)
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
        guard let mapped = Self.mapped(pid, scope: scope) else { return lost() }
        paths += mapped
        let programs = scope == nil ? Self.programs(name: name) { Self.arguments(pid) } : []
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
    private static func mapped(_ pid: pid_t, scope: Scope?) -> [String]? {
        var paths = Set<String>()
        var address: UInt64 = 0
        let size = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
        while true {
            var region = proc_regionwithpathinfo()
            // PROC_PIDREGIONPATHINFO2 (22) visits only file-backed regions, about twenty times fewer calls than
            // PROC_PIDREGIONPATHINFO. It returns 0 with EINVAL past the last region.
            let got = proc_pidinfo(pid, 22, address, &region, size)
            if got != size { return got == 0 && errno == EINVAL ? paths.sorted() : nil }
            let path = string(region.prp_vip.vip_path, scope: scope)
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

    private static func string<T>(_ tuple: T, scope: Scope? = nil) -> String {
        withUnsafeBytes(of: tuple) { bytes in
            guard let start = bytes.baseAddress, scope?.possible(bytes) != false else { return "" }
            let length = memchr(start, 0, bytes.count).map { UnsafeRawPointer($0) - start } ?? bytes.count
            return String(decoding: bytes.prefix(length), as: UTF8.self)
        }
    }
}
