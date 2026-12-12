import Darwin
import Foundation

extension TidyEngine {
    static var toolchainRules: [any TidyRule] {
        [
            IdleDependenciesRule(), BuildCachesRule(), XcodeDerivedDataRule(), XcodeDeviceSupportRule(),
            SimulatorRule(unavailable: true), SimulatorRule(unavailable: false), PlaywrightBrowsersRule(),
            PuppeteerBrowsersRule(), PackageManagerCachesRule(), DockerBuildCacheRule(), HomebrewCacheRule(),
        ]
    }
}

/// One directory entry, read without following links or crossing devices.
struct ToolchainEntry: Sendable {
    let url: URL
    let info: stat
    var name: String { url.lastPathComponent }
    var isDirectory: Bool { info.st_mode & S_IFMT == S_IFDIR }
    var isFile: Bool { info.st_mode & S_IFMT == S_IFREG }
}

enum Toolchain {
    static let environment = [
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C", "HOME": NSHomeDirectory(),
    ]
    static let xcrun = "/usr/bin/xcrun"

    /// Entries sorted by name. Empty when `url` is missing, unreadable or reached through a symbolic link.
    static func list(_ url: URL, directoriesOnly: Bool = false) -> [ToolchainEntry] {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        guard let stream = fdopendir(fd) else {
            close(fd)
            return []
        }
        defer { closedir(stream) }
        var root = stat()
        guard fstat(fd, &root) == 0 else { return [] }
        var entries = [ToolchainEntry]()
        while let entry = readdir(stream) {
            if directoriesOnly && Int32(entry.pointee.d_type) != DT_DIR { continue }
            let length = Int(entry.pointee.d_namlen)
            let decoded = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }
            guard let name = decoded, name != ".", name != ".." else { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_dev == root.st_dev else {
                continue
            }
            let folder = info.st_mode & S_IFMT == S_IFDIR
            entries.append(
                ToolchainEntry(url: url.appendingPathComponent(name, isDirectory: folder), info: info))
        }
        return entries.sorted { $0.name < $1.name }
    }

    static func info(_ url: URL) -> stat? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info : nil
    }

    static func isDirectory(_ url: URL) -> Bool { info(url).map { $0.st_mode & S_IFMT == S_IFDIR } ?? false }

    static func modified(_ url: URL) -> Date? { info(url).map(modifiedDate) }

    /// The path without symbolic links, so later `O_NOFOLLOW_ANY` checks only reject links below it.
    static func physical(_ url: URL) -> URL? {
        guard let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        return URL(filePath: String(cString: resolved), directoryHint: .isDirectory)
    }

    static func cutoff(_ rule: some TidyRule, _ context: TidyContext) -> Date {
        context.now.addingTimeInterval(-Double(context.hours(for: rule)) * 3600)
    }

    static func days(since date: Date, _ context: TidyContext) -> Int {
        max(0, Int(context.now.timeIntervalSince(date) / 86_400))
    }

    static func check(_ url: URL, _ context: TidyContext) throws {
        if let reason = context.blocker(for: url) { throw Failure(reason) }
    }

    /// Numeric parts of a revision or build id, compared left to right.
    static func version(_ text: String) -> [Int] {
        text.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
    }

    static func newer(_ a: String, _ b: String) -> Bool {
        let (x, y) = (version(a), version(b))
        return x == y ? a > b : y.lexicographicallyPrecedes(x)
    }

    /// A whole folder that nothing holds and nothing inside changed since the rule's cutoff.
    static func idleFolder(
        _ url: URL, rule: some TidyRule, context: TidyContext, title: String, detail: String, owner: String,
        action: TidyAction = .trash
    ) throws -> TidyFinding {
        try check(url, context)
        guard isDirectory(url) else { throw Failure("It’s no longer a folder.") }
        let fingerprint = try Fingerprint.of(url)
        let stats = TreeStats.measure(url, deadline: Date().addingTimeInterval(20))
        guard stats.complete, let newest = stats.newest else {
            throw Failure("MUTX couldn’t read everything inside it.")
        }
        guard newest <= cutoff(rule, context) else {
            throw Failure("Something inside it changed in the last \(context.hours(for: rule)) hours.")
        }
        return TidyFinding(
            rule: rule.id, path: url.path, title: title, detail: detail, bytes: stats.bytes,
            lastActivity: newest,
            owner: owner, action: action, fingerprint: fingerprint)
    }

    /// The approved finding must still describe exactly what a fresh look finds.
    static func confirm(_ fresh: TidyFinding?, matches finding: TidyFinding) throws {
        guard let fresh, fresh.fingerprint == finding.fingerprint, fresh.action == finding.action,
            fresh.path == finding.path
        else { throw Failure("It changed after MUTX found it.") }
    }

    /// The only commands toolchain rules propose. The engine can refuse anything else.
    static func allowlisted(_ action: TidyAction, home: URL) -> Bool {
        guard action.kind == .command, let executable = action.arguments.first else { return false }
        let arguments = Array(action.arguments.dropFirst())
        if executable == xcrun {
            return arguments.count == 3 && arguments.prefix(2) == ["simctl", "delete"]
                && SimulatorDevice.isUDID(arguments[2])
        }
        if DockerBuildCacheRule.executables.contains(executable) {
            return arguments == DockerBuildCacheRule.arguments
        }
        return CacheTool.all.contains {
            $0.executables(home: home).contains(executable) && $0.arguments == arguments
        }
    }
}
