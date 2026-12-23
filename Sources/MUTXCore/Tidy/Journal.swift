import Darwin
import Foundation
import MUTXSystem

/// Persistent record of every run and every item acted on, at `journal.jsonl` in its directory.
///
/// Each line is one event: a run starting or finishing, an item acted on, or an item changing state later. Lines are
/// only ever appended, by any MUTX process, and the latest state of an entry wins. A torn last line is ignored.
/// The journal never stores file contents, commands from repositories or transcripts.
package actor TidyJournal {
    package static let shared = TidyJournal()
    /// Names MUTX's data folder and defaults. A bare `swift build` binary has no bundle, so it uses the debug app's
    /// data and never the installed app's.
    package static var identifier: String { Bundle.main.bundleIdentifier ?? "dev.mutx.desktop.debug" }
    /// Per bundle id, so a debug build never reads or writes the installed app's policy and journal.
    package static var directory: URL {
        URL.applicationSupportDirectory.appending(path: identifier)
    }

    /// Where an item went in Trash, so it can be put back or purged only while it is still the same item.
    /// Undo matches the device and inode of the item and its Trash folder. Even when Finder adds a
    /// `.DS_Store` and further changes block a purge, the person can still put the folder back.
    struct Identity: Codable, Sendable, Hashable {
        let device: Int64
        let inode: UInt64
        let parentDevice: Int64
        let parentInode: UInt64
        let trashDevice: Int64
        let trashInode: UInt64
        // Capture after the rename changes ctime. ISO 8601 receipt dates lose subsecond precision.
        // Older and crash-recovered receipts can still be undone, but lack proof for automatic deletion.
        var movedAtNanoseconds: UInt64? = clock_gettime_nsec_np(CLOCK_REALTIME)

        func covers(_ seconds: Int, _ nanoseconds: Int) -> Bool {
            guard let time = movedAtNanoseconds, time > 0 else { return false }
            return (seconds, nanoseconds) <= (Int(time / 1_000_000_000), Int(time % 1_000_000_000))
        }
    }

    /// Where a target was right before MUTX acted on it, so a crash between acting and recording can be resolved.
    struct Spot: Codable, Sendable, Hashable {
        let path: String
        let device: Int64
        let inode: UInt64
        let parentDevice: Int64
        let parentInode: UInt64

        /// Nil when `url` or its folder can't be examined.
        init?(_ url: URL) {
            var info = stat()
            var folder = stat()
            guard lstat(url.path, &info) == 0, lstat(url.deletingLastPathComponent().path, &folder) == 0 else {
                return nil
            }
            path = url.path
            device = Int64(info.st_dev)
            inode = UInt64(info.st_ino)
            parentDevice = Int64(folder.st_dev)
            parentInode = UInt64(folder.st_ino)
        }

        /// True while the same item is still at `path`, in the same folder.
        var present: Bool { Spot(URL(filePath: path)) == self }
    }

    /// A worktree's Git administrative folder (`<common>/worktrees/<name>`). MUTX moves it to Trash with the
    /// worktree, which is what `git worktree prune` would delete, so Undo can bring both back.
    struct Admin: Codable, Sendable, Hashable {
        let common: String
        let original: String
        let trashed: String?
        let identity: Identity?
    }

    /// Written right before acting, after every check passed. A crash before the outcome is recorded leaves it
    /// without an entry or outcome; `reconcile` then finds the item in place or in Trash by identity.
    struct Intent: Codable, Sendable {
        let id: String
        let run: String
        let finding: String
        var rule: String?
        var bytes: Int64?
        var unattended: Bool?
        var target: Spot?
        var admin: Spot?
        var common: String?
        var restore: String?
        /// What the action promised to free.
        var freeable: Int64?
        var worktree: TidyEntry.Worktree?
        var repository: TidyEntry.Repository?
        /// Where in the purge folder an item that rebuilds itself goes to be deleted for good.
        var purge: String?
    }

    /// Why an intended action didn't happen. `failed` is false when MUTX stopped before acting.
    private struct Outcome: Codable {
        let id: String
        let reason: String
        let failed: Bool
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
        var admin: Admin?
        var change: Change?
        var intent: Intent?
        var outcome: Outcome?
    }

    private struct Item {
        var entry: TidyEntry
        let identity: Identity?
        let unattended: Bool
        let admin: Admin?
        /// In the system helper's holding folder, which only the helper can reach.
        var held: Bool { identity == nil && entry.held }
    }

    package let directory: URL
    /// Puts back and purges held items.
    private let helper: any SystemHelping
    private var file: URL { directory.appending(path: "journal.jsonl") }
    private var offset: off_t = 0
    private var runIDs: [String] = []
    private var headers: [String: TidyRun] = [:]
    private var items: [String: Item] = [:]
    private var itemIDs: [String] = []
    private var intents: [String: [Intent]] = [:]
    private var outcomes: [String: Outcome] = [:]

    package init(directory: URL = TidyJournal.directory, helper: any SystemHelping = SystemHelperClient.live) {
        self.directory = directory
        self.helper = helper
    }

    /// Completed and interrupted runs, newest first, each with the current state of its entries.
    package func runs(limit: Int = 200) -> [TidyRun] {
        refresh()
        var byRun: [String: [TidyEntry]] = [:]
        for id in itemIDs { if let item = items[id] { byRun[item.entry.run, default: []].append(item.entry) } }
        return runIDs.compactMap { id -> TidyRun? in
            guard var run = headers[id] else { return nil }
            run.entries = byRun[id] ?? []
            for intent in intents[id] ?? []
            where items[intent.id] == nil && run.finished == nil
                && !run.skipped.contains(where: { $0.finding == intent.finding })
            {
                run.skipped.append(
                    .init(
                        finding: intent.finding,
                        reason: outcomes[intent.id]?.reason
                            ?? "MUTX stopped while acting on this item. If it’s gone, look for it in Trash."))
            }
            return run
        }
        .sorted { $0.started > $1.started }
        .prefix(max(0, limit)).map { $0 }
    }

    /// Read-only preflight for ordinary Trash. The system helper verifies its own items during restoration.
    /// Undo always checks again under the tidy lock, including both halves of a linked worktree.
    package func undoable(_ entries: [TidyEntry]) -> Set<String> {
        refresh()
        var available = Set<String>()
        for entry in entries where entry.state == .trashed {
            guard let item = items[entry.id], item.entry.run == entry.run,
                item.entry.original == entry.original,
                item.entry.state == .trashed, let trashed = item.entry.trashed, let identity = item.identity,
                Self.canRestore(trashed, to: item.entry.original, identity, rule: item.entry.rule)
            else { continue }
            if let admin = item.admin, let moved = admin.trashed {
                guard let identity = admin.identity, Self.canRestore(moved, to: admin.original, identity)
                else { continue }
            }
            available.insert(entry.id)
        }
        return available
    }

    /// Only the shared parent can be owned by macOS. The selected app and its Trash entry
    /// must still belong to this user and pass the same identity checks as other moves.
    static func originalParent(of url: URL, rule: String?) throws -> (Int32, DiskKey) {
        let folder = url.deletingLastPathComponent()
        guard rule == MacAppRule.ruleID, folder.path == "/Applications", url.pathExtension == "app" else {
            return try openRoot(folder)
        }
        let (fd, key) = try openRoot(folder, anyOwner: true)
        guard faccessat(fd, ".", W_OK | X_OK, 0) == 0 else {
            close(fd)
            throw POSIXError(.EACCES)
        }
        return (fd, key)
    }

    private static func canRestore(
        _ trashed: String, to path: String, _ identity: Identity, rule: String? = nil
    ) -> Bool {
        let target = URL(filePath: trashed)
        let original = URL(filePath: path)
        guard let (from, _) = try? openTrash(target.deletingLastPathComponent()) else { return false }
        defer { close(from) }
        guard let (to, parent) = try? originalParent(of: original, rule: rule) else { return false }
        defer { close(to) }
        var info = stat()
        return Int64(parent.device) == identity.parentDevice && UInt64(parent.inode) == identity.parentInode
            && matches(from, target.lastPathComponent, identity)
            && fstatat(to, original.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
    }

    /// Put a trashed entry back where it was. Never overwrites, and only if the item in Trash is still the one
    /// MUTX moved and the original folder is still the same folder. A worktree's Git folder comes back first, then
    /// the worktree, then `git worktree repair` relinks them.
    package func restore(_ entry: TidyEntry) async throws {
        refresh()
        if let item = items[entry.id], item.entry.state == .trashed, item.held {
            // The helper checks the held item and its original folder by identity and never replaces anything.
            try await helper.restore(entry.id)
            try append(Line(change: Change(id: entry.id, state: .restored, date: Date())))
            return
        }
        guard let item = items[entry.id], item.entry.state == .trashed, let trashed = item.entry.trashed,
            let identity = item.identity
        else { throw Failure("Only items MUTX moved to Trash and hasn’t emptied can be put back.") }
        let target = URL(filePath: trashed)
        let original = URL(filePath: item.entry.original)
        let (from, _) = try openTrash(target.deletingLastPathComponent())
        defer { close(from) }
        let (to, parent) = try Self.originalParent(of: original, rule: item.entry.rule)
        defer { close(to) }
        guard Int64(parent.device) == identity.parentDevice, UInt64(parent.inode) == identity.parentInode,
            Self.matches(from, target.lastPathComponent, identity)
        else { throw Failure("The item or its original folder has changed. Check Trash in Finder.") }
        let undoAdmin = try restoreAdmin(item.admin)
        guard
            renameatx_np(from, target.lastPathComponent, to, original.lastPathComponent, UInt32(RENAME_EXCL))
                == 0
        else {
            let code = errno
            undoAdmin?()
            if code == EEXIST {
                throw Failure("Something new is already at \(original.path). MUTX won’t replace it.")
            }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        try append(Line(change: Change(id: entry.id, state: .restored, date: Date())))
        guard let admin = item.admin else { return }
        do {
            _ = try await Git(at: URL(filePath: admin.common, directoryHint: .isDirectory)).run(
                ["worktree", "repair", original.path], timeout: 60)
        } catch {
            throw Failure(
                "It’s back, but Git couldn’t relink the worktree. Run git worktree repair in the repository. "
                    + error.localizedDescription)
        }
    }

    /// Moves a worktree's Git folder back from Trash. Returns how to move it back into Trash if the worktree itself
    /// can't follow. Nil when there is nothing to move.
    private func restoreAdmin(_ admin: Admin?) throws -> (() -> Void)? {
        guard let admin, let trashed = admin.trashed, let identity = admin.identity else { return nil }
        let target = URL(filePath: trashed)
        let original = URL(filePath: admin.original)
        // `git worktree prune` removes the empty `worktrees` folder after the last entry.
        if mkdir(original.deletingLastPathComponent().path, 0o755) != 0 && errno != EEXIST {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let (from, _) = try openTrash(target.deletingLastPathComponent())
        defer { close(from) }
        let (to, parent) = try openRoot(original.deletingLastPathComponent())
        defer { close(to) }
        guard Int64(parent.device) == identity.parentDevice, UInt64(parent.inode) == identity.parentInode,
            Self.matches(from, target.lastPathComponent, identity)
        else { throw Failure("The worktree’s Git folder in Trash has changed. Check Trash in Finder.") }
        guard
            renameatx_np(from, target.lastPathComponent, to, original.lastPathComponent, UInt32(RENAME_EXCL))
                == 0
        else {
            if errno == EEXIST {
                throw Failure(
                    "Git already has a worktree named \(original.lastPathComponent). MUTX won’t replace it.")
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return { _ = renamex_np(original.path, target.path, UInt32(RENAME_EXCL)) }
    }

    /// Permanently remove MUTX's own trashed items older than the grace period. Only items MUTX moved during
    /// unattended runs, verified by identity. Items a person trashed after review stay until they empty Trash.
    /// A worktree's Git folder goes with it, which is what `git worktree prune` would have done. `shorter` maps rule
    /// ids to a shorter grace period of their own; a policy grace of 0 still leaves Trash alone. Returns how many
    /// items went and what they promised to free when they were trashed.
    ///
    /// Held system items are purged after the grace period whoever approved them: there is no Trash to empty by
    /// hand. With `heldOnly`, Trash is left alone.
    package func purge(
        graceHours: Int, now: Date, heldOnly: Bool = false, shorter: [String: Int] = [:],
        permitted: @Sendable () -> Bool = { true }
    ) async
        -> (
            items: Int, promised: Int64
        )
    {
        guard graceHours > 0 else { return (0, 0) }
        refresh()
        var purged = 0
        var bytes: Int64 = 0
        for id in itemIDs {
            guard let item = items[id], item.entry.state == .trashed else { continue }
            let grace = min(graceHours, shorter[item.entry.rule] ?? graceHours)
            guard item.entry.date <= now.addingTimeInterval(-Double(grace) * 3600) else { continue }
            if item.held {
                guard permitted() else { break }
                guard (try? await helper.purge(id, graceHours: graceHours)) != nil,
                    (try? append(Line(change: Change(id: id, state: .purged, date: now)))) != nil
                else { continue }
                purged += 1
                bytes &+= item.entry.promised
                continue
            }
            guard !heldOnly, item.unattended, let trashed = item.entry.trashed, let identity = item.identity,
                safeToPurge(trashed, original: item.entry.original, identity: identity)
            else { continue }
            // Keep Undo viable for both halves when either one contains protected work.
            if let admin = item.admin, let path = admin.trashed {
                guard let identity = admin.identity,
                    safeToPurge(path, original: admin.original, identity: identity)
                else { continue }
            }
            guard permitted() else { break }
            guard Self.remove(URL(filePath: trashed), identity) else { continue }
            // Still journal the completed move if permission changes between the two removals.
            if let admin = item.admin, let trashed = admin.trashed, let identity = admin.identity, permitted() {
                _ = Self.remove(URL(filePath: trashed), identity)
            }
            guard (try? append(Line(change: Change(id: id, state: .purged, date: now)))) != nil else {
                continue
            }
            purged += 1
            bytes &+= item.entry.promised
        }
        return (purged, bytes)
    }

    // Trash can rename an item, and new files can arrive without changing the folder's inode.
    private func safeToPurge(_ path: String, original: String, identity: Identity) -> Bool {
        let target = URL(filePath: path)
        guard !Task.isCancelled, path.hasPrefix("/"), !path.utf8.contains(0),
            !original.split(separator: "/").contains(where: { TidyPolicy.keeps(String($0)) }),
            !TidyPolicy.keeps(target.lastPathComponent),
            let (fd, _) = try? openTrash(target.deletingLastPathComponent())
        else { return false }
        defer { close(fd) }
        guard Self.matches(fd, target.lastPathComponent, identity, purging: true),
            !SystemKeep.marked(above: path)
        else {
            return false
        }
        if PythonEnvironment.isNamed((original as NSString).lastPathComponent),
            !PythonEnvironment.isStandard(target)
        {
            return false
        }
        let walk = TreeWalk.walk(target, limit: 5_000_000, deadline: Date().addingTimeInterval(30))
        guard walk.complete, !walk.dataless, !walk.kept, !Task.isCancelled,
            let seconds = walk.newestSeconds
        else { return false }
        return identity.covers(seconds, walk.newestNanoseconds)
    }

    /// Permanently removes what one run moved to Trash, so the space comes back now. Each item goes only while it is
    /// still the one MUTX moved and nothing inside changed; anything else stays and can still be put back. Held system items keep their grace period.
    package func empty(run: String, now: Date) -> (items: Int, freed: Int64, left: Int) {
        refresh()
        var count = 0
        var bytes: Int64 = 0
        for id in itemIDs {
            guard !Task.isCancelled else { break }
            guard let item = items[id], item.entry.run == run, item.entry.state == .trashed, !item.held,
                let trashed = item.entry.trashed, let identity = item.identity,
                safeToPurge(trashed, original: item.entry.original, identity: identity)
            else { continue }
            if let admin = item.admin, let path = admin.trashed {
                guard let identity = admin.identity,
                    safeToPurge(path, original: admin.original, identity: identity)
                else { continue }
            }
            guard Self.remove(URL(filePath: trashed), identity) else { continue }
            if let admin = item.admin, let path = admin.trashed, let identity = admin.identity {
                _ = Self.remove(URL(filePath: path), identity)
            }
            guard (try? append(Line(change: Change(id: id, state: .purged, date: now)))) != nil else {
                continue
            }
            count += 1
            bytes &+= item.entry.promised
        }
        let left = itemIDs.count {
            items[$0].map { $0.entry.run == run && $0.entry.state == .trashed } ?? false
        }
        return (count, bytes, left)
    }

    /// Deletes `target` only while it is still the item MUTX moved there.
    private static func remove(_ target: URL, _ identity: Identity) -> Bool {
        guard let (fd, _) = try? openTrash(target.deletingLastPathComponent()) else { return false }
        let same = matches(fd, target.lastPathComponent, identity, purging: true)
        close(fd)
        return same && (try? FileManager.default.removeItem(at: target)) != nil
    }

    /// The common Git directory of the repository a worktree entry belonged to, recorded when MUTX removed it.
    func repository(of id: String) -> String? {
        refresh()
        return items[id]?.admin?.common
    }

    /// Finding ids in `run` that MUTX tried to act on but couldn't. Other skips were refused before acting.
    package func failures(of run: String) -> Set<String> {
        refresh()
        return Set(
            (intents[run] ?? []).filter { outcomes[$0.id]?.failed == true }.map(\.finding))
    }

    /// True when every entry was put back and each is still the same item in its original place, so moving them to
    /// Trash again acts on exactly what the person saw.
    package func redoable(_ ids: [String]) -> Bool {
        refresh()
        return !ids.isEmpty
            && ids.allSatisfy { id in
                guard let item = items[id], item.entry.state == .restored, let identity = item.identity,
                    item.entry.repository == nil, TidyExecutor.manualActions[item.entry.rule] == nil,
                    let spot = Spot(URL(filePath: item.entry.original))
                else { return false }
                return spot.device == identity.device && spot.inode == identity.inode
                    && spot.parentDevice == identity.parentDevice && spot.parentInode == identity.parentInode
            }
    }

    /// A put-back entry with its identity, for redoing the move.
    func restored(_ id: String) -> (entry: TidyEntry, identity: Identity, admin: Admin?)? {
        refresh()
        guard let item = items[id], item.entry.state == .restored, let identity = item.identity else {
            return nil
        }
        return (item.entry, identity, item.admin)
    }

    /// Completes intents left without an outcome by a crash. Call only while holding the tidy lock, so no other
    /// process is between acting and recording. An item still in place was never touched; one found in its
    /// volume's Trash by identity is recorded as trashed, so Undo works; one found where the purge folder takes it
    /// is recorded as deleted; anything else is recorded as failed. Call before emptying the purge folder.
    func reconcile(trash: (URL) -> URL?) -> Int {
        refresh()
        var resolved = 0
        for run in runIDs {
            for intent in intents[run] ?? [] where items[intent.id] == nil && outcomes[intent.id] == nil {
                let line: Line
                if let target = intent.target {
                    let url = URL(filePath: target.path)
                    if target.present {
                        line = Line(
                            outcome: Outcome(
                                id: intent.id, reason: "MUTX stopped before acting on this item.", failed: false
                            ))
                    } else if let purge = intent.purge {
                        line =
                            Self.purging(target, at: purge)
                            ? Line(
                                entry: TidyEntry(
                                    id: intent.id, run: run, rule: intent.rule ?? "", original: target.path,
                                    trashed: nil, bytes: intent.bytes ?? 0, date: Date(), state: .deleted,
                                    restore: intent.restore, freeable: intent.freeable,
                                    worktree: intent.worktree),
                                unattended: intent.unattended)
                            : Line(
                                outcome: Outcome(
                                    id: intent.id,
                                    reason:
                                        "MUTX stopped while deleting this item, and it isn’t in place or in MUTX’s purge folder.",
                                    failed: true))
                    } else if let (found, identity) = Self.find(
                        target, in: trash(url.deletingLastPathComponent()))
                    {
                        var admin: Admin?
                        if let spot = intent.admin, let common = intent.common {
                            let moved =
                                spot.present
                                ? nil
                                : Self.find(
                                    spot, in: trash(URL(filePath: spot.path).deletingLastPathComponent()))
                            admin = Admin(
                                common: common, original: spot.path, trashed: moved?.0.path, identity: moved?.1)
                        }
                        line = Line(
                            entry: TidyEntry(
                                id: intent.id, run: run, rule: intent.rule ?? "", original: target.path,
                                trashed: found.path, bytes: intent.bytes ?? 0, date: Date(), state: .trashed,
                                restore: intent.restore, freeable: intent.freeable, worktree: intent.worktree,
                                repository: intent.repository),
                            identity: identity, unattended: intent.unattended, admin: admin)
                    } else {
                        line = Line(
                            outcome: Outcome(
                                id: intent.id,
                                reason: "MUTX stopped while acting on this item, and it isn’t in Trash.",
                                failed: true))
                    }
                } else {
                    line = Line(
                        outcome: Outcome(
                            id: intent.id,
                            reason: "MUTX stopped while running this, so it may not have finished.",
                            failed: true))
                }
                guard (try? append(line)) != nil else { return resolved }
                resolved += 1
            }
        }
        return resolved
    }

    /// True when the item at `spot` is now at `path` in the purge folder, which only MUTX empties.
    private static func purging(_ spot: Spot, at path: String) -> Bool {
        let url = URL(filePath: path)
        guard let (fd, _) = try? openRoot(url.deletingLastPathComponent()) else { return false }
        defer { close(fd) }
        var info = stat()
        return fstatat(fd, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0
            && Int64(info.st_dev) == spot.device && UInt64(info.st_ino) == spot.inode
    }

    /// The item in `trash` whose device and inode match `spot`, with the identity Undo needs.
    private static func find(_ spot: Spot, in trash: URL?) -> (URL, Identity)? {
        guard let trash, let (fd, bin) = try? openRoot(trash) else { return nil }
        defer { close(fd) }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: trash.path)) ?? []
        for name in names {
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, Int64(info.st_dev) == spot.device,
                UInt64(info.st_ino) == spot.inode
            else { continue }
            return (
                trash.appending(path: name),
                Identity(
                    device: spot.device, inode: spot.inode, parentDevice: spot.parentDevice,
                    parentInode: spot.parentInode, trashDevice: Int64(bin.device),
                    trashInode: UInt64(bin.inode),
                    movedAtNanoseconds: nil
                )
            )
        }
        return nil
    }

    /// Ids of `run`'s entries MUTX moved to the purge folder to delete for good. The purge deletes only entries with
    /// these names, so an item MUTX refused after moving it, or one a crash left unrecorded, is never deleted.
    package func purgeable(run: String) -> Set<String> {
        refresh()
        return Set(
            itemIDs.filter { id in
                items[id].map { $0.entry.run == run && [.deleted, .retained].contains($0.entry.state) } ?? false
            })
    }

    /// Records how emptying `run`'s purge folder went. Entries in `left` are still there, wholly or in part, so their
    /// space isn't back and the next launch tries again; the rest of what was approved is gone.
    package func purged(run: String, left: Set<String>, now: Date = Date()) throws {
        for id in purgeable(run: run) {
            guard let current = items[id]?.entry.state else { continue }
            let state: TidyEntry.State = left.contains(id) ? .retained : .deleted
            if state != current { try append(Line(change: Change(id: id, state: state, date: now))) }
        }
    }

    /// Bytes entries since `since` that haven't been put back promised to free. Items still in Trash give theirs
    /// back when Trash is emptied; deleted items as soon as the purge folder is emptied. Retained items count once
    /// MUTX manages to delete them.
    package func reclaimed(since: Date) -> Int64 {
        refresh()
        return items.values.reduce(0) { total, item in
            item.entry.date >= since ? total &+ item.entry.reclaimed : total
        }
    }

    func begin(_ run: TidyRun) throws {
        var header = run
        header.entries = []
        try append(Line(run: header))
    }

    func intend(_ intent: Intent) throws {
        try append(Line(intent: intent))
    }

    func record(_ entry: TidyEntry, identity: Identity?, unattended: Bool, admin: Admin? = nil) throws {
        try append(Line(entry: entry, identity: identity, unattended: unattended, admin: admin))
    }

    /// Records why an intended action didn't complete.
    func settle(_ id: String, reason: String, failed: Bool) throws {
        try append(Line(outcome: Outcome(id: id, reason: reason, failed: failed)))
    }

    func finish(_ run: TidyRun) throws { try begin(run) }

    /// `folder` must be the open Trash folder the item went to.
    private static func matches(_ folder: Int32, _ name: String, _ identity: Identity, purging: Bool = false)
        -> Bool
    {
        var trash = stat()
        var info = stat()
        guard fstat(folder, &trash) == 0, fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return false
        }
        if purging {
            let modified = info.st_mtimespec
            let changed = info.st_ctimespec
            guard identity.covers(modified.tv_sec, modified.tv_nsec),
                identity.covers(changed.tv_sec, changed.tv_nsec)
            else { return false }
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
        outcomes = [:]
    }

    private func apply(_ line: Line) {
        if let run = line.run {
            if headers[run.id] == nil { runIDs.append(run.id) }
            headers[run.id] = run
        }
        if let entry = line.entry, items[entry.id] == nil {
            items[entry.id] = Item(
                entry: entry, identity: line.identity, unattended: line.unattended == true, admin: line.admin)
            itemIDs.append(entry.id)
        }
        if let change = line.change { items[change.id]?.entry.state = change.state }
        if let intent = line.intent { intents[intent.run, default: []].append(intent) }
        if let outcome = line.outcome, outcomes[outcome.id] == nil { outcomes[outcome.id] = outcome }
    }
}
