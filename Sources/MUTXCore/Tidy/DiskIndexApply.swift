import Darwin
import Foundation

extension DiskIndex {
    /// What `apply` did.
    package struct Applied: Sendable {
        /// Why only a cold walk can bring the index up to date. The index is unchanged when this is set.
        package var rebuild: String?
        /// Folders whose direct entries were read again.
        package var reread = 0
        /// Subtrees walked again because FSEvents couldn't say what changed in them.
        package var rescanned = 0
        /// New folders and subtrees walked.
        package var walked = 0
        /// Records were added or removed, so they moved: positions from before the apply mean nothing now.
        package var structural = false
        /// Folders whose direct numbers were replaced in place. Their positions hold when `structural` is false.
        package var touched = Set<Int32>()
        package var changed: Bool { reread + rescanned + walked > 0 }
    }

    /// Brings the index up to date with changes FSEvents reported, whether replayed from history or delivered live.
    /// A folder whose direct contents changed is read again, and its aggregates follow from the new numbers; a
    /// subfolder that appeared is walked, one that went away is dropped with everything below it. A folder FSEvents
    /// could only say something below changed in is walked again whole, and so is a root FSEvents names. Lost
    /// history, rescans of most of the index or a root that was replaced return a reason to rebuild instead.
    ///
    /// Must not run concurrently with reads of the index.
    package func apply(_ changes: DiskChanges.Found, stopped: @escaping @Sendable () -> Bool = { false }) throws
        -> Applied
    {
        var result = Applied()
        // Dropped events come with rescans of what they concern, applied below.
        if changes.everything && !changes.droppedOnly {
            result.rebuild = "FSEvents lost events"
            return result
        }
        for (position, root) in scope.roots.enumerated() {
            var info = stat()
            let key = lstat(root.path, &info) == 0 ? DiskKey(info) : nil
            if key != rootKeys[position] {
                result.rebuild = "\(root.path) was replaced"
                return result
            }
        }
        var rereads = Set<Int32>()
        var rescans = Set<Int32>()
        func target(_ place: Place, scan: Bool) {
            let found: Int32
            let exact: Bool
            switch place {
            case .outside: return
            case .exact(let index): (found, exact) = (index, true)
            case .within(let index): (found, exact) = (index, false)
            }
            let record = records[Int(found)]
            // Folders the index never opens stay that way until a rebuild.
            if record.has(Flag.skipped | Flag.unwalked | Flag.deep) { return }
            if record.has(Flag.failedEntry | Flag.dataless) {
                if record.parent >= 0 { rereads.insert(record.parent) }
            } else if scan && exact {
                rescans.insert(found)
            } else {
                rereads.insert(found)
            }
        }
        for path in changes.reportedScans {
            // A rescan of a root, or of a folder holding roots, as FSEvents asks after dropping events, walks those
            // roots again: each is recorded on its own, so the rest of the index stays.
            let above = path == "/" ? "/" : path + "/"
            let covered = scope.roots.indices.filter {
                scope.roots[$0].path == path || scope.roots[$0].path.hasPrefix(above)
            }
            for position in covered {
                guard let record = rootRecords[position] else {
                    result.rebuild = "FSEvents asked for a rescan of \(path)"
                    return result
                }
                rescans.insert(record)
            }
            if !scope.roots.indices.contains(where: { scope.roots[$0].path == path }) {
                target(locate(path), scan: true)
            }
        }
        for path in changes.reportedFolders { target(locate(path), scan: false) }
        guard !rereads.isEmpty || !rescans.isEmpty else { return result }

        func inside(_ index: Int32, _ set: Set<Int32>, orSelf: Bool) -> Bool {
            var current = orSelf ? index : records[Int(index)].parent
            while current >= 0 {
                if set.contains(current) { return true }
                current = records[Int(current)].parent
            }
            return false
        }
        rescans = rescans.filter { !inside($0, rescans, orSelf: false) }
        rereads = rereads.filter { !inside($0, rescans, orSelf: true) }
        // Dropped events often name every root at once. Walking most of the index again is a walk of the whole disk
        // that a fresh build does for less, and callers space rebuilds out: the resident's apply cost several times
        // a cold build when it rescanned every root.
        if rescans.reduce(0, { $0 + Int(records[Int($1)].size) }) * 2 > records.count {
            result.rebuild = "FSEvents dropped events across most of the disk"
            return result
        }

        // Cloud-only files and folders must never download while they are listed.
        let previous = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        setiopolicy_np(
            IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer {
            if previous >= 0 {
                setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, previous)
            }
        }
        let recordsBefore = records.count
        let removalsBefore = removalCount
        let roots = indexRoots()
        let keys = Set(rootKeys.compactMap { $0 })
        let lister = IndexLister(scope: scope, rootKeys: keys)
        var units = [IndexWalk.Unit]()
        var parts = [IndexPart]()
        // Parents first, so a folder read again sees its subfolders as they are now.
        var queue = rereads.map { (depth($0), $0) }.sorted { $0 < $1 }.map(\.1)
        var done = Set<Int32>()
        var next = 0
        while next < queue.count {
            let folder = queue[next]
            next += 1
            guard !records[Int(folder)].has(Flag.removed), done.insert(folder).inserted else { continue }
            if stopped() { throw CancellationError() }
            switch try reread(
                folder, roots: roots, lister: lister, units: &units, parts: &parts, stopped: stopped)
            {
            case .read:
                result.reread += 1
                result.touched.insert(folder)
            case .unchanged:
                break
            case .gone:
                // Its parent's listing says what is there now.
                let parent = records[Int(folder)].parent
                guard parent >= 0 else {
                    result.rebuild = "\(path(folder)) can no longer be read"
                    return result
                }
                remove(folder)
                queue.append(parent)
            }
        }
        for folder in rescans where !records[Int(folder)].has(Flag.removed) {
            guard let root = root(of: folder) else { continue }
            var unit = IndexWalk.Unit(
                root: root, fd: -1, path: path(folder), name: name(folder), depth: depth(folder),
                parent: .global(records[Int(folder)].parent), expected: nil)
            unit.owned = records[Int(folder)].has(Flag.owned)
            units.append(unit)
            remove(folder)
            result.rescanned += 1
        }
        // The entries of folders read again are replaced by the ones merging appends.
        let replaced = result.touched.reduce(0) { total, folder in
            total + Int(records[Int(folder)].linkCount + records[Int(folder)].hourCount)
        }
        merge(parts)
        if !units.isEmpty {
            let walk = IndexWalk(scope: scope, roots: roots, rootKeys: keys, stopped: stopped)
            merge(try walk.run(units))
        }
        result.walked = units.count - result.rescanned
        result.structural = records.count != recordsBefore || removalCount != removalsBefore
        // Compaction rewrites every array, so a change that only replaced folders' numbers leaves it for later:
        // an open file growing in one folder shouldn't cost a pass over half a million records.
        if result.structural {
            compact()
        } else {
            discard(replaced)
        }
        return result
    }

    private enum Reread {
        case read, unchanged, gone
    }

    /// Lists `folder` again into a part that replaces its direct numbers, keeps subfolders that are still the same
    /// folder, drops the rest and queues new ones to walk.
    private func reread(
        _ folder: Int32, roots: [IndexRoot], lister: IndexLister, units: inout [IndexWalk.Unit],
        parts: inout [IndexPart], stopped: () -> Bool
    ) throws -> Reread {
        let record = records[Int(folder)]
        guard let rootPosition = root(of: folder) else { return .unchanged }
        let root = roots[rootPosition]
        let path = path(folder)
        let depth = depth(folder)
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_dev == root.device,
            info.st_flags & UInt32(SF_DATALESS) == 0, record.inode == 0 || info.st_ino == record.inode
        else { return .gone }
        let fd: Int32
        if depth == 0 {
            guard
                let opened = try? openRoot(
                    URL(filePath: path, directoryHint: .isDirectory), anyOwner: !root.ownedOnly
                ).0
            else {
                return .gone
            }
            fd = opened
        } else {
            // Guarded like the walk: a folder macOS holds behind a permission request would stop the replay.
            let (descriptor, code) = IndexWalk.open(
                path, depth: depth, flags: O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            fd = descriptor
            guard fd >= 0 else {
                // Held, or still unreadable for the same reason: nothing to change.
                return code == EAGAIN || (record.has(Flag.unreadable) && Int32(record.error) == code)
                    ? .unchanged : .gone
            }
        }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_ino == info.st_ino else { return .gone }
        let owner = geteuid()
        if depth > 0 && root.ownedOnly && opened.st_uid != owner { return .gone }
        let part = IndexPart()
        part.base = folder
        let local = part.add(
            name: "", parent: .global(record.parent), inode: opened.st_ino,
            flags: opened.st_uid == owner ? Flag.owned : 0)
        let pending = try lister.list(
            fd, path: path, depth: depth, root: root, into: part, record: local,
            as: IndexRef(part: Int32(parts.count), index: 0), stop: stopped)
        parts.append(part)
        var wanted: [String: stat] = [:]
        for (name, info) in pending { wanted[name] = info }
        if record.size > 1 {
            for child in children(folder) where !records[Int(child)].has(Flag.removed) {
                let kept = records[Int(child)]
                let name = name(child)
                if !kept.has(Flag.unopened | Flag.unreadable), let info = wanted[name],
                    info.st_ino == kept.inode
                {
                    wanted[name] = nil
                    // The owner comes from the parent's listing.
                    if info.st_uid == owner {
                        records[Int(child)].flags |= Flag.owned
                    } else {
                        records[Int(child)].flags &= ~Flag.owned
                    }
                } else {
                    remove(child)
                }
            }
        }
        for (name, info) in wanted {
            var unit = IndexWalk.Unit(
                root: rootPosition, fd: -1, path: path + "/" + name, name: name, depth: depth + 1,
                parent: .global(folder), expected: DiskKey(info))
            unit.owned = info.st_uid == owner
            units.append(unit)
        }
        return .read
    }
}
