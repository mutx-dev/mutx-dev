import CryptoKit
import Darwin
import Foundation

struct UsageFileID: Hashable {
    let device: UInt64
    let inode: UInt64
}

/// What `stat` says about a log. Any difference means the log may have changed.
struct UsageVersion: Equatable {
    let id: UsageFileID
    let size: Int64
    let modified: Int64
    let nanoseconds: Int64

    init(id: UsageFileID, size: Int64, modified: Int64, nanoseconds: Int64) {
        self.id = id
        self.size = size
        self.modified = modified
        self.nanoseconds = nanoseconds
    }

    init(_ info: stat) {
        id = UsageFileID(device: UInt64(bitPattern: Int64(info.st_dev)), inode: UInt64(info.st_ino))
        size = Int64(info.st_size)
        modified = Int64(info.st_mtimespec.tv_sec)
        nanoseconds = Int64(info.st_mtimespec.tv_nsec)
    }

    var date: Date { Date(timeIntervalSince1970: Double(modified) + Double(nanoseconds) / 1e9) }
}

/// Where a log was read up to: the end of its last complete line, and a hash of the 4 KB before it.
/// A log that still matches is read from there. One that was replaced or rewritten is read again.
struct UsageCursor: Equatable {
    var offset: Int64 = 0
    var guardHash = Data()
}

/// Everything MUTX keeps about one log. No text from the log is kept.
struct UsageFile {
    var version: UsageVersion
    var cursor = UsageCursor()
    /// False while a copied fork's history is unsettled. The log is then read from the start next time.
    var resumable = true
    var log: UsageLog
    var ledger = UsageLedger()
    var provider: AgentProvider { log.provider }
}

/// A log found by the walk, located by the names from the pinned home folder.
struct UsageListing {
    let path: [String]
    let provider: AgentProvider
    let version: UsageVersion
}

/// Walk only the three local transcript roots, pinning each directory before opening its children.
struct UsageWalk {
    var listings = [UsageListing]()
    /// Codex logs last written before the window, read only if a fork in the window needs its parent's counters.
    var stale = [UsageListing]()
    var skipped = 0
    let since: Date

    static let directoryFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
    static let fileFlags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK

    init(home: URL, since: Date) throws {
        self.since = since
        guard home.isFileURL, !home.path.utf8.contains(0) else {
            skipped += 1
            return
        }
        let fd = Darwin.open(home.path, Self.directoryFlags)
        guard fd >= 0 else {
            skipped += 1
            return
        }
        defer { close(fd) }
        var seen = Set<UsageFileID>()
        for provider in AgentProvider.allCases {
            let folder = openat(fd, "." + provider.rawValue, Self.directoryFlags)
            guard folder >= 0 else {
                if errno != ENOENT { skipped += 1 }
                continue
            }
            defer { close(folder) }
            let roots = provider == .codex ? ["sessions", "archived_sessions"] : ["projects"]
            for name in roots {
                let root = openat(folder, name, Self.directoryFlags)
                guard root >= 0 else {
                    if errno != ENOENT { skipped += 1 }
                    continue
                }
                try visit(root, provider: provider, path: ["." + provider.rawValue, name], seen: &seen)
            }
        }
        // Newest first, so a first scan can show recent usage while older logs are still being read.
        listings.sort { $0.version.date > $1.version.date }
        stale.sort { $0.version.date > $1.version.date }
    }

    private mutating func visit(
        _ fd: Int32, provider: AgentProvider, path: [String], seen: inout Set<UsageFileID>
    ) throws {
        let depth = path.count - 2
        guard depth <= 64, let folder = fdopendir(fd) else {
            close(fd)
            skipped += 1
            return
        }
        defer { closedir(folder) }
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(folder) else {
                if errno != 0 { skipped += 1 }
                return
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }
            guard let name else {
                skipped += 1
                continue
            }
            guard name != ".", name != ".." else { continue }
            if entry.pointee.d_type == DT_REG && !name.hasSuffix(".jsonl") { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                skipped += 1
                continue
            }
            switch Int(info.st_mode) & Int(S_IFMT) {
            case Int(S_IFDIR):
                let child = openat(fd, name, Self.directoryFlags)
                guard child >= 0 else {
                    skipped += 1
                    continue
                }
                try visit(child, provider: provider, path: path + [name], seen: &seen)
            case Int(S_IFREG) where name.hasSuffix(".jsonl"):
                let version = UsageVersion(info)
                guard seen.insert(version.id).inserted else { continue }
                let listing = UsageListing(path: path + [name], provider: provider, version: version)
                // Every event in a log precedes its last write, so nothing in it can fall inside the window.
                if version.date < since {
                    if provider == .codex { stale.append(listing) }
                } else {
                    listings.append(listing)
                }
            case Int(S_IFLNK):
                skipped += 1
            default:
                break
            }
        }
    }

    /// Opens a listed log by its names, refusing links at every step.
    static func open(_ path: [String], from home: URL) -> Int32? {
        guard home.isFileURL, !home.path.utf8.contains(0) else { return nil }
        var fd = Darwin.open(home.path, directoryFlags)
        guard fd >= 0 else { return nil }
        for (offset, name) in path.enumerated() {
            let last = offset == path.count - 1
            let next = openat(fd, name, last ? fileFlags : directoryFlags)
            close(fd)
            guard next >= 0 else { return nil }
            fd = next
        }
        return fd
    }
}

extension UsageLog {
    /// Reads complete lines from `cursor` up to the length observed on open, so an actively appended log
    /// cannot prolong a refresh. An unterminated last line stays outside the cursor and is read next time.
    /// Returns nil if the log can't be read; the caller then counts it as skipped.
    mutating func read(_ fd: Int32, from start: Int64, size: Int64) throws -> UsageCursor? {
        let chunk = UnsafeMutableRawBufferPointer.allocate(byteCount: 256 * 1024, alignment: 16)
        defer { chunk.deallocate() }
        let decoder = JSONDecoder()
        let limit = 4 * 1024 * 1024
        var offset = start
        var committed = start
        var fragment = Data()
        var discarding = false
        while offset < size {
            try Task.checkCancellation()
            let count = pread(fd, chunk.baseAddress, min(chunk.count, Int(size - offset)), off_t(offset))
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return nil }
            let base = offset
            offset += Int64(count)
            var cursor = chunk.baseAddress!
            let end = cursor + count
            while cursor < end {
                guard let newline = memchr(cursor, 10, end - cursor) else {
                    // Keep the partial line for the next chunk; it is decoded once its newline arrives.
                    let length = end - cursor
                    if !discarding {
                        if fragment.count + length > limit {
                            skipped += 1
                            discarding = true
                            fragment.removeAll(keepingCapacity: true)
                        } else if !(fragment.isEmpty && ignored(cursor, length: length)) {
                            fragment.append(cursor.assumingMemoryBound(to: UInt8.self), count: length)
                        } else {
                            discarding = true
                        }
                    }
                    cursor = end
                    continue
                }
                let length = newline - cursor
                if discarding || (fragment.isEmpty && ignored(cursor, length: length)) {
                    discarding = false
                } else if fragment.count + length > limit {
                    skipped += 1
                    fragment.removeAll(keepingCapacity: true)
                } else if fragment.isEmpty {
                    if length > 0 {
                        decode(Data(bytesNoCopy: cursor, count: length, deallocator: .none), with: decoder)
                    }
                } else {
                    fragment.append(cursor.assumingMemoryBound(to: UInt8.self), count: length)
                    decode(fragment, with: decoder)
                    fragment.removeAll(keepingCapacity: true)
                }
                cursor = UnsafeMutableRawPointer(mutating: newline) + 1
                committed = base + Int64(UnsafeRawPointer(cursor) - UnsafeRawPointer(chunk.baseAddress!))
            }
        }
        guard let hash = Self.guardHash(fd, before: committed) else { return nil }
        return UsageCursor(offset: committed, guardHash: hash)
    }

    static func guardHash(_ fd: Int32, before offset: Int64) -> Data? {
        let length = Int(min(offset, 4096))
        guard length > 0 else { return Data() }
        var bytes = [UInt8](repeating: 0, count: length)
        var done = 0
        while done < length {
            let count = bytes.withUnsafeMutableBytes {
                pread(fd, $0.baseAddress! + done, length - done, off_t(offset) - off_t(length - done))
            }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return nil }
            done += count
        }
        return Data(SHA256.hash(data: bytes))
    }

    /// The common non-metered rows can contain megabytes of tool output or inline attachments.
    /// Only match a top-level field. Nested objects in an assistant event can have their own type.
    /// True when the line's opening shows a record this log never uses, so it is skipped without being searched or
    /// kept: Claude prompts, and every Codex record but session metadata, turn context, token counts and thread
    /// settings. Codex's compacted history and tool output can run to megabytes a line. A line whose opening
    /// doesn't name its type plainly is read as before.
    private func ignored(_ line: UnsafeRawPointer, length: Int) -> Bool {
        guard let type = Self.topLevel(#""type":""#, in: line, length: length) else { return false }
        switch provider {
        case .claude:
            return type.elementsEqual("user".utf8)
        case .codex:
            if type.elementsEqual("session_meta".utf8) || type.elementsEqual("turn_context".utf8) {
                return false
            }
            guard type.elementsEqual("event_msg".utf8) else { return true }
            guard let event = Self.topLevel(#""payload":{"type":""#, in: line, length: length) else {
                return false
            }
            return
                !(event.elementsEqual("token_count".utf8)
                || event.elementsEqual("thread_settings_applied".utf8))
        }
    }

    /// The string value after `key` in the first 256 bytes of a JSON line, when no object opens before the key, so
    /// it belongs to the top level. Nil when it isn't there, or its value isn't a plain string in those bytes.
    private static func topLevel(_ key: StaticString, in line: UnsafeRawPointer, length: Int)
        -> UnsafeRawBufferPointer?
    {
        let window = min(length, 256)
        guard window > key.utf8CodeUnitCount, line.load(as: UInt8.self) == 123,
            let match = memmem(line, window, key.utf8Start, key.utf8CodeUnitCount),
            memchr(line + 1, 123, UnsafeRawPointer(match) - line - 1) == nil
        else { return nil }
        let start = UnsafeRawPointer(match) + key.utf8CodeUnitCount
        let rest = line + window - start
        guard rest > 0, let quote = memchr(start, 34, rest) else { return nil }
        let value = UnsafeRawBufferPointer(start: start, count: UnsafeRawPointer(quote) - start)
        guard !value.contains(92) else { return nil }
        return value
    }
}
