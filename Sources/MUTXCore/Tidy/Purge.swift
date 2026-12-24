import Darwin
import Foundation

extension TidyEngine {
    /// True when cleaning up `finding` deletes it for good instead of moving it to Trash, if its volume allows.
    package static func removesForGood(_ finding: TidyFinding, policy: TidyPolicy) -> Bool {
        guard let rule = NukeLevel.planRules[finding.rule] ?? rule(finding.rule) else { return false }
        return TidyExecutor.removesForGood(finding, rule: rule, policy: policy)
    }
}

/// MUTX's own folder for items it deletes for good: `Purge` beside the journal, with one folder per run. Acting moves
/// an item into its run's folder with one rename, as cheap as a move to Trash, and `Purger` deletes the folder
/// afterwards, off the run's critical path. Only an item on the folder's own volume can go there.
struct PurgeFolder: Sendable {
    let url: URL

    /// The run's folder, created if needed and opened without following any symbolic link. It and the purge folder
    /// must belong to the person, be private to them and sit on `device`. Nil otherwise, and the item goes to Trash.
    func open(run: String, device: Int64) -> (fd: Int32, url: URL)? {
        guard Self.plain(run) else { return nil }
        if mkdir(url.path, 0o700) != 0 && errno != EEXIST { return nil }
        guard let (root, key) = try? openRoot(url) else { return nil }
        defer { close(root) }
        var info = stat()
        guard Int64(key.device) == device, fstat(root, &info) == 0, info.st_mode & 0o077 == 0 else {
            return nil
        }
        if mkdirat(root, run, 0o700) != 0 && errno != EEXIST { return nil }
        let fd = openat(root, run, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), Int64(info.st_dev) == device,
            info.st_mode & 0o077 == 0
        else {
            close(fd)
            return nil
        }
        return (fd, url.appending(path: run, directoryHint: .isDirectory))
    }

    /// Run folders still inside: a quit or crash left them before they were deleted, or something in them couldn't
    /// be deleted, or isn't MUTX's to delete.
    func leftovers() -> [URL] {
        guard let (root, _) = try? openRoot(url) else { return [] }
        defer { close(root) }
        return (PurgeTree.names(root) ?? []).compactMap { name in
            let text = PurgeTree.text(name)
            return Self.plain(text) ? url.appending(path: text, directoryHint: .isDirectory) : nil
        }
    }

    /// Run and entry ids are lowercase UUIDs. Nothing else is created or deleted here.
    static func plain(_ name: String) -> Bool {
        UUID(uuidString: name) != nil && name == name.lowercased()
    }
}

/// One run's purge folders, opened at most once per volume, so each item costs only its rename. Used by one run's
/// act loop, several items at once.
final class PurgeBins: @unchecked Sendable {
    private let lock = NSLock()
    private let purge: PurgeFolder
    private let run: String
    private var opened = [Int64: (fd: Int32, url: URL)?]()

    init(_ purge: PurgeFolder, run: String) {
        self.purge = purge
        self.run = run
    }

    /// The run's folder on `device`, or nil when MUTX can't use one there and the item goes to Trash.
    func folder(on device: Int64) -> (fd: Int32, url: URL)? {
        lock.lock()
        defer { lock.unlock() }
        if let known = opened[device] { return known }
        let bin = purge.open(run: run, device: device)
        opened[device] = bin
        return bin
    }

    func close() {
        for case let (fd, _)? in opened.values { Darwin.close(fd) }
        opened = [:]
    }
}

/// Deletes run folders inside the purge folder in the background. Each folder is deleted once at a time, its items
/// several at once.
package actor Purger {
    package static let shared = Purger()
    private var running = [String: Task<Void, Never>]()

    /// Starts deleting, in `folder`, a run folder directly inside `root`, the entries named in `approved`: the ids of
    /// the run's journal entries recorded as deleted. Anything else in the folder stays. Returns at once, unless that
    /// folder is already under way. `done` gets the approved entries that couldn't be deleted completely. A person
    /// waiting for the space gets `.userInitiated`; on a busy Mac `.utility` work waits behind everything else.
    func start(
        _ folder: URL, in root: URL, approved: Set<String>, qos: DispatchQoS.QoSClass = .utility,
        done: @escaping @Sendable (_ left: Set<String>) async -> Void
    ) {
        let key = folder.path
        guard running[key] == nil, folder.deletingLastPathComponent().path == root.path else { return }
        running[key] = Task.detached {
            let left = await withCheckedContinuation { finished in
                DispatchQueue.global(qos: qos).async {
                    finished.resume(
                        returning: PurgeTree.empty(folder.lastPathComponent, in: root, approved: approved))
                }
            }
            await done(left)
            await self.finished(key)
        }
    }

    private func finished(_ key: String) { running[key] = nil }

    /// Returns once nothing is being deleted. The command line waits for this before it reports and exits.
    package func drained() async {
        while let task = running.values.first { await task.value }
    }
}

/// Deletion that stays inside one folder: every step is relative to an open folder, a symbolic link is removed
/// rather than followed, and a folder on another device, such as a mount point, is never entered or removed.
enum PurgeTree {
    /// Deletes the entries of `name` inside `root` that `approved` names, several at once, then `name` if that left
    /// it empty. Returns the approved entries still there, wholly or in part. Other entries are never touched: an
    /// item MUTX refused after moving it, or found in place of what it moved, has no approved name.
    static func empty(_ name: String, in root: URL, approved: Set<String>) -> Set<String> {
        guard PurgeFolder.plain(name), let (parent, key) = try? openRoot(root) else { return approved }
        defer { close(parent) }
        let run = Array(name.utf8CString)
        var info = stat()
        guard fstatat(parent, run, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT ? [] : approved
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_dev == key.device else { return approved }
        let fd = openat(parent, run, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return approved }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
            let entries = names(fd)
        else { return approved }
        let items = entries.filter { approved.contains(text($0)) }
        // Half the cores, like the liveness check, so whatever runs next keeps the rest. At most four: each worker
        // holds a descriptor per level of the tree it is in.
        let workers = max(1, min(items.count, 4, ProcessInfo.processInfo.activeProcessorCount / 2))
        let queue = Ticket()
        let left = Left()
        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            while case let current = queue.next(), current < items.count {
                if !remove(items[current], in: fd, device: key.device) { left.add(items[current]) }
            }
        }
        _ = unlinkat(parent, run, AT_REMOVEDIR)
        return left.names
    }

    /// Removes the entry `name` (NUL-terminated) of the open folder `parent`. True when it's gone.
    static func remove(_ name: [CChar], in parent: Int32, device: dev_t) -> Bool {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
        guard info.st_mode & S_IFMT == S_IFDIR else { return unlinkat(parent, name, 0) == 0 || errno == ENOENT }
        guard info.st_dev == device else { return false }
        var fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == EACCES, info.st_uid == geteuid(),
            fchmodat(parent, name, 0o700, AT_SYMLINK_NOFOLLOW) == 0
        {
            fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else { return errno == ENOENT }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else {
            return false
        }
        // Read-only folders, such as some package caches, need write and search permission to be emptied.
        if opened.st_mode & 0o700 != 0o700, opened.st_uid == geteuid() {
            _ = fchmod(fd, (opened.st_mode & 0o7777) | 0o700)
        }
        guard let children = names(fd) else { return false }
        var empty = true
        for child in children where !remove(child, in: fd, device: device) { empty = false }
        return empty && (unlinkat(parent, name, AT_REMOVEDIR) == 0 || errno == ENOENT)
    }

    /// Deletes the installed dependencies and build output anywhere inside the checkout `name` of the open folder
    /// `parent`. Each kind needs the file beside or inside it that proves which tool made it. True when any went.
    static func strip(_ name: String, in parent: Int32, device: dev_t) -> Bool {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == device, let entries = names(fd) else { return false }
        let siblings = Set(entries.map(text))
        var stripped = false
        for entry in entries {
            let child = text(entry)
            guard child != ".git", fstatat(fd, entry, &info, AT_SYMLINK_NOFOLLOW) == 0,
                info.st_mode & S_IFMT == S_IFDIR
            else { continue }
            if rebuildable(child, beside: siblings, in: fd) {
                _ = remove(entry, in: fd, device: device)
                stripped = true
            } else if strip(child, in: fd, device: device) {
                stripped = true
            }
        }
        return stripped
    }

    private static func rebuildable(_ name: String, beside siblings: Set<String>, in parent: Int32) -> Bool {
        switch name {
        case "node_modules", ".next", ".nuxt", ".turbo", ".svelte-kit", ".parcel-cache":
            siblings.contains("package.json")
        case ".build": siblings.contains("Package.swift")
        case "target": siblings.contains("Cargo.toml")
        case "Pods": siblings.contains("Podfile")
        case ".venv", "venv": standardEnvironment(name, in: parent)
        case "__pycache__", ".mypy_cache", ".pytest_cache", ".ruff_cache": true
        default: false
        }
    }

    /// People and agents keep other work in Python environments too. Only one with nothing extra at its top goes.
    private static func standardEnvironment(_ name: String, in parent: Int32) -> Bool {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard let entries = names(fd).map({ Set($0.map(text)) }) else { return false }
        return entries.isSuperset(of: ["pyvenv.cfg", "bin", "lib"])
            && entries.isSubset(of: [
                "pyvenv.cfg", "bin", "lib", "lib64", "include", "share", "etc", ".gitignore", ".lock",
                "CACHEDIR.TAG", ".DS_Store",
            ])
    }

    /// A NUL-terminated entry name as text.
    static func text(_ name: [CChar]) -> String {
        String(decoding: name.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// The entries of the open folder `fd`, NUL-terminated, without `.` and `..`. Read in full before anything is
    /// deleted, because removing entries while reading a folder may skip some.
    static func names(_ fd: Int32) -> [[CChar]]? {
        let copy = dup(fd)
        guard copy >= 0 else { return nil }
        guard let folder = fdopendir(copy) else {
            close(copy)
            return nil
        }
        defer { closedir(folder) }
        rewinddir(folder)
        var result = [[CChar]]()
        while let entry = readdir(folder) {
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                Array(raw.prefix(length).map { CChar(bitPattern: $0) }) + [0]
            }
            if name == [46, 0] || name == [46, 46, 0] { continue }
            result.append(name)
        }
        return result
    }
}

/// The entries the workers emptying one run folder couldn't delete completely.
private final class Left: @unchecked Sendable {
    private let lock = NSLock()
    private var entries = Set<String>()

    func add(_ name: [CChar]) {
        let text = PurgeTree.text(name)
        lock.lock()
        entries.insert(text)
        lock.unlock()
    }

    var names: Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

/// Hands out increasing numbers to the workers emptying one run folder.
private final class Ticket: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value - 1
    }
}
