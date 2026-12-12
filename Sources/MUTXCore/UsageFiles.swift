import Darwin
import Foundation

/// Walk only the three local transcript roots, pinning each directory before opening its children.
struct UsageFiles {
    struct Version: Hashable {
        let provider: AgentProvider
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modified: Int
        let nanoseconds: Int
        let changed: Int
        let changeNanoseconds: Int

        init(_ provider: AgentProvider, _ info: stat) {
            self.provider = provider
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modified = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec
            changeNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    typealias Cache = [Version: UsageLog]
    let previous: Cache
    let now: Date
    var files = Cache()
    var skipped = 0
    /// Codex logs last written before the window, read only if a fork in the window needs its parent's counters.
    private var stale: [(path: [String], version: Version)] = []

    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW

    mutating func read(home: URL, since: Date) throws {
        guard home.isFileURL, !home.path.utf8.contains(0) else {
            skipped += 1
            return
        }
        let fd = open(home.path, Self.directoryFlags)
        guard fd >= 0 else {
            skipped += 1
            return
        }
        defer { close(fd) }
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
                try visit(root, provider: provider, since: since, path: ["." + provider.rawValue, name])
            }
        }
        try readParents(home: fd, since: since)
    }

    /// Newest first, until every fork in the window has its parent or no stale log is left.
    private mutating func readParents(home: Int32, since: Date) throws {
        var sessions = Set(files.values.lazy.filter { $0.provider == .codex }.map(\.session))
        var wanted = Set(files.values.compactMap { $0.fork?.parent }).subtracting(sessions)
        stale.sort {
            ($0.version.modified, $0.version.nanoseconds) > ($1.version.modified, $1.version.nanoseconds)
        }
        for entry in stale where !wanted.isEmpty {
            guard let file = Self.reopen(entry.path, from: home) else {
                skipped += 1
                continue
            }
            defer { close(file) }
            guard
                let log = try load(
                    file, name: entry.path.last!, provider: .codex, since: since, listed: entry.version)
            else { continue }
            sessions.insert(log.session)
            wanted.remove(log.session)
            if let parent = log.fork?.parent, !sessions.contains(parent) { wanted.insert(parent) }
        }
    }

    private static func reopen(_ path: [String], from home: Int32) -> Int32? {
        var fd = dup(home)
        for (offset, name) in path.enumerated() {
            let last = offset == path.count - 1
            let next = openat(fd, name, last ? O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK : directoryFlags)
            close(fd)
            guard next >= 0 else { return nil }
            fd = next
        }
        return fd
    }

    private mutating func visit(_ fd: Int32, provider: AgentProvider, since: Date, path: [String]) throws {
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
                try visit(child, provider: provider, since: since, path: path + [name])
            case Int(S_IFREG) where name.hasSuffix(".jsonl"):
                let listed = Version(provider, info)
                if files[listed] != nil { continue }
                if let cached = previous[listed], cached.since <= since, cached.limits.covers(now) {
                    files[listed] = cached
                    continue
                }
                // Every event in a log precedes its last write, so nothing in it can fall inside the window.
                if modifiedDate(info) < since {
                    if provider == .codex { stale.append((path + [name], listed)) }
                    continue
                }
                let file = openat(fd, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                guard file >= 0 else {
                    skipped += 1
                    continue
                }
                defer { close(file) }
                _ = try load(file, name: name, provider: provider, since: since, listed: nil)
            case Int(S_IFLNK):
                skipped += 1
            default:
                break
            }
        }
    }

    /// Reads an opened log, which must still be the listed file when `listed` is given.
    private mutating func load(
        _ file: Int32, name: String, provider: AgentProvider, since: Date, listed: Version?
    ) throws -> UsageLog? {
        var info = stat()
        guard fstat(file, &info) == 0, Int(info.st_mode) & Int(S_IFMT) == Int(S_IFREG),
            listed.map({ $0.device == info.st_dev && $0.inode == info.st_ino }) != false
        else {
            skipped += 1
            return nil
        }
        // An active transcript may have grown between listing and opening.
        let version = Version(provider, info)
        var log = UsageLog(provider: provider, name: name, since: since, now: now)
        guard try log.read(file, size: version.size) else {
            skipped += 1
            return nil
        }
        files[version] = log
        return log
    }
}

private extension UsageLog {
    /// Read at most the length observed on open. An actively appended log cannot prolong a refresh.
    mutating func read(_ fd: Int32, size: off_t) throws -> Bool {
        let chunk = UnsafeMutableRawBufferPointer.allocate(byteCount: 256 * 1024, alignment: 16)
        defer { chunk.deallocate() }
        let decoder = JSONDecoder()
        let limit = 4 * 1024 * 1024
        var offset: off_t = 0
        var fragment = Data()
        var discarding = false
        let ignore: StaticString = provider == .codex ? #""type":"response_item""# : #""type":"user""#
        while offset < size {
            try Task.checkCancellation()
            let count = pread(fd, chunk.baseAddress, min(chunk.count, Int(size - offset)), offset)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return false }
            offset += off_t(count)
            var cursor = chunk.baseAddress!
            let end = cursor + count
            while cursor < end {
                let newline = memchr(cursor, 10, end - cursor)
                let length = (newline ?? end) - cursor
                let finished = newline != nil || offset == size
                if discarding || (fragment.isEmpty && Self.isPrompt(cursor, length: length, marker: ignore)) {
                    discarding = !finished
                } else if fragment.count + length > limit {
                    skipped += 1
                    discarding = !finished
                    fragment.removeAll(keepingCapacity: true)
                } else if finished && fragment.isEmpty {
                    if length > 0 {
                        decode(Data(bytesNoCopy: cursor, count: length, deallocator: .none), with: decoder)
                    }
                } else {
                    fragment.append(cursor.assumingMemoryBound(to: UInt8.self), count: length)
                    if finished {
                        decode(fragment, with: decoder)
                        fragment.removeAll(keepingCapacity: true)
                    }
                }
                cursor += length + 1
            }
        }
        return true
    }

    /// The common non-metered rows can contain megabytes of tool output or inline attachments.
    /// Only match a top-level field. Nested objects in an assistant event can have their own type.
    private static func isPrompt(_ line: UnsafeRawPointer, length: Int, marker: StaticString) -> Bool {
        guard length > marker.utf8CodeUnitCount, line.load(as: UInt8.self) == 123,
            let match = memmem(line, min(length, 256), marker.utf8Start, marker.utf8CodeUnitCount)
        else { return false }
        return memchr(line + 1, 123, UnsafeRawPointer(match) - line - 1) == nil
    }
}
