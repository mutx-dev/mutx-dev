import Darwin
import Foundation

/// Persistent record of every run and every item acted on, at `journal.jsonl` in its directory.
///
/// Each line is one event: a run starting or finishing, an item acted on, or an item changing state later. Lines are
/// only ever appended, by any MUTX process, and the latest state of an entry wins. A torn last line is ignored.
/// The journal never stores file contents, commands from repositories or transcripts.
package actor TidyJournal {
    package static let shared = TidyJournal()
    /// Per bundle id, so a debug build never reads or writes the installed app's policy and journal.
    package static var directory: URL {
        URL.applicationSupportDirectory.appending(path: Bundle.main.bundleIdentifier ?? "dev.mutx.desktop")
    }

    /// Where an item went in Trash, so it can be put back or purged only while it is still the same item.
    /// Matched by device and inode of the item and of the Trash folder holding it, never by change time: Finder
    /// writes `.DS_Store` into a trashed folder when someone looks at it, and that must not break Undo.
    struct Identity: Codable, Sendable, Hashable {
        let device: Int64
        let inode: UInt64
        let parentDevice: Int64
        let parentInode: UInt64
        let trashDevice: Int64
        let trashInode: UInt64
    }

    /// Written before acting, so an item acted on just before a crash still shows up in its run.
    private struct Intent: Codable {
        let id: String
        let run: String
        let finding: String
    }

    private struct Change: Codable {
        let id: String
        let state: TidyEntry.State
        let date: Date
    }

    private struct Line: Codable {
        var run: TidyRun?
        var entry: TidyEntry?
        var identity: Identity?
        var unattended: Bool?
        var change: Change?
        var intent: Intent?
    }

    private struct Item {
        var entry: TidyEntry
        let identity: Identity?
        let unattended: Bool
    }

    package let directory: URL
    private var file: URL { directory.appending(path: "journal.jsonl") }
    private var offset: off_t = 0
    private var runIDs: [String] = []
    private var headers: [String: TidyRun] = [:]
    private var items: [String: Item] = [:]
    private var itemIDs: [String] = []
    private var intents: [String: [Intent]] = [:]

    package init(directory: URL = TidyJournal.directory) {
        self.directory = directory
    }

    /// Completed and interrupted runs, newest first, each with the current state of its entries.
    package func runs(limit: Int = 200) -> [TidyRun] {
        refresh()
        var byRun: [String: [TidyEntry]] = [:]
        for id in itemIDs { if let item = items[id] { byRun[item.entry.run, default: []].append(item.entry) } }
        return runIDs.compactMap { id -> TidyRun? in
            guard var run = headers[id] else { return nil }
            run.entries = byRun[id] ?? []
            for intent in intents[id] ?? [] where items[intent.id] == nil && run.finished == nil {
                run.skipped.append(
                    .init(
                        finding: intent.finding,
                        reason: "MUTX stopped while acting on this item. If it’s gone, look for it in Trash."))
            }
            return run
        }
        .sorted { $0.started > $1.started }
        .prefix(max(0, limit)).map { $0 }
    }

    /// Put a trashed entry back where it was. Never overwrites, and only if the item in Trash is still the one
    /// MUTX moved and the original folder is still the same folder.
    package func restore(_ entry: TidyEntry) async throws {
        refresh()
        guard let item = items[entry.id], item.entry.state == .trashed, let trashed = item.entry.trashed,
            let identity = item.identity
        else { throw Failure("Only items MUTX moved to Trash and hasn’t emptied can be put back.") }
        let target = URL(filePath: trashed)
        let original = URL(filePath: item.entry.original)
        let (from, _) = try openRoot(target.deletingLastPathComponent())
        defer { close(from) }
        let (to, parent) = try openRoot(original.deletingLastPathComponent())
        defer { close(to) }
        guard Int64(parent.device) == identity.parentDevice, UInt64(parent.inode) == identity.parentInode,
            Self.matches(from, target.lastPathComponent, identity)
        else { throw Failure("The item or its original folder has changed. Check Trash in Finder.") }
        guard
            renameatx_np(from, target.lastPathComponent, to, original.lastPathComponent, UInt32(RENAME_EXCL))
                == 0
        else {
            if errno == EEXIST {
                throw Failure("Something new is already at \(original.path). MUTX won’t replace it.")
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try append(Line(change: Change(id: entry.id, state: .restored, date: Date())))
    }

    /// Permanently remove MUTX's own trashed items older than the grace period. Only items MUTX moved during
    /// unattended runs, verified by identity. Items a person trashed after review stay until they empty Trash.
    package func purge(graceHours: Int, now: Date) async -> Int64 {
        guard graceHours > 0 else { return 0 }
        refresh()
        let cutoff = now.addingTimeInterval(-Double(graceHours) * 3600)
        var bytes: Int64 = 0
        for id in itemIDs {
            guard let item = items[id], item.unattended, item.entry.state == .trashed,
                item.entry.date <= cutoff,
                let trashed = item.entry.trashed, let identity = item.identity
            else { continue }
            let target = URL(filePath: trashed)
            guard let (fd, _) = try? openRoot(target.deletingLastPathComponent()) else { continue }
            let same = Self.matches(fd, target.lastPathComponent, identity)
            close(fd)
            guard same, (try? FileManager.default.removeItem(at: target)) != nil else { continue }
            guard (try? append(Line(change: Change(id: id, state: .purged, date: now)))) != nil else {
                continue
            }
            bytes &+= item.entry.bytes
        }
        return bytes
    }

    /// Bytes reclaimed by entries since `since` that haven't been put back.
    package func reclaimed(since: Date) -> Int64 {
        refresh()
        return items.values.reduce(0) { total, item in
            item.entry.date >= since && item.entry.state != .restored ? total &+ item.entry.bytes : total
        }
    }

    func begin(_ run: TidyRun) throws {
        var header = run
        header.entries = []
        try append(Line(run: header))
    }

    func intend(_ id: String, run: String, finding: String) throws {
        try append(Line(intent: Intent(id: id, run: run, finding: finding)))
    }

    func record(_ entry: TidyEntry, identity: Identity?, unattended: Bool) throws {
        try append(Line(entry: entry, identity: identity, unattended: unattended))
    }

    func finish(_ run: TidyRun) throws { try begin(run) }

    /// `folder` must be the open Trash folder the item went to.
    private static func matches(_ folder: Int32, _ name: String, _ identity: Identity) -> Bool {
        var trash = stat()
        var info = stat()
        guard fstat(folder, &trash) == 0, fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return false
        }
        return Int64(trash.st_dev) == identity.trashDevice && UInt64(trash.st_ino) == identity.trashInode
            && Int64(info.st_dev) == identity.device && UInt64(info.st_ino) == identity.inode
    }

    /// Append one line atomically. A torn line left by a crash is closed first so it can't swallow this one.
    private func append(_ line: Line) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(file.path, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        var data = try encoder.encode(line) + [UInt8(ascii: "\n")]
        var info = stat()
        var last: UInt8 = 0
        if fstat(fd, &info) == 0, info.st_size > 0, pread(fd, &last, 1, info.st_size - 1) == 1,
            last != UInt8(ascii: "\n")
        {
            data.insert(UInt8(ascii: "\n"), at: 0)
        }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written == data.count else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        refresh()
    }

    /// Read complete lines appended since the last read, by this or any other process.
    private func refresh() {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return }
        if info.st_size < offset { reset() }
        guard info.st_size > offset else { return }
        var data = Data(count: Int(info.st_size - offset))
        let count = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, offset) }
        guard count > 0 else { return }
        data = data.prefix(count)
        guard let end = data.lastIndex(of: UInt8(ascii: "\n")) else { return }
        offset += off_t(end + 1)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for slice in data.prefix(end).split(separator: UInt8(ascii: "\n")) {
            guard let line = try? decoder.decode(Line.self, from: Data(slice)) else { continue }
            apply(line)
        }
    }

    private func reset() {
        offset = 0
        runIDs = []
        headers = [:]
        items = [:]
        itemIDs = []
        intents = [:]
    }

    private func apply(_ line: Line) {
        if let run = line.run {
            if headers[run.id] == nil { runIDs.append(run.id) }
            headers[run.id] = run
        }
        if let entry = line.entry, items[entry.id] == nil {
            items[entry.id] = Item(entry: entry, identity: line.identity, unattended: line.unattended == true)
            itemIDs.append(entry.id)
        }
        if let change = line.change { items[change.id]?.entry.state = change.state }
        if let intent = line.intent { intents[intent.run, default: []].append(intent) }
    }
}
