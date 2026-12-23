import CoreServices
import Darwin
import Foundation
import os

/// What earlier surveys measured, kept between surveys so the next one re-measures only what changed. Each entry
/// names the folders it depends on and is dropped as soon as the FSEvents history reports a change in them. Only
/// finding uses it: `TidyEngine.survey` binds it to `current` while rules search, and acting never does, so every
/// action is re-checked from scratch.
///
/// Holds paths, sizes, dates, file identities and Git-derived counts and names. Never file contents.
package final class SurveyCache: @unchecked Sendable {
    /// The cache of the survey running in this task, if any.
    @TaskLocal package static var current: SurveyCache?

    /// Everything is measured again once a day, so a change FSEvents can't attribute to a folder never lasts.
    /// The one such change is a hard link made elsewhere to a file measured earlier, which updates its ctime.
    static let lifetime: TimeInterval = 24 * 3600
    /// Trees with more hard-linked files than this aren't kept: each is checked again before reuse.
    static let linkLimit = 250_000
    static let fileName = "survey-cache.plist"

    /// The device whose FSEvents history vouches for entries. Paths on other volumes are never kept.
    let device: dev_t
    let file: URL
    private let lock = NSLock()
    private var store: Store
    private var open = true
    /// FSEvents had lost events since the last survey, so nothing earlier was kept.
    package let lostHistory: Bool
    /// One survey at a time per process may use the cache; a concurrent one runs without it.
    private static let busy = OSAllocatedUnfairLock(initialState: false)

    struct Store: Codable {
        // Earlier walks and worktree inspections lack nested personal-file protections.
        var version = 2
        /// FSEvents database of `device`. Event ids mean nothing in another one.
        var volume: String
        /// Every change after this event id is still to be applied.
        var cursor: UInt64
        var created: Date
        var walks: [String: TreeWalk] = [:]
        var folders: [String: Folder] = [:]
        var values: [String: Value] = [:]
    }

    /// A folder's subfolders on its own device. Valid while the folder's identity is unchanged, since adding,
    /// removing or renaming an entry updates its modification time.
    struct Folder: Codable, Sendable, Equatable {
        let identity: PathIdentity
        let children: [String]
    }

    /// Any derived value, with the trees and single folders it depends on (folded paths).
    struct Value: Codable {
        let payload: Data
        let subtrees: [String]
        let folders: [String]
    }

    private init(device: dev_t, file: URL, store: Store, lostHistory: Bool) {
        self.device = device
        self.file = file
        self.store = store
        self.lostHistory = lostHistory
    }

    /// Opens the cache in `directory` and drops everything FSEvents reports changed since it was saved. Nil when
    /// another survey in this process holds it or FSEvents has no history for the home volume.
    package static func begin(in directory: URL, home: URL, now: Date = Date(), timeout: TimeInterval = 60)
        -> SurveyCache?
    {
        guard
            busy.withLock({ busy in
                defer { busy = true }
                return !busy
            })
        else { return nil }
        var info = stat()
        guard lstat(home.path, &info) == 0, let volume = DiskChanges.volume(info.st_dev) else {
            busy.withLock { $0 = false }
            return nil
        }
        let file = directory.appending(path: fileName)
        let start = FSEventsGetCurrentEventId()
        var store = Store(volume: volume, cursor: start, created: now)
        var lostHistory = false
        if let data = try? Data(contentsOf: file),
            let saved = try? PropertyListDecoder().decode(Store.self, from: data),
            saved.version == store.version,
            saved.volume == volume, saved.cursor <= start, now.timeIntervalSince(saved.created) < lifetime,
            saved.created <= now
        {
            let marker = directory.appending(path: "survey-cache.marker", directoryHint: .isDirectory)
            if let changes = DiskChanges.since(saved.cursor, after: start, marker: marker, timeout: timeout) {
                store = saved
                store.cursor = start
                prune(&store, changes)
                lostHistory = changes.everything
            }
        }
        return SurveyCache(device: info.st_dev, file: file, store: store, lostHistory: lostHistory)
    }

    /// Saves what this survey measured, with the event id it started at, and lets the next survey open the cache.
    package func end() {
        let data = lock.withLock { () -> Data? in
            guard open else { return nil }
            open = false
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            return try? encoder.encode(store)
        }
        if let data {
            try? FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
        Self.busy.withLock { $0 = false }
    }

    /// Removes the saved cache, for when usage of it must start over.
    package static func forget(in directory: URL) {
        try? FileManager.default.removeItem(at: directory.appending(path: fileName))
    }

    // MARK: Entries

    /// The key under which the folder at `path` is kept, and its identity, or nil when it can't be kept: not a
    /// folder, reached through a link, or on another volume. `physical` skips the link check for a path built
    /// from a physical folder and a subfolder's name.
    func place(_ path: String, physical: Bool = false) -> (key: String, identity: PathIdentity)? {
        var info = stat()
        guard path.hasPrefix("/"), !AppData.closed(path), lstat(path, &info) == 0, info.st_dev == device,
            (info.st_mode & S_IFMT) == S_IFDIR
        else { return nil }
        if !physical {
            guard let resolved = realpath(path, nil) else { return nil }
            defer { free(resolved) }
            guard String(cString: resolved) == path else { return nil }
        }
        return (Self.fold(path), PathIdentity(info))
    }

    func walk(_ key: String) -> TreeWalk? { lock.withLock { store.walks[key] } }

    func remember(_ walk: TreeWalk, at key: String) {
        lock.withLock { if open { store.walks[key] = walk } }
    }

    func folder(_ key: String) -> Folder? { lock.withLock { store.folders[key] } }

    func remember(_ folder: Folder, at key: String) {
        lock.withLock { if open { store.folders[key] = folder } }
    }

    /// A value kept under `key`, if nothing it depends on changed. Callers still compare any identities they kept.
    func value<T: Codable>(_ key: String, as type: T.Type) -> T? {
        guard let payload = lock.withLock({ store.values[key]?.payload }) else { return nil }
        return try? PropertyListDecoder().decode(Wrapped<T>.self, from: payload).value
    }

    /// Keeps `value` until anything below `subtrees` or directly in `folders` changes.
    func remember<T: Codable>(_ value: T, at key: String, subtrees: [URL], folders: [URL] = []) {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let payload = try? encoder.encode(Wrapped(value: value)) else { return }
        let entry = Value(
            payload: payload, subtrees: subtrees.map { Self.fold($0.path) },
            folders: folders.map { Self.fold($0.path) })
        lock.withLock { if open { store.values[key] = entry } }
    }

    /// Property lists need a container at the top, so single values are wrapped.
    private struct Wrapped<T: Codable>: Codable {
        let value: T
    }

    // MARK: Invalidation

    /// APFS compares names case-insensitively after normalization; FSEvents reports names as stored.
    static func fold(_ path: String) -> String {
        var path = path.precomposedStringWithCanonicalMapping.lowercased()
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    static func prune(_ store: inout Store, _ changes: DiskChanges.Found) {
        if changes.everything {
            store.walks = [:]
            store.folders = [:]
            store.values = [:]
            return
        }
        let index = DiskChanges.Index(changes)
        // FSEvents may report a removed folder only as a change in its parent, so an entry under a changed
        // folder that no longer exists goes too. Keys are folded; a miss on a case-sensitive volume only costs
        // a fresh walk.
        func removed(_ key: String) -> Bool {
            guard let slash = key.lastIndex(of: "/"), key.count > 1 else { return false }
            let parent = slash == key.startIndex ? "/" : String(key[..<slash])
            var info = stat()
            return index.changed(in: parent) && lstat(key, &info) != 0
        }
        store.walks = store.walks.filter { !index.changed(below: $0.key) && !removed($0.key) }
        store.folders = store.folders.filter { !index.changed(in: $0.key) && !removed($0.key) }
        store.values = store.values.filter { _, value in
            !value.subtrees.contains(where: index.changed(below:))
                && !value.folders.contains(where: index.changed(in:))
        }
    }
}

/// Device, inode and nanosecond modification and change times, from lstat.
package struct PathIdentity: Codable, Sendable, Hashable {
    let device: Int32
    let inode: UInt64
    let modified: Int64
    let changed: Int64

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        changed = Int64(info.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(info.st_ctimespec.tv_nsec)
    }

    static func of(_ path: String) -> PathIdentity? {
        var info = stat()
        return lstat(path, &info) == 0 ? PathIdentity(info) : nil
    }
}

/// Reads the FSEvents history: which folders changed since an event id.
package enum DiskChanges {
    package struct Found: Sendable {
        /// Folders whose direct contents changed, folded.
        package var folders = Set<String>()
        /// Folders FSEvents could only say something below changed.
        package var scans = Set<String>()
        /// History was lost; nothing can be trusted.
        package var everything = false
        /// Only because FSEvents dropped events, which it pairs with a rescan of the folders concerned, so the disk
        /// index can rescan those instead of walking everything.
        package var droppedOnly = false
        /// `folders` and `scans` as FSEvents reported them, unfolded, for walking the index's names.
        package var reportedFolders = Set<String>()
        package var reportedScans = Set<String>()

        package init() {}
    }

    /// The FSEvents database id of `device`, or nil when it keeps no history.
    static func volume(_ device: dev_t) -> String? {
        guard let uuid = FSEventsCopyUUIDForDevice(device) else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }

    /// Changes after `cursor`, complete up to at least event `start`: FSEvents replays history out of order, so
    /// both the end of the replay and a file made and removed in `marker` after `start` are waited for. Nil when
    /// the history couldn't be read in time.
    static func since(_ cursor: UInt64, after start: UInt64, marker: URL, timeout: TimeInterval) -> Found? {
        try? FileManager.default.createDirectory(at: marker, withIntermediateDirectories: true)
        // FSEvents reports physical paths.
        let target = SurveyCache.fold(StorageLocation.physical(marker).path)
        let reader = Reader(marker: target, start: start)
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(reader).toOpaque(), retain: nil, release: nil,
            copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, ids in
            guard let info else { return }
            let reader = Unmanaged<Reader>.fromOpaque(info).takeUnretainedValue()
            let names = unsafeBitCast(paths, to: NSArray.self)
            for index in 0..<count {
                guard let path = names[index] as? String else { continue }
                reader.add(path, flags[index], ids[index])
            }
        }
        guard
            let stream = FSEventStreamCreate(
                nil, callback, &context, ["/"] as CFArray, cursor, 0,
                FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer))
        else { return nil }
        let queue = DispatchQueue(label: "dev.mutx.survey-changes", target: .global(qos: .caller))
        FSEventStreamSetDispatchQueue(stream, queue)
        defer {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        guard FSEventStreamStart(stream) else { return nil }
        let probe = marker.appending(path: UUID().uuidString)
        guard FileManager.default.createFile(atPath: probe.path, contents: nil) else { return nil }
        unlink(probe.path)
        guard reader.done.wait(timeout: .now() + timeout) == .success else { return nil }
        return queue.sync { reader.found }
    }

    /// Collects events on the stream's queue until the marker shows up.
    final class Reader: @unchecked Sendable {
        let marker: String
        let start: UInt64
        let done = DispatchSemaphore(value: 0)
        var found = Found()
        private var replayed = false
        private var marked = false
        private var finished = false

        init(marker: String, start: UInt64) {
            self.marker = marker
            self.start = start
        }

        func add(_ path: String, _ flags: FSEventStreamEventFlags, _ id: FSEventStreamEventId) {
            guard !finished else { return }
            let dropped = kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped
            if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone) != 0 {
                replayed = true
            } else if flags & FSEventStreamEventFlags(dropped) != 0, id > start {
                // On a busy Mac the live events that follow the history overflow almost every time. The next replay
                // starts at `start` and reads them from the log, so nothing is lost. The stream is past `start`,
                // which is all the marker would show, and its own event may be among the dropped.
                marked = true
            } else {
                let lost = kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged
                if flags & FSEventStreamEventFlags(lost) != 0 {
                    found.everything = true
                    found.droppedOnly = false
                } else if flags & FSEventStreamEventFlags(dropped) != 0 {
                    found.droppedOnly = !found.everything || found.droppedOnly
                    found.everything = true
                    found.scans.insert(SurveyCache.fold(path))
                    found.reportedScans.insert(path)
                }
                // A volume mounted or unmounted on a folder changes what is under it.
                let whole =
                    kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagMount
                    | kFSEventStreamEventFlagUnmount
                let folded = SurveyCache.fold(path)
                if flags & FSEventStreamEventFlags(whole) != 0 {
                    found.scans.insert(folded)
                    found.reportedScans.insert(path)
                } else {
                    found.folders.insert(folded)
                    found.reportedFolders.insert(path)
                }
                if id > start && folded == marker { marked = true }
            }
            if replayed && marked {
                finished = true
                done.signal()
            }
        }
    }

    /// Answers whether a folded path is affected by the changes found.
    struct Index {
        private let folders: Set<String>
        private let sorted: [String]
        private let scans: Set<String>
        private let sortedScans: [String]

        init(_ found: Found) {
            folders = found.folders
            sorted = found.folders.sorted()
            scans = found.scans
            sortedScans = found.scans.sorted()
        }

        /// Something at or below `path` changed.
        func changed(below path: String) -> Bool {
            folders.contains(path) || Self.any(sorted, below: path) || Self.any(sortedScans, below: path)
                || scanned(path)
        }

        /// The direct contents of `path` changed.
        func changed(in path: String) -> Bool { folders.contains(path) || scanned(path) }

        /// `path` or one of its ancestors must be scanned again.
        private func scanned(_ path: String) -> Bool {
            guard !scans.isEmpty else { return false }
            var current = Substring(path)
            while true {
                if scans.contains(String(current)) { return true }
                guard let slash = current.lastIndex(of: "/") else { return false }
                if slash == current.startIndex { return scans.contains("/") }
                current = current[..<slash]
            }
        }

        private static func any(_ sorted: [String], below path: String) -> Bool {
            let prefix = path == "/" ? "/" : path + "/"
            var low = 0
            var high = sorted.count
            while low < high {
                let middle = (low + high) / 2
                if sorted[middle] < prefix { low = middle + 1 } else { high = middle }
            }
            return low < sorted.count && sorted[low].hasPrefix(prefix)
        }
    }
}
