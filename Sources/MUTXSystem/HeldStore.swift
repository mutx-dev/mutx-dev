import Darwin
import Foundation

/// MUTX's holding folder for root-owned items: `<root>/<run>/<id>/<name>`, with `manifest.jsonl` beside the runs.
///
/// Root deletions are never immediate. An item moves here with one rename on the same volume, the manifest records
/// where it came from and its identity, Undo renames it back, and only a purge after the grace period deletes it.
/// Only the helper writes here, and the folder is readable by its owner alone.
package struct HeldStore: Sendable {
    package let root: String
    /// The owner the holding folder must have: root, or the test user in tests.
    package let owner: uid_t

    package init(root: String, owner: uid_t) {
        self.root = root
        self.owner = owner
    }

    /// Never less than a day, whatever the client asks.
    package static let minimumGraceHours = 24

    private var manifest: String { root + "/manifest.jsonl" }

    /// Moves the checked item into the holding folder. Its folder is still open from the check, so the rename acts on
    /// exactly what was checked; if something else took its place, it goes back and the hold is refused.
    package func hold(_ checked: SystemGate.Checked, _ request: SystemHoldRequest, date: Date) throws
        -> SystemHeldItem
    {
        guard UUID(uuidString: request.id) != nil, UUID(uuidString: request.run) != nil else {
            throw SystemRefusal("The hold has no valid id.")
        }
        guard items()[request.id.lowercased()] == nil else { throw SystemRefusal("That id was used before.") }
        let base = try openRoot()
        defer { close(base) }
        var rootInfo = stat()
        var parentInfo = stat()
        guard fstat(base, &rootInfo) == 0, fstat(checked.parent, &parentInfo) == 0 else {
            throw SystemRefusal("The holding folder can’t be examined.")
        }
        guard rootInfo.st_dev == checked.info.st_dev else {
            throw SystemRefusal("It’s on another volume than MUTX’s holding folder.")
        }
        let run = try folder(request.run, in: base, exclusive: false)
        defer { close(run) }
        let slot = try folder(request.id, in: run, exclusive: true)
        defer { close(slot) }
        let lower = request.id.lowercased()
        let item = SystemHeldItem(
            id: lower, run: request.run.lowercased(), cleanup: request.cleanup, original: request.path,
            held: root + "/" + request.run.lowercased() + "/" + lower + "/" + checked.name,
            bytes: checked.candidate.bytes, date: date, state: .holding, device: Int64(checked.info.st_dev),
            inode: UInt64(checked.info.st_ino), parentDevice: Int64(parentInfo.st_dev),
            parentInode: UInt64(parentInfo.st_ino))
        try append(item)
        guard renameatx_np(checked.parent, checked.name, slot, checked.name, UInt32(RENAME_EXCL)) == 0 else {
            let reason = String(cString: strerror(errno))
            var failed = item
            failed.state = .failed
            try? append(failed)
            throw SystemRefusal("macOS refused to move it: \(reason).")
        }
        var moved = stat()
        guard fstatat(slot, checked.name, &moved, AT_SYMLINK_NOFOLLOW) == 0,
            Int64(moved.st_dev) == item.device, UInt64(moved.st_ino) == item.inode
        else {
            var failed = item
            failed.state = .failed
            try? append(failed)
            guard renameatx_np(slot, checked.name, checked.parent, checked.name, UInt32(RENAME_EXCL)) == 0
            else {
                throw SystemRefusal("It changed while the helper moved it. It’s in \(item.held).")
            }
            throw SystemRefusal("It changed while the helper moved it, so the helper put it back.")
        }
        var held = item
        held.state = .held
        try append(held)
        return held
    }

    /// Renames a held item back to where it was. Never replaces anything and only while it and its original folder
    /// are still the ones the manifest recorded.
    package func restore(_ id: String) throws -> SystemHeldItem {
        guard var item = items()[id.lowercased()], item.state == .held || item.state == .holding else {
            throw SystemRefusal("MUTX isn’t holding that item.")
        }
        let slot = try openSlot(item)
        defer { close(slot) }
        let name = (item.held as NSString).lastPathComponent
        guard matches(slot, name, item) else {
            throw SystemRefusal("The held item changed. It’s in \(item.held).")
        }
        let folder = (item.original as NSString).deletingLastPathComponent
        let parent = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { throw SystemRefusal("Its original folder can’t be opened.") }
        defer { close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0, Int64(info.st_dev) == item.parentDevice,
            UInt64(info.st_ino) == item.parentInode
        else { throw SystemRefusal("Its original folder changed. It’s in \(item.held).") }
        let original = (item.original as NSString).lastPathComponent
        guard renameatx_np(slot, name, parent, original, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST {
                throw SystemRefusal("Something new is already at \(item.original). MUTX won’t replace it.")
            }
            throw SystemRefusal("macOS refused to move it back: \(String(cString: strerror(errno))).")
        }
        item.state = .restored
        try append(item)
        removeEmpty(item)
        return item
    }

    /// Deletes a held item once it has been held for `graceHours`. Only the item the manifest recorded, by identity.
    package func purge(_ id: String, graceHours: Int, now: Date) throws -> SystemHeldItem {
        guard var item = items()[id.lowercased()], item.state == .held else {
            throw SystemRefusal("MUTX isn’t holding that item.")
        }
        let hours = max(graceHours, Self.minimumGraceHours)
        guard now.timeIntervalSince(item.date) >= Double(hours) * 3600 else {
            throw SystemRefusal("It has been held for less than \(hours) hours.")
        }
        let slot = try openSlot(item)
        defer { close(slot) }
        let name = (item.held as NSString).lastPathComponent
        guard matches(slot, name, item) else {
            throw SystemRefusal("The held item changed. It’s in \(item.held).")
        }
        let tree = SystemTree.measure(item.held, deadline: Date().addingTimeInterval(30))
        guard tree.complete, !tree.kept, !SystemKeep.marked(above: item.held), matches(slot, name, item) else {
            throw SystemRefusal("The held item changed, is protected or couldn’t be fully checked.")
        }
        do { try FileManager.default.removeItem(atPath: item.held) } catch {
            throw SystemRefusal("The helper couldn’t delete it: \(error.localizedDescription)")
        }
        item.state = .purged
        try append(item)
        removeEmpty(item)
        return item
    }

    /// The latest record of every item, by id.
    package func items() -> [String: SystemHeldItem] {
        guard let data = FileManager.default.contents(atPath: manifest) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var items: [String: SystemHeldItem] = [:]
        for line in data.split(separator: UInt8(ascii: "\n")) {
            if let item = try? decoder.decode(SystemHeldItem.self, from: Data(line)) { items[item.id] = item }
        }
        return items
    }

    /// Items still in the holding folder.
    package func held() -> [SystemHeldItem] {
        items().values.filter { $0.state == .held }.sorted { ($0.date, $0.id) < ($1.date, $1.id) }
    }

    /// The holding folder, created owner-only if missing. Refuses one that is a link, shared or someone else's.
    private func openRoot() throws -> Int32 {
        if mkdir(root, 0o700) != 0 && errno == ENOENT {
            let base = (root as NSString).deletingLastPathComponent
            try? FileManager.default.createDirectory(
                atPath: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            _ = mkdir(root, 0o700)
        }
        let fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw SystemRefusal("MUTX’s holding folder can’t be opened.") }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == owner, info.st_mode & 0o077 == 0 else {
            close(fd)
            throw SystemRefusal("MUTX’s holding folder isn’t private to the helper.")
        }
        return fd
    }

    private func folder(_ name: String, in parent: Int32, exclusive: Bool) throws -> Int32 {
        let name = name.lowercased()
        if mkdirat(parent, name, 0o700) != 0 && (errno != EEXIST || exclusive) {
            throw SystemRefusal("The helper couldn’t make a place to hold it.")
        }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw SystemRefusal("The helper couldn’t open a place to hold it.") }
        return fd
    }

    private func openSlot(_ item: SystemHeldItem) throws -> Int32 {
        let base = try openRoot()
        defer { close(base) }
        let run = openat(base, item.run, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard run >= 0 else { throw SystemRefusal("The held item is gone.") }
        defer { close(run) }
        let slot = openat(run, item.id, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard slot >= 0 else { throw SystemRefusal("The held item is gone.") }
        return slot
    }

    private func matches(_ slot: Int32, _ name: String, _ item: SystemHeldItem) -> Bool {
        var info = stat()
        return fstatat(slot, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && Int64(info.st_dev) == item.device
            && UInt64(info.st_ino) == item.inode
    }

    private func removeEmpty(_ item: SystemHeldItem) {
        rmdir(root + "/" + item.run + "/" + item.id)
        rmdir(root + "/" + item.run)
    }

    private func append(_ item: SystemHeldItem) throws {
        let fd = open(manifest, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SystemRefusal("The helper couldn’t write its manifest.") }
        defer { close(fd) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        guard let line = try? encoder.encode(item) + [UInt8(ascii: "\n")],
            line.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == line.count
        else { throw SystemRefusal("The helper couldn’t write its manifest.") }
    }
}
