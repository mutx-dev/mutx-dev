import Darwin
import Foundation

/// Where the extension leaves its records: `<root>/<uid>/<yyyy-MM-dd>.jsonl`, one record per line, days in UTC.
///
/// Each user reads only their own processes' records. The user folders stay root's and only list to root, so a user
/// can't plant a link the extension would write through; each day file is handed to its user, readable only by them.
package struct EndpointSpool: Sendable {
    package static let live = EndpointSpool(root: "/Library/Application Support/MUTX/Endpoint")
    package let root: String
    /// Days of records kept.
    package let days: Int

    package init(root: String, days: Int = 14) {
        self.root = root
        self.days = days
    }

    /// Appends `record` to its user's file for the day it ends.
    package func write(_ record: EndpointRecord) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let line = try encoder.encode(record) + [UInt8(ascii: "\n")]
        let folder = root + "/" + String(record.uid)
        for (path, mode) in [(root, mode_t(0o755)), (folder, mode_t(0o711))] {
            if mkdir(path, mode) != 0 && errno != EEXIST { throw SystemRefusal("Can’t create \(path).") }
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else {
                throw SystemRefusal("\(path) isn’t the extension’s own folder.")
            }
        }
        let file = folder + "/" + Self.day(record.end) + ".jsonl"
        let fd = open(file, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SystemRefusal("Can’t open \(file).") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_nlink == 1 else { throw SystemRefusal("\(file) has other names.") }
        if geteuid() == 0 && info.st_uid != record.uid { fchown(fd, record.uid, gid_t(bitPattern: -1)) }
        guard line.withUnsafeBytes({ Darwin.write(fd, $0.baseAddress, $0.count) }) == line.count else {
            throw SystemRefusal("Can’t write \(file).")
        }
    }

    /// Removes day files older than `days`.
    package func prune(now: Date) {
        let keep = Set((0..<days).map { Self.day(now.addingTimeInterval(-Double($0) * 86400)) })
        let manager = FileManager.default
        for user in (try? manager.contentsOfDirectory(atPath: root)) ?? [] where UInt32(user) != nil {
            let folder = root + "/" + user
            for name in (try? manager.contentsOfDirectory(atPath: folder)) ?? []
            where name.hasSuffix(".jsonl") && !keep.contains(String(name.dropLast(6))) {
                unlink(folder + "/" + name)
            }
        }
    }

    /// The records of `uid` that ended after `since`, oldest first. Unreadable lines are skipped.
    package func records(of uid: UInt32, since: Date, now: Date = Date()) -> [EndpointRecord] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        var names: [String] = []
        // Files older than the retention are gone, so a far-back `since` doesn't walk every day since then.
        var day = max(since, now.addingTimeInterval(-Double(days + 1) * 86400))
        while day <= now.addingTimeInterval(86400) {
            let name = Self.day(day)
            if names.last != name { names.append(name) }
            day.addTimeInterval(86400)
        }
        return names.flatMap { name -> [EndpointRecord] in
            guard let data = FileManager.default.contents(atPath: root + "/\(uid)/" + name + ".jsonl") else {
                return []
            }
            return data.split(separator: UInt8(ascii: "\n")).compactMap {
                try? decoder.decode(EndpointRecord.self, from: Data($0))
            }
        }.filter { $0.end > since }
    }

    static func day(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

/// Disk growth by who caused it, summed over records.
package struct EndpointGrowth: Sendable, Hashable {
    package let name: String
    /// The folder the growth is grouped under, such as `/private/tmp`, `$TMPDIR` or `~/Developer`.
    package let area: String
    package let written: Int64

    /// "Claude Code wrote 38 GB in /private/tmp".
    package var sentence: String {
        "\(name) wrote \(ByteCountFormatter.string(fromByteCount: written, countStyle: .file)) in \(area)"
    }

    /// Bytes written by each responsible program, per area, largest first.
    package static func summarize(_ records: [EndpointRecord], home: String, temporary: String)
        -> [EndpointGrowth]
    {
        var totals: [[String]: Int64] = [:]
        for record in records {
            for directory in record.directories {
                let area = Self.area(directory.path, home: home, temporary: temporary)
                for share in directory.by where record.processes.indices.contains(share.process) {
                    totals[[record.processes[share.process].name, area], default: 0] &+= share.bytes
                }
            }
        }
        return totals.map { EndpointGrowth(name: $0.key[0], area: $0.key[1], written: $0.value) }
            .sorted { ($0.written, $1.name, $1.area) > ($1.written, $0.name, $0.area) }
    }

    /// Every directory that changed, for the disk index to measure again. Exact paths, no coalescing.
    package static func changedDirectories(_ records: [EndpointRecord]) -> [String] {
        Array(Set(records.flatMap { $0.directories.map(\.path) })).sorted()
    }

    static func area(_ path: String, home: String, temporary: String) -> String {
        if path == temporary || path.hasPrefix(temporary + "/") { return "$TMPDIR" }
        for root in ["/private/tmp", "/private/var/folders"] where path == root || path.hasPrefix(root + "/") {
            return root
        }
        if path.hasPrefix(home + "/") {
            return "~/" + (path.dropFirst(home.count + 1).split(separator: "/").first.map(String.init) ?? "")
        }
        let parts = path.split(separator: "/").prefix(2)
        return "/" + parts.joined(separator: "/")
    }
}
