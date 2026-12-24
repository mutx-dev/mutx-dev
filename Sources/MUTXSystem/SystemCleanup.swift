import Darwin
import Foundation

/// The only root-owned cleanups MUTX knows. Each names one folder, a name pattern and its own evidence, and the
/// helper checks all of it again before it deletes anything. There is no general "remove this path".
package enum SystemCleanup: String, Codable, Sendable, CaseIterable {
    /// `/Applications/Install macOS <name>.app` for a macOS older than the one running.
    case installer
    /// `/Library/Developer/CoreSimulator/Caches/dyld/<build>`: simulator caches built for another macOS build.
    case simulatorCache
    /// `/Library/Developer/CoreSimulator/Profiles/Runtimes/<name>.simruntime` that no simulator of any user uses.
    case simulatorRuntime
    /// A root-owned `/Applications/Xcode*.app` older than the selected Xcode.
    case xcode
    /// A `/Library/Caches` entry other than Apple's that nothing changed for a month.
    case libraryCache

    /// Idle time the helper always requires, whatever the policy says.
    package var minimumHours: Int { self == .simulatorCache ? 168 : 720 }
}

/// Where the helper looks and what it compares against. Tests point every path at a temporary folder.
package struct SystemRoots: Sendable {
    package var applications = "/Applications"
    package var caches = "/Library/Caches"
    package var simulatorCaches = "/Library/Developer/CoreSimulator/Caches/dyld"
    package var runtimes = "/Library/Developer/CoreSimulator/Profiles/Runtimes"
    package var users = "/Users"
    /// Where earlier versions kept approved items for a while. The helper deletes it when it starts.
    package var held = SystemRoots.heldFolder
    /// Where xcode-select records the selected developer folder, newest scheme first.
    package var selections = ["/private/var/select/developer_dir", "/private/var/db/xcode_select_link"]
    package var temporaryFolders = "/private/var/folders"
    package var areas = SystemArea.all
    /// The owner every item and its folder must have: root.
    package var owner: uid_t = 0
    /// The running macOS build, such as `26B131`.
    package var hostBuild = SystemRoots.build()
    /// The running macOS version, such as `[27, 2]`.
    package var system = SystemRoots.version()

    package static let heldFolder = "/Library/Application Support/MUTX/Held"

    package init() {}

    package func folder(_ cleanup: SystemCleanup) -> String {
        switch cleanup {
        case .installer, .xcode: applications
        case .simulatorCache: simulatorCaches
        case .simulatorRuntime: runtimes
        case .libraryCache: caches
        }
    }

    static func build() -> String {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &buffer, &size, nil, 0) == 0 else { return "" }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func version() -> [Int] {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return [version.majorVersion, version.minorVersion]
    }
}

/// Finds and re-checks root-owned items for the allowlisted cleanups.
package struct SystemGate: Sendable {
    package let roots: SystemRoots
    package let now: Date

    package init(roots: SystemRoots, now: Date) {
        self.roots = roots
        self.now = now
    }

    /// An item that passed every check, with its folder still open so deleting acts on what was checked.
    package final class Checked {
        package let parent: Int32
        package let name: String
        package let info: stat
        package let candidate: SystemCandidate

        init(parent: Int32, name: String, info: stat, candidate: SystemCandidate) {
            self.parent = parent
            self.name = name
            self.info = info
            self.candidate = candidate
        }

        deinit { close(parent) }
    }

    /// Every item that qualifies now, for each cleanup. Items that fail a check are left out.
    package func candidates(census: SystemCensus, deadline: Date) -> [SystemCandidate] {
        SystemCleanup.allCases.flatMap { cleanup in
            names(in: roots.folder(cleanup)).compactMap { name -> SystemCandidate? in
                guard Date() < deadline else { return nil }
                let path = roots.folder(cleanup) + "/" + name
                return try? check(
                    cleanup, path: path, hours: cleanup.minimumHours, census: census, deadline: deadline
                )
                .candidate
            }
        }
    }

    /// Checks one item from scratch. Never trusts anything the client said beyond the cleanup and the path.
    package func check(
        _ cleanup: SystemCleanup, path: String, hours: Int, census: SystemCensus, deadline: Date
    ) throws -> Checked {
        guard Self.normalized(path) else { throw SystemRefusal("The path isn’t absolute and plain.") }
        let folder = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        guard folder == roots.folder(cleanup),
            try evidence(cleanup, name: name, folder: folder, checking: false)
        else { throw SystemRefusal("It isn’t something the \(cleanup.rawValue) cleanup may delete.") }

        let parent = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else {
            throw SystemRefusal(
                errno == ELOOP ? "Its path contains a symbolic link." : "Its folder can’t be opened.")
        }
        var folderInfo = stat()
        var info = stat()
        guard fstat(parent, &folderInfo) == 0, folderInfo.st_uid == roots.owner,
            fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0
        else {
            close(parent)
            throw SystemRefusal("It or its folder isn’t owned by the system any more.")
        }
        do {
            let type = info.st_mode & S_IFMT
            guard type == S_IFDIR || (cleanup == .libraryCache && type == S_IFREG) else {
                throw SystemRefusal(type == S_IFLNK ? "It’s a symbolic link." : "It isn’t a folder.")
            }
            guard info.st_uid == roots.owner else { throw SystemRefusal("It isn’t owned by root.") }
            guard info.st_dev == folderInfo.st_dev else { throw SystemRefusal("It’s on another volume.") }
            let detail = try describe(cleanup, name: name, folder: folder)
            guard !SystemKeep.marked(above: path) else {
                throw SystemRefusal("A folder above it is protected.")
            }
            let tree = SystemTree.measure(path, deadline: deadline)
            guard tree.complete else { throw SystemRefusal("The helper couldn’t check everything inside it.") }
            guard !tree.kept else { throw SystemRefusal("Something inside it is protected.") }
            let idle = max(hours, cleanup.minimumHours)
            guard let newest = tree.newest, newest <= now.addingTimeInterval(-Double(idle) * 3600) else {
                throw SystemRefusal("Something inside it changed in the last \(idle / 24) days.")
            }
            guard !census.holds(path) else {
                throw SystemRefusal(
                    census.complete
                        ? "A process is using it."
                        : "The helper couldn’t check every process, so it changed nothing.")
            }
            let candidate = SystemCandidate(
                cleanup: cleanup, path: path, bytes: tree.bytes, newest: newest,
                fingerprint: SystemFingerprint.of(info), detail: detail)
            return Checked(parent: parent, name: name, info: info, candidate: candidate)
        } catch {
            close(parent)
            throw error
        }
    }

    /// The entry names in `folder`, without following it if it is a link.
    private func names(in folder: String) -> [String] {
        let fd = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0, let directory = fdopendir(fd) else { return [] }
        defer { closedir(directory) }
        var names: [String] = []
        while let entry = readdir(directory) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names.sorted()
    }

    /// Absolute, without `.`, `..`, empty components, a trailing slash or NUL.
    static func normalized(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.count > 1, !path.hasSuffix("/"), !path.utf8.contains(0) else {
            return false
        }
        return !path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).contains {
            $0.isEmpty || $0 == "." || $0 == ".."
        }
    }

    /// The evidence sentence for an item, or a refusal when the cleanup's own test fails.
    private func describe(_ cleanup: SystemCleanup, name: String, folder: String) throws -> String {
        guard try evidence(cleanup, name: name, folder: folder, checking: true) else {
            throw SystemRefusal("It no longer qualifies.")
        }
        let path = folder + "/" + name
        switch cleanup {
        case .installer:
            let release = Self.installerRelease(name) ?? name
            return "An installer for macOS \(release), older than the macOS running now. "
                + "softwareupdate --fetch-full-installer downloads it again."
        case .simulatorCache:
            return "Simulator caches built for macOS \(name). This Mac runs \(roots.hostBuild), "
                + "so CoreSimulator builds new ones when a simulator starts."
        case .simulatorRuntime:
            return
                "No simulator of any user on this Mac uses it. Xcode installs it again from its Components settings."
        case .xcode:
            let version = Self.xcodeVersion(path) ?? "unknown"
            let selected = selectedXcode().flatMap(Self.xcodeVersion) ?? "unknown"
            return "Xcode \(version), older than the selected Xcode \(selected). "
                + "Apple’s developer site has it again."
        case .libraryCache:
            return "A cache nothing changed for a month. The app that made it rebuilds it."
        }
    }

    /// The cleanup's own test. With `checking` false only the name is tested; with true, its contents too.
    private func evidence(_ cleanup: SystemCleanup, name: String, folder: String, checking: Bool) throws -> Bool
    {
        let path = folder + "/" + name
        switch cleanup {
        case .installer:
            guard let release = Self.installerRelease(name), let version = Self.releases[release] else {
                return false
            }
            return Self.older(version, than: roots.system[0] == 10 ? roots.system : [roots.system[0]])
        case .simulatorCache:
            return name.wholeMatch(of: /[0-9]{2}[A-Z][0-9]{1,5}[a-z]?/) != nil && name != roots.hostBuild
                && !roots.hostBuild.isEmpty
        case .simulatorRuntime:
            guard name.hasSuffix(".simruntime"), name.count > ".simruntime".count else { return false }
            guard checking else { return true }
            guard let identifier = Self.plist(path + "/Contents/Info.plist")?["CFBundleIdentifier"] as? String
            else { throw SystemRefusal("MUTX couldn’t read which runtime it is.") }
            return try !runtimeInUse(identifier)
        case .xcode:
            guard name.hasPrefix("Xcode"), name.hasSuffix(".app") else { return false }
            guard checking else { return true }
            guard let selected = selectedXcode(), let current = Self.xcodeVersion(selected),
                let version = Self.xcodeVersion(path)
            else { throw SystemRefusal("MUTX couldn’t tell which Xcode is selected.") }
            return selected != path && Self.older(Self.numbers(version), than: Self.numbers(current))
        case .libraryCache:
            return !name.hasPrefix(".") && !name.lowercased().hasPrefix("com.apple.")
        }
    }

    /// macOS releases by installer name.
    static let releases: [String: [Int]] = [
        "Yosemite": [10, 10], "El Capitan": [10, 11], "Sierra": [10, 12], "High Sierra": [10, 13],
        "Mojave": [10, 14], "Catalina": [10, 15], "Big Sur": [11], "Monterey": [12], "Ventura": [13],
        "Sonoma": [14], "Sequoia": [15], "Tahoe": [26],
    ]

    /// `Sonoma` in `Install macOS Sonoma.app`. Nil for any other name.
    static func installerRelease(_ name: String) -> String? {
        name.wholeMatch(of: /Install (?:macOS|OS X) (.+?)(?: [Bb]eta)?\.app/).map { String($0.1) }
    }

    static func older(_ a: [Int], than b: [Int]) -> Bool {
        for index in 0..<max(a.count, b.count) {
            let (x, y) = (index < a.count ? a[index] : 0, index < b.count ? b[index] : 0)
            if x != y { return x < y }
        }
        return false
    }

    static func numbers(_ version: String) -> [Int] {
        version.split(separator: " ").first.map { $0.split(separator: ".").compactMap { Int($0) } } ?? []
    }

    static func xcodeVersion(_ app: String) -> String? {
        plist(app + "/Contents/version.plist")?["CFBundleShortVersionString"] as? String
    }

    /// The Xcode app xcode-select points at for the whole system. Nil when the Command Line Tools are selected.
    func selectedXcode() -> String? {
        var developer: String?
        for link in roots.selections {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let count = readlink(link, &buffer, buffer.count - 1)
            if count > 0 {
                developer = String(decoding: buffer.prefix(count).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                break
            }
        }
        // With no record, xcode-select uses /Applications/Xcode.app when it exists.
        let path = developer ?? roots.applications + "/Xcode.app/Contents/Developer"
        guard let range = path.range(of: ".app/") ?? (path.hasSuffix(".app") ? path.range(of: ".app") : nil)
        else { return nil }
        let app = String(path[..<range.lowerBound]) + ".app"
        var info = stat()
        return lstat(app, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR ? app : nil
    }

    /// True when a simulator of any user on this Mac uses the runtime. Throws when a device set can't be read.
    func runtimeInUse(_ identifier: String) throws -> Bool {
        let manager = FileManager.default
        guard let users = try? manager.contentsOfDirectory(atPath: roots.users) else {
            throw SystemRefusal("The helper couldn’t list the users’ folders.")
        }
        for user in users where !user.hasPrefix(".") {
            for set in ["Library/Developer/CoreSimulator/Devices", "Library/Developer/XCTestDevices"] {
                let folder = roots.users + "/" + user + "/" + set
                var info = stat()
                guard lstat(folder, &info) == 0 else { continue }
                guard info.st_mode & S_IFMT == S_IFDIR,
                    let devices = try? manager.contentsOfDirectory(atPath: folder)
                else { throw SystemRefusal("The helper couldn’t read the simulators in \(folder).") }
                for device in devices where UUID(uuidString: device) != nil {
                    guard let plist = Self.plist(folder + "/" + device + "/device.plist") else {
                        throw SystemRefusal("The helper couldn’t read the simulator \(device).")
                    }
                    if plist["runtime"] as? String == identifier { return true }
                }
            }
        }
        return false
    }

    static func plist(_ path: String) -> [String: Any]? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size < 1 << 20,
            let data = FileManager.default.contents(atPath: path)
        else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }
}
