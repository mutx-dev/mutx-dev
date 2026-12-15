import CoreServices
import Darwin
import Foundation

/// How the last open of the index went, for diagnostics (`mutx --index`).
package struct DiskIndexStatus: Sendable {
    package var directories = 0
    package var links = 0
    package var bytes: Int64 = 0
    package var created = Date.distantPast
    package var cursor: UInt64 = 0
    /// Size of the saved file, 0 when the index isn't kept.
    package var fileBytes: Int64 = 0
    package var loadSeconds = 0.0
    /// Reading FSEvents history since the saved event id.
    package var historySeconds = 0.0
    /// Applying what it reported.
    package var replaySeconds = 0.0
    package var buildSeconds = 0.0
    package var saveSeconds = 0.0
    /// Why the saved index couldn't be used and the disk was walked from scratch, nil when it was replayed.
    package var rebuilt: String?
    package var applied = DiskIndex.Applied()
}

/// The saved index: a header, then the records, names, links and hours as they are in memory, so loading is one
/// read and a copy per array. Little-endian, like every Mac MUTX runs on.
///
/// Header: magic `MUTXDIDX`, version, the three record strides, the event id it's current to (at a fixed offset,
/// so an open that found nothing changed rewrites only it), creation time, user, Full Disk Access, volume, roots
/// with their identities, the four array lengths and a checksum of everything after the header.
extension DiskIndex {
    static let magic = Array("MUTXDIDX".utf8)
    // Rebuild indexes whose keep flags predate nested personal-file protections.
    static let version: UInt32 = 2
    static let cursorOffset = 24

    // MARK: Saving

    package func save(to file: URL) throws {
        // Loading checks that link and hour ranges follow record order.
        compactIfNeeded()
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let padding = [UInt8](repeating: 0, count: (8 - names.count % 8) % 8)
        var checksum = Checksum()
        records.withUnsafeBytes { checksum.add($0) }
        (names + padding).withUnsafeBytes { checksum.add($0) }
        links.withUnsafeBytes { checksum.add($0) }
        hours.withUnsafeBytes { checksum.add($0) }
        var header = Writer()
        header.bytes += Self.magic
        header.add(Self.version)
        header.add(UInt32(MemoryLayout<Record>.stride))
        header.add(UInt32(MemoryLayout<Link>.stride))
        header.add(UInt32(MemoryLayout<Hour>.stride))
        header.add(cursor)
        header.add(created.timeIntervalSince1970.bitPattern)
        header.add(UInt32(geteuid()))
        header.add(UInt8(scope.fullDiskAccess ? 1 : 0))
        header.add(volume)
        header.add(UInt16(scope.roots.count))
        for (position, root) in scope.roots.enumerated() {
            header.add(root.path)
            header.add(UInt8(root.ownedOnly ? 1 : 0))
            header.add(UInt8(rootKeys[position] == nil ? 0 : 1))
            header.add(Int32(rootKeys[position]?.device ?? 0))
            header.add(UInt64(rootKeys[position]?.inode ?? 0))
        }
        header.add(UInt64(records.count))
        header.add(UInt64(names.count))
        header.add(UInt64(links.count))
        header.add(UInt64(hours.count))
        header.add(checksum.value)
        header.bytes += [UInt8](repeating: 0, count: (8 - header.bytes.count % 8) % 8)

        let temporary = file.deletingLastPathComponent().appending(
            path: ".\(file.lastPathComponent).\(UUID().uuidString)")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var written = true
        func write(_ buffer: UnsafeRawBufferPointer) {
            var offset = 0
            while written && offset < buffer.count {
                let count = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                if count <= 0 { written = false }
                offset += max(count, 0)
            }
        }
        header.bytes.withUnsafeBytes(write)
        records.withUnsafeBytes(write)
        names.withUnsafeBytes(write)
        padding.withUnsafeBytes(write)
        links.withUnsafeBytes(write)
        hours.withUnsafeBytes(write)
        close(fd)
        guard written, rename(temporary.path, file.path) == 0 else {
            unlink(temporary.path)
            throw POSIXError(.EIO)
        }
    }

    /// Records that the saved index is current to `cursor` without rewriting it, when nothing changed since it was
    /// saved.
    static func advance(_ file: URL, to cursor: UInt64) -> Bool {
        let fd = Darwin.open(file.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var value = cursor.littleEndian
        return pwrite(fd, &value, 8, off_t(cursorOffset)) == 8
    }

    // MARK: Loading

    enum LoadFailure: Error {
        case missing
        case invalid(String)
    }

    /// The saved index, or why it can't be used: another version, scope, user or volume, or anything that doesn't
    /// add up, which a damaged file never does.
    static func load(from file: URL, scope: DiskIndexScope) -> Result<DiskIndex, LoadFailure> {
        guard let data = try? Data(contentsOf: file, options: .alwaysMapped) else { return .failure(.missing) }
        return data.withUnsafeBytes { raw -> Result<DiskIndex, LoadFailure> in
            var reader = Reader(raw: raw)
            guard reader.take(8).map(Array.init) == Self.magic, reader.read(UInt32.self) == Self.version else {
                return .failure(.invalid("it was written by another version"))
            }
            guard reader.read(UInt32.self) == UInt32(MemoryLayout<Record>.stride),
                reader.read(UInt32.self) == UInt32(MemoryLayout<Link>.stride),
                reader.read(UInt32.self) == UInt32(MemoryLayout<Hour>.stride),
                let cursor = reader.read(UInt64.self), let created = reader.read(UInt64.self),
                let user = reader.read(UInt32.self), let access = reader.read(UInt8.self),
                let volume = reader.string(), let rootCount = reader.read(UInt16.self)
            else { return .failure(.invalid("its header is damaged")) }
            guard user == geteuid() else { return .failure(.invalid("it belongs to another user")) }
            guard (access == 1) == scope.fullDiskAccess else {
                return .failure(.invalid("Full Disk Access changed"))
            }
            guard Int(rootCount) == scope.roots.count else { return .failure(.invalid("its folders changed")) }
            var keys = [DiskKey?]()
            for root in scope.roots {
                guard let path = reader.string(), let owned = reader.read(UInt8.self),
                    let known = reader.read(UInt8.self), let device = reader.read(Int32.self),
                    let inode = reader.read(UInt64.self)
                else { return .failure(.invalid("its header is damaged")) }
                guard path == root.path, (owned == 1) == root.ownedOnly else {
                    return .failure(.invalid("its folders changed"))
                }
                keys.append(known == 1 ? DiskKey(device: device, inode: inode) : nil)
            }
            guard let recordCount = reader.read(UInt64.self).map(Int.init),
                let nameCount = reader.read(UInt64.self).map(Int.init),
                let linkCount = reader.read(UInt64.self).map(Int.init),
                let hourCount = reader.read(UInt64.self).map(Int.init), let sum = reader.read(UInt64.self)
            else { return .failure(.invalid("its header is damaged")) }
            reader.offset += (8 - reader.offset % 8) % 8
            let padded = nameCount + (8 - nameCount % 8) % 8
            let sizes = [
                recordCount * MemoryLayout<Record>.stride, padded, linkCount * MemoryLayout<Link>.stride,
                hourCount * MemoryLayout<Hour>.stride,
            ]
            guard recordCount < 1 << 31, sizes.allSatisfy({ $0 >= 0 }),
                reader.offset + sizes.reduce(0, +) == raw.count
            else { return .failure(.invalid("it is truncated")) }
            var checksum = Checksum()
            checksum.add(UnsafeRawBufferPointer(rebasing: raw[reader.offset...]))
            guard checksum.value == sum else { return .failure(.invalid("its checksum doesn't match")) }
            let index = DiskIndex(
                scope: scope, volume: volume, cursor: cursor,
                created: Date(timeIntervalSince1970: Double(bitPattern: created)))
            index.rootKeys = keys
            index.records = reader.array(recordCount)
            index.names = reader.array(nameCount)
            reader.offset += padded - nameCount
            index.links = reader.array(linkCount)
            index.hours = reader.array(hourCount)
            guard index.consistent() else { return .failure(.invalid("its records don't add up")) }
            index.findRoots()
            return .success(index)
        }
    }

    /// Depth-first order, ranges inside their parent's, names, links and hours in bounds and in sequence.
    private func consistent() -> Bool {
        var links = 0
        var hours = 0
        for (index, record) in records.enumerated() {
            let end = index + Int(record.size)
            guard record.size >= 1, end <= records.count, !record.has(Flag.removed),
                Int(record.nameStart) + Int(record.nameLength) <= names.count,
                Int(record.linkStart) == links, Int(record.hourStart) == hours
            else { return false }
            if record.parent >= 0 {
                let parent = Int(record.parent)
                guard parent < index, end <= parent + Int(records[parent].size) else { return false }
            }
            links += Int(record.linkCount)
            hours += Int(record.hourCount)
        }
        return links == self.links.count && hours == self.hours.count
    }

    private struct Writer {
        var bytes = [UInt8]()

        mutating func add<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { bytes += $0 }
        }

        mutating func add(_ string: String) {
            let utf8 = Array(string.utf8)
            add(UInt16(clamping: utf8.count))
            bytes += utf8.prefix(Int(UInt16.max))
        }
    }

    private struct Reader {
        let raw: UnsafeRawBufferPointer
        var offset = 0

        mutating func take(_ count: Int) -> UnsafeRawBufferPointer? {
            guard count >= 0, offset + count <= raw.count else { return nil }
            defer { offset += count }
            return UnsafeRawBufferPointer(rebasing: raw[offset..<offset + count])
        }

        mutating func read<T: FixedWidthInteger>(_: T.Type) -> T? {
            take(MemoryLayout<T>.size).map { T(littleEndian: $0.loadUnaligned(as: T.self)) }
        }

        mutating func string() -> String? {
            guard let count = read(UInt16.self), let bytes = take(Int(count)) else { return nil }
            return String(decoding: bytes, as: UTF8.self)
        }

        /// Bounds were checked against the header's lengths before any array is read.
        mutating func array<T>(_ count: Int) -> [T] {
            let size = count * MemoryLayout<T>.stride
            let source = raw.baseAddress! + offset
            offset += size
            return [T](unsafeUninitializedCapacity: count) { buffer, initialized in
                if count > 0 {
                    UnsafeMutableRawPointer(buffer.baseAddress!).copyMemory(from: source, byteCount: size)
                }
                initialized = count
            }
        }
    }

    /// FNV-style hash of 8-byte words. Every array is a whole number of words.
    private struct Checksum {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325

        mutating func add(_ buffer: UnsafeRawBufferPointer) {
            var hash = value
            let words = buffer.count / 8
            for word in 0..<words {
                hash =
                    (hash ^ buffer.loadUnaligned(fromByteOffset: word * 8, as: UInt64.self)) &* 0x100_0000_01b3
                hash ^= hash >> 29
            }
            value = hash
        }
    }

    // MARK: Opening

    /// Loads the saved index in `directory` and applies what FSEvents recorded since it was saved, or walks the
    /// disk from scratch when that isn't possible: another volume or user, lost or unavailable history, a damaged
    /// file, one written before an event id it can't have seen, or one built more than a day ago. Without
    /// `directory` it always walks and keeps nothing. With `rebuild` false it returns nil rather than walk.
    ///
    /// Builders serialize across processes. A survey using the index only as an optimization falls back
    /// to its normal checks immediately if another process is building or replaying it.
    static func openBlocking(
        _ scope: DiskIndexScope, in directory: URL?, rebuild: Bool, now: Date = Date(),
        timeout: TimeInterval = 20,
        stopped: @escaping @Sendable () -> Bool = { false }
    ) throws -> (DiskIndex, DiskIndexStatus)? {
        var directory = directory.map { Self.directory(default: $0) }
        var status = DiskIndexStatus()
        var lock: Int32 = -1
        if let folder = directory {
            try? FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            lock = Darwin.open(
                folder.appending(path: "disk-index-\(scope.key).lock").path, O_RDWR | O_CREAT | O_CLOEXEC,
                0o600)
            if lock < 0 || flock(lock, rebuild ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
                if lock >= 0 { close(lock); lock = -1 }
                guard rebuild else { return nil }
                // A requested build can still run in memory without touching the shared file.
                directory = nil
            }
        }
        defer {
            if lock >= 0 {
                flock(lock, LOCK_UN)
                close(lock)
            }
        }
        var info = stat()
        let volume = scope.roots.first.flatMap {
            lstat($0.path, &info) == 0 ? DiskChanges.volume(info.st_dev) : nil
        }
        let start = FSEventsGetCurrentEventId()
        let file = directory?.appending(path: fileName(for: scope))
        var index: DiskIndex?
        var reason = directory == nil ? "it isn't kept" : nil
        if let file {
            let clock = Date()
            switch load(from: file, scope: scope) {
            case .failure(.missing):
                reason = "there was none"
            case .failure(.invalid(let why)):
                reason = why
            case .success(let saved):
                status.loadSeconds = Date().timeIntervalSince(clock)
                if saved.volume != volume || volume == nil {
                    reason = "it describes another volume"
                } else if saved.cursor > start {
                    reason = "it is ahead of FSEvents"
                } else if saved.created > now || now.timeIntervalSince(saved.created) >= lifetime {
                    reason = "it is more than a day old"
                } else {
                    let replay = Date()
                    let marker = file.deletingLastPathComponent().appending(
                        path: "disk-index.marker", directoryHint: .isDirectory)
                    if let changes = DiskChanges.since(
                        saved.cursor, after: start, marker: marker, timeout: timeout)
                    {
                        status.historySeconds = Date().timeIntervalSince(replay)
                        let applying = Date()
                        let applied = try saved.apply(changes, stopped: stopped)
                        status.applied = applied
                        status.replaySeconds = Date().timeIntervalSince(applying)
                        if let why = applied.rebuild {
                            reason = why
                        } else {
                            saved.cursor = start
                            index = saved
                            let saving = Date()
                            if applied.changed {
                                // Rewriting tens of megabytes after every replay costs more than replaying the same
                                // few folders again, so a small replay saves only once the file is minutes old.
                                let work = applied.reread + applied.rescanned + applied.walked
                                if work >= Self.saveAfterFolders
                                    || Self.age(of: file, now: now) >= Self.saveAfterSeconds
                                {
                                    try? saved.save(to: file)
                                }
                            } else if !advance(file, to: start) {
                                try? saved.save(to: file)
                            }
                            status.saveSeconds = Date().timeIntervalSince(saving)
                        }
                    } else {
                        reason = "FSEvents history couldn't be read"
                    }
                }
            }
        }
        if index == nil {
            guard rebuild else { return nil }
            let clock = Date()
            let built = try build(scope, volume: volume ?? "", cursor: start, created: now, stopped: stopped)
            status.buildSeconds = Date().timeIntervalSince(clock)
            if let file, volume != nil {
                let saving = Date()
                try? built.save(to: file)
                status.saveSeconds = Date().timeIntervalSince(saving)
                sweep(keeping: file, now: now)
            }
            status.rebuilt = reason
            index = built
        }
        guard let index else { return nil }
        status.directories = index.records.count
        status.links = index.activeLinkCount
        status.created = index.created
        status.cursor = index.cursor
        if let file, let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            status.fileBytes = Int64(size)
        }
        return (index, status)
    }

    static let saveAfterFolders = 2_000
    static let saveAfterSeconds: TimeInterval = 300

    /// Seconds since `file` was last written, infinite when it can't be read.
    static func age(of file: URL, now: Date) -> TimeInterval {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { return .infinity }
        return now.timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec)
    }

    /// Removes saved indexes of other scopes that nothing read or wrote for a week: what an older build or a scope
    /// that no longer applies left behind. The file without a key is what builds before keyed files wrote. Locks
    /// stay: one may be held, and they are empty.
    static func sweep(keeping file: URL, now: Date) {
        let directory = file.deletingLastPathComponent()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names
        where name.hasPrefix("disk-index") && name.hasSuffix(".bin") && name != file.lastPathComponent {
            var info = stat()
            let path = directory.appending(path: name).path
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                now.timeIntervalSince1970 - Double(max(info.st_atimespec.tv_sec, info.st_mtimespec.tv_sec))
                    > 7 * 86_400
            else { continue }
            unlink(path)
        }
    }

    /// `openBlocking` on a thread of its own, cancelled with the calling task. Someone waiting (the CLI, the app's
    /// scan) gets a user-initiated thread, which builds about 15% faster than utility on a busy Mac; a background
    /// rebuild nobody waits for (a utility or background task) stays at utility.
    package static func open(_ scope: DiskIndexScope, in directory: URL?, rebuild: Bool = true) async throws
        -> (DiskIndex, DiskIndexStatus)?
    {
        if let resident, resident.scope == scope { return (resident, resident.status) }
        let stop = StopFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let thread = Thread {
                    continuation.resume(
                        with: Result {
                            try openBlocking(scope, in: directory, rebuild: rebuild, stopped: { stop.isSet })
                        })
                }
                thread.qualityOfService = Task.currentPriority >= .medium ? .userInitiated : .utility
                thread.start()
            }
        } onCancel: {
            stop.set()
        }
    }
}

extension DiskIndex {
    /// Where the saved index and the resident indexer's shared map live: the support folder, or
    /// `MUTX_INDEX_DIRECTORY` when set, so a measurement can run against its own copy.
    package static func directory(default fallback: URL) -> URL {
        if let path = ProcessInfo.processInfo.environment["MUTX_INDEX_DIRECTORY"], path.hasPrefix("/") {
            return URL(filePath: path, directoryHint: .isDirectory)
        }
        return fallback
    }

    /// The numbers `open` reports for an index already in memory.
    var status: DiskIndexStatus {
        var status = DiskIndexStatus()
        status.directories = records.count
        status.links = activeLinkCount
        status.created = created
        status.cursor = cursor
        return status
    }
}

/// Set once, from any thread.
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
