import Darwin
import Foundation
import os

extension TidyEngine {
    static var toolchainRules: [any TidyRule] {
        [
            IdleDependenciesRule(), IdleBuildOutputsRule(), BuildCachesRule(), XcodeDerivedDataRule(),
            XcodeDeviceSupportRule(), SimulatorRule(unavailable: true), SimulatorRule(unavailable: false),
            PlaywrightBrowsersRule(), PuppeteerBrowsersRule(), CacheToolRule.packageManagers,
            CacheToolRule.downloads, CacheToolRule.builds, DockerBuildCacheRule(), HomebrewCacheRule(),
            HomebrewOldVersionsRule(), SimulatorRuntimesRule(), OldXcodeAppsRule(), AndroidSystemImagesRule(),
            DockerPruneRule(kind: .images), DockerPruneRule(kind: .containers), DockerVolumesRule(),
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
    var isLink: Bool { info.st_mode & S_IFMT == S_IFLNK }
}

/// Shares one expensive result between the rules of one survey, identified by its `context.now`.
/// Acting builds a fresh context, so revalidation never reuses a survey's result. Entries expire after two minutes.
final class SurveyMemo<Value: Sendable>: Sendable {
    private struct Entry: Sendable {
        let key: String
        let made: ContinuousClock.Instant
        let task: Task<Value, any Error>
        var value: Value?
    }
    private struct State: Sendable {
        var current: Entry?
        // A newer survey can replace the cached entry before the old survey's last caller cancels.
        var waiting = [Task<Value, any Error>: Int]()
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var waitingCount: Int { state.withLock { $0.waiting.values.reduce(0, +) } }

    func value(_ key: String, _ make: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let task = state.withLock { state in
            let task: Task<Value, any Error>
            if let current = state.current, current.key == key, !current.task.isCancelled,
                current.made.duration(to: .now) < .seconds(120)
            {
                task = current.task
            } else {
                let cache = SurveyCache.current
                // Detached tasks don't inherit priority; without it a walk the person waits on runs at the default.
                task = Task.detached(priority: Task.currentPriority) {
                    try Task.checkCancellation()
                    let value = try await SurveyCache.$current.withValue(cache) { try await make() }
                    try Task.checkCancellation()
                    return value
                }
                state.current = Entry(key: key, made: .now, task: task)
            }
            state.waiting[task, default: 0] += 1
            return task
        }
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            let stop = state.withLock { state in
                guard let count = state.waiting[task] else { return false }
                if count > 1 {
                    state.waiting[task] = count - 1
                    return false
                }
                state.waiting[task] = nil
                if state.current?.task == task { state.current = nil }
                return true
            }
            if stop { task.cancel() }
        }
        state.withLock { state in
            state.waiting[task] = nil
            if state.current?.task == task, case .success(let value) = result { state.current?.value = value }
        }
        try Task.checkCancellation()
        return try result.get()
    }

    /// The value for `key` if it already finished.
    func finished(_ key: String) -> Value? {
        state.withLock {
            guard let current = $0.current, current.key == key,
                current.made.duration(to: .now) < .seconds(120)
            else { return nil }
            return current.value
        }
    }
}

enum Toolchain {
    static let environment = [
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C", "HOME": NSHomeDirectory(),
    ]
    static let xcrun = "/usr/bin/xcrun"

    /// Entries sorted by name, filtered by name and `d_type` before any stat. Empty when `url` is missing,
    /// unreadable or reached through a symbolic link.
    static func list(
        _ url: URL, untilCancelled: Bool = false, where include: (String, Int32) -> Bool = { _, _ in true }
    ) -> [ToolchainEntry] {
        guard !AppData.closed(url.path) else { return [] }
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
            if untilCancelled && Task.isCancelled { return [] }
            let length = Int(entry.pointee.d_namlen)
            let decoded = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }
            guard let name = decoded, name != ".", name != "..", include(name, Int32(entry.pointee.d_type))
            else {
                continue
            }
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
        return !AppData.closed(url.path) && lstat(url.path, &info) == 0 ? info : nil
    }

    static func isDirectory(_ url: URL) -> Bool { info(url).map { $0.st_mode & S_IFMT == S_IFDIR } ?? false }

    static func modified(_ url: URL) -> Date? { info(url).map(modifiedDate) }

    /// The path without symbolic links, so later `O_NOFOLLOW_ANY` checks only reject links below it.
    static func physical(_ url: URL) -> URL? {
        guard let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        return URL(filePath: String(cString: resolved), directoryHint: .isDirectory)
    }

    /// Identifies one survey's view of `roots`.
    static func key(_ roots: [URL], _ context: TidyContext) -> String {
        ([String(context.now.timeIntervalSince1970), context.home.path] + roots.map(\.path)).joined(
            separator: "\u{0}")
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
        // A tree in use ends the walk at its first recent entry, so it costs little to rule out on every scan.
        let cutoff = cutoff(rule, context)
        let walk = TreeWalk.of(
            url, deadline: Date().addingTimeInterval(20),
            idle: .init(cutoff: cutoff.timeIntervalSince1970, refusesCheckouts: false))
        let stats = walk.stats
        guard !walk.kept else { throw Failure("Something inside it is protected.") }
        guard let newest = stats.newest else { throw Failure("MUTX couldn’t read everything inside it.") }
        guard newest <= cutoff else {
            throw Failure("Something inside it changed in the last \(context.hours(for: rule)) hours.")
        }
        guard stats.complete else { throw Failure("MUTX couldn’t read everything inside it.") }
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
}
