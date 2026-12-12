import Darwin
import Foundation
import SQLite3

/// What T3 Code knows about the worktrees it made: where it puts them, which thread uses each, and whether T3's own
/// storage cleanup looks after them. Reads `userdata/settings.json` and `userdata/statev2.sqlite` read-only, with
/// indexed lookups only, and never writes either.
package struct T3State: Sendable {
    /// How a worktree relates to T3, strongest first.
    package enum Ownership: Sendable, Hashable {
        /// A thread using it is pinned, snoozed, running, waiting for a reply or still open.
        case active(title: String, why: String)
        /// T3's own storage cleanup has a worktree trigger on, so T3 decides when to remove it.
        case managed
        /// Every thread using it is settled or archived; `since` is the latest of those times.
        case settled(title: String, since: Date?, archived: Bool)
        /// It's in a T3 worktree folder but T3's database couldn't be read, so its threads are unknown.
        case unknown
    }

    /// Folders T3 creates worktrees in: the configured one, earlier ones and the default `<T3 home>/worktrees`.
    package let roots: [URL]
    private let owners: [String: Ownership]
    private let readable: Bool
    private let cleanup: Cleanup

    /// T3's home: `$T3CODE_HOME` for the signed-in user's own home, otherwise `<home>/.t3`. Tests pass a fake home and
    /// so never see the real one.
    package static func home(for home: URL, environment: [String: String] = ProcessInfo.processInfo.environment)
        -> URL
    {
        if let custom = environment["T3CODE_HOME"]?.trimmingCharacters(in: .whitespaces), !custom.isEmpty,
            home.standardizedFileURL.path == URL(filePath: NSHomeDirectory()).standardizedFileURL.path
        {
            return URL(filePath: expand(custom, home: home), directoryHint: .isDirectory)
        }
        return home.appending(path: ".t3", directoryHint: .isDirectory)
    }

    /// The worktree folders from settings alone, cheap enough for `territory`.
    package static func roots(home: URL, environment: [String: String] = ProcessInfo.processInfo.environment)
        -> [URL]
    {
        let base = Self.home(for: home, environment: environment)
        return roots(settings(base), base: base, home: home)
    }

    /// Settings plus the threads of `worktrees`, looked up one indexed row set each.
    package static func read(
        home: URL, now: Date, worktrees: [URL],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> T3State {
        let base = Self.home(for: home, environment: environment)
        let settings = settings(base)
        let roots = roots(settings, base: base, home: home)
        let cleanup = Cleanup(settings)
        let file = base.appending(path: "userdata/statev2.sqlite")
        var info = stat()
        guard lstat(file.path, &info) == 0 else {
            // No database: T3 isn't installed here or never ran, so nothing is known and nothing is hidden.
            return T3State(roots: roots, owners: [:], readable: errno == ENOENT, cleanup: cleanup)
        }
        guard let database = Database(file) else {
            return T3State(roots: roots, owners: [:], readable: false, cleanup: cleanup)
        }
        var owners = [String: Ownership]()
        for url in worktrees {
            if let threads = database.threads(at: url, now: now) {
                if let owner = ownership(threads, cleanup: cleanup, inRoots: inside(url, roots)) {
                    owners[key(StorageLocation.physical(url))] = owner
                }
            } else {
                return T3State(roots: roots, owners: [:], readable: false, cleanup: cleanup)
            }
        }
        return T3State(roots: roots, owners: owners, readable: true, cleanup: cleanup)
    }

    /// How T3 relates to the worktree at `url`, or nil when it doesn't.
    package func ownership(of url: URL) -> Ownership? {
        if let owner = owners[Self.key(StorageLocation.physical(url))] { return owner }
        guard Self.inside(url, roots) else { return nil }
        if !readable { return .unknown }
        return cleanup.enabled(nil) ? .managed : nil
    }

    // MARK: - Threads

    struct Thread: Sendable, Hashable {
        enum Activity: Sendable, Hashable {
            case active(String)
            case settled(Date?)
            case archived(Date?)
        }
        let title: String
        let project: String
        let activity: Activity
    }

    /// Active threads win, then T3's own cleanup, then the most recently settled thread.
    static func ownership(_ threads: [Thread], cleanup: Cleanup, inRoots: Bool) -> Ownership? {
        guard !threads.isEmpty else { return inRoots && cleanup.enabled(nil) ? .managed : nil }
        for thread in threads {
            if case .active(let why) = thread.activity { return .active(title: thread.title, why: why) }
        }
        if inRoots, threads.contains(where: { cleanup.enabled($0.project) }) { return .managed }
        let latest = threads.max { a, b in (a.since ?? .distantPast) < (b.since ?? .distantPast) }
        guard let latest else { return nil }
        if case .archived = latest.activity {
            return .settled(title: latest.title, since: latest.since, archived: true)
        }
        return .settled(title: latest.title, since: latest.since, archived: false)
    }

    // MARK: - Settings

    private static func settings(_ base: URL) -> [String: Any] {
        let file = base.appending(path: "userdata/settings.json")
        var info = stat()
        guard lstat(file.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size < 4 << 20,
            let data = FileManager.default.contents(atPath: file.path),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return object
    }

    private static func roots(_ settings: [String: Any], base: URL, home: URL) -> [URL] {
        let configured =
            [settings["worktreesDirectory"] as? String]
            + ((settings["previousWorktreesDirectories"] as? [Any]) ?? []).map { $0 as? String }
        var roots = [base.appending(path: "worktrees", directoryHint: .isDirectory)]
        for path in configured.compactMap({ $0?.trimmingCharacters(in: .whitespaces) }) where !path.isEmpty {
            let expanded = expand(path, home: home)
            guard expanded.hasPrefix("/"), expanded != "/" else { continue }
            roots.append(URL(filePath: expanded, directoryHint: .isDirectory))
        }
        var seen = Set<String>()
        return roots.map { StorageLocation.physical($0) }.filter { seen.insert(key($0)).inserted }
    }

    private static func expand(_ path: String, home: URL) -> String {
        path == "~"
            ? home.path : path.hasPrefix("~/") ? home.appending(path: String(path.dropFirst(2))).path : path
    }

    /// T3's worktree cleanup settings. `storageCleanup` holds the global triggers; `worktreeCleanup` at the top level
    /// and per project (`projectSettingsOverrides`) is null to inherit, `{mode: off}` or `{mode: custom, rules}`
    /// layered on top, the same way T3 resolves them.
    struct Cleanup: Sendable {
        static let triggers = [
            "worktreeAfterDays", "worktreeSettledAfterDays", "worktreeOnMerge", "worktreeOnDelete",
            "worktreeUnchanged",
        ]
        enum Override: Sendable, Equatable {
            case off
            case custom([String: Bool])
        }
        var global: [String: Bool] = [:]
        var server: Override?
        var projects: [String: Override] = [:]

        init(_ settings: [String: Any]) {
            global = Self.layer(settings["storageCleanup"])
            server = Self.override(settings["worktreeCleanup"])
            for (id, value) in (settings["projectSettingsOverrides"] as? [String: Any]) ?? [:] {
                if let override = Self.override((value as? [String: Any])?["worktreeCleanup"]) {
                    projects[id] = override
                }
            }
        }

        /// True when a worktree trigger is on for `project` (nil: no project known).
        func enabled(_ project: String?) -> Bool {
            var rules = global
            if case .custom(let layer) = server { rules.merge(layer) { $1 } }
            switch project.flatMap({ projects[$0] }) {
            case .off: return false
            case .custom(let layer): rules.merge(layer) { $1 }
            case nil: if server == .off { return false }
            }
            return rules.values.contains(true)
        }

        private static func override(_ value: Any?) -> Override? {
            guard let value = value as? [String: Any] else { return nil }
            switch value["mode"] as? String {
            case "off": return .off
            case "custom": return .custom(layer(value["rules"]))
            default: return nil
            }
        }

        /// Present trigger keys and whether each is on: a number of days (even 0) or `true`. Null and `false` are off.
        static func layer(_ value: Any?) -> [String: Bool] {
            guard let value = value as? [String: Any] else { return [:] }
            var layer = [String: Bool]()
            for key in triggers {
                guard let field = value[key] else { continue }
                if let number = field as? NSNumber {
                    layer[key] =
                        CFGetTypeID(number) == CFBooleanGetTypeID() ? number.boolValue : number.intValue >= 0
                } else {
                    layer[key] = false
                }
            }
            return layer
        }
    }

    // MARK: - Database

    /// A read-only connection to `statev2.sqlite`. A closed WAL database opens immutable; one T3 has open is read
    /// through its WAL so a thread that just became active isn't missed. Either way nothing is written to the database.
    private final class Database {
        private let connection: OpaquePointer
        private let threads: OpaquePointer
        private let runs: OpaquePointer?
        private let requests: OpaquePointer?

        init?(_ file: URL) {
            var info = stat()
            guard lstat(file.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid()
            else { return nil }
            let path = file.path
            func exists(_ suffix: String) -> Bool { access(path + suffix, F_OK) == 0 }
            guard exists("-wal") == exists("-shm"), !exists("-journal") else { return nil }
            var components = URLComponents()
            components.scheme = "file"
            components.path = path
            components.queryItems =
                [URLQueryItem(name: "mode", value: "ro")]
                + (exists("-wal") ? [] : [URLQueryItem(name: "immutable", value: "1")])
            guard let uri = components.string else { return nil }
            var handle: OpaquePointer?
            let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_NOFOLLOW
            guard sqlite3_open_v2(uri, &handle, flags, nil) == SQLITE_OK, let handle else {
                sqlite3_close(handle)
                return nil
            }
            sqlite3_busy_timeout(handle, 0)
            sqlite3_limit(handle, SQLITE_LIMIT_LENGTH, 1 << 20)
            sqlite3_exec(handle, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF", nil, nil, nil)
            guard Self.columns(handle, "orchestration_v2_projection_threads").isSuperset(of: Self.required),
                let threads = Self.lookup(
                    handle,
                    """
                    SELECT title, project_id, archived_at, json_extract(payload_json, '$.settledOverride'),
                      json_extract(payload_json, '$.settledAt'), json_extract(payload_json, '$.pinnedAt'),
                      json_extract(payload_json, '$.snoozedUntil'), thread_id
                    FROM orchestration_v2_projection_threads
                    WHERE (CASE WHEN json_valid(payload_json)
                      THEN lower(rtrim(replace(trim(json_extract(payload_json, '$.worktreePath')), '\\', '/'), '/'))
                      END) = ?1 AND deleted_at IS NULL
                    LIMIT 64
                    """)
            else {
                sqlite3_close(handle)
                return nil
            }
            connection = handle
            self.threads = threads
            runs = Self.lookup(
                handle,
                """
                SELECT status FROM orchestration_v2_projection_runs
                WHERE thread_id = ?1 ORDER BY ordinal DESC LIMIT 1
                """)
            requests = Self.lookup(
                handle,
                """
                SELECT 1 FROM orchestration_v2_projection_runtime_requests
                WHERE thread_id = ?1 AND status = 'pending' LIMIT 1
                """)
        }

        deinit {
            for statement in [threads, runs, requests] as [OpaquePointer?] { sqlite3_finalize(statement) }
            sqlite3_close(connection)
        }

        private static let required: Set<String> = [
            "thread_id", "project_id", "title", "archived_at", "deleted_at", "payload_json",
        ]

        private static func columns(_ handle: OpaquePointer, _ table: String) -> Set<String> {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(handle, "PRAGMA table_info(\(table))", -1, &statement, nil) == SQLITE_OK
            else { return [] }
            var names = Set<String>()
            while sqlite3_step(statement) == SQLITE_ROW {
                if let name = text(statement!, 1) { names.insert(name) }
            }
            return names
        }

        /// Prepares `sql` only if SQLite answers it with a single indexed search, so a changed schema is declined
        /// rather than scanned.
        private static func lookup(_ handle: OpaquePointer, _ sql: String) -> OpaquePointer? {
            let flags = UInt32(SQLITE_PREPARE_NO_VTAB)
            var plan: OpaquePointer?
            defer { sqlite3_finalize(plan) }
            guard sqlite3_prepare_v3(handle, "EXPLAIN QUERY PLAN " + sql, -1, flags, &plan, nil) == SQLITE_OK,
                let plan, sqlite3_step(plan) == SQLITE_ROW, text(plan, 3)?.hasPrefix("SEARCH ") == true,
                sqlite3_step(plan) == SQLITE_DONE
            else { return nil }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v3(handle, sql, -1, flags, &statement, nil) == SQLITE_OK else { return nil }
            return statement
        }

        /// Threads that name `url` as their worktree. Nil when the database stopped answering.
        func threads(at url: URL, now: Date) -> [Thread]? {
            var found = [Thread]()
            var failed = false
            for path in T3State.spellings(url) {
                var rows = [Row]()
                if !each(threads, path, { rows.append(Row($0)) }) { failed = true }
                for row in rows {
                    let activity: Thread.Activity
                    if let status = latestRun(row.id), let why = Self.running[status] {
                        activity = .active(why)
                    } else if pending(row.id) {
                        activity = .active("waiting for a reply")
                    } else if row.archived {
                        activity = .archived(row.archivedAt)
                    } else if row.pinned {
                        activity = .active("pinned")
                    } else if let until = row.snoozed, until.map({ $0 > now }) ?? true {
                        activity = .active("snoozed")
                    } else if row.settled {
                        activity = .settled(row.settledAt)
                    } else {
                        activity = .active("open")
                    }
                    found.append(Thread(title: row.title, project: row.project, activity: activity))
                }
            }
            return failed ? nil : found
        }

        /// One row of the threads lookup, in its column order.
        private struct Row {
            let title: String
            let project: String
            let archived: Bool
            let archivedAt: Date?
            let settled: Bool
            let settledAt: Date?
            let pinned: Bool
            /// Present when the thread is snoozed; the inner value is nil when the time can't be read.
            let snoozed: Date??
            let id: String

            init(_ row: OpaquePointer) {
                title = label(row, 0) ?? "Untitled"
                project = text(row, 1) ?? ""
                archived = sqlite3_column_type(row, 2) != SQLITE_NULL
                archivedAt = date(row, 2)
                settled = text(row, 3) == "settled"
                settledAt = date(row, 4)
                pinned = sqlite3_column_type(row, 5) != SQLITE_NULL
                snoozed = sqlite3_column_type(row, 6) == SQLITE_NULL ? nil : .some(date(row, 6))
                id = text(row, 7) ?? ""
            }
        }

        private static let running = [
            "preparing": "starting", "queued": "queued", "starting": "starting", "running": "running",
            "waiting": "waiting for input",
        ]

        private func latestRun(_ id: String) -> String? {
            var status: String?
            _ = each(runs, id) { status = text($0, 0) }
            return status
        }

        private func pending(_ id: String) -> Bool {
            var found = false
            _ = each(requests, id) { _ in found = true }
            return found
        }

        /// Steps `statement` bound to `key`. False when SQLite reported an error rather than the end of the rows.
        private func each(_ statement: OpaquePointer?, _ key: String, _ read: (OpaquePointer) -> Void) -> Bool {
            guard let statement else { return true }
            defer {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            }
            let bound = key.withCString { sqlite3_bind_text(statement, 1, $0, -1, SQLITE_TRANSIENT) }
            guard bound == SQLITE_OK else { return false }
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW: read(statement)
                case SQLITE_DONE: return true
                default: return false
                }
            }
        }
    }

    // MARK: - Keys

    /// T3's own worktree key: trimmed, forward slashes, no trailing slash, ASCII lowercase (SQLite's `lower`).
    static func key(_ url: URL) -> String {
        var path = url.path.replacingOccurrences(of: "\\", with: "/")
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return String(
            decoding: path.utf8.map { (65...90).contains($0) ? $0 + 32 : $0 }, as: UTF8.self)
    }

    /// The physical path and, for `/private/tmp` and `/private/var`, the short form T3 may have stored.
    static func spellings(_ url: URL) -> [String] {
        let physical = key(StorageLocation.physical(url))
        var keys = [physical]
        for prefix in ["/private/tmp/", "/private/var/"] where physical.hasPrefix(prefix) {
            keys.append(String(physical.dropFirst("/private".count)))
        }
        return keys
    }

    private static func inside(_ url: URL, _ roots: [URL]) -> Bool {
        let path = key(StorageLocation.physical(url))
        return roots.contains { path.hasPrefix(key($0) + "/") }
    }

    private init(roots: [URL], owners: [String: Ownership], readable: Bool, cleanup: Cleanup) {
        self.roots = roots
        self.owners = owners
        self.readable = readable
        self.cleanup = cleanup
    }
}

extension T3State.Thread {
    var since: Date? {
        switch activity {
        case .active: nil
        case .settled(let date), .archived(let date): date
        }
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
    guard sqlite3_column_type(statement, column) == SQLITE_TEXT,
        let chars = sqlite3_column_text(statement, column)
    else { return nil }
    let length = Int(sqlite3_column_bytes(statement, column))
    guard (1...4096).contains(length),
        let value = String(bytes: UnsafeBufferPointer(start: chars, count: length), encoding: .utf8),
        value.rangeOfCharacter(from: .controlCharacters) == nil
    else { return nil }
    return value
}

private func label(_ statement: OpaquePointer, _ column: Int32) -> String? {
    guard let text = text(statement, column)?.trimmingCharacters(in: .whitespaces), !text.isEmpty else {
        return nil
    }
    return text.count > 60 ? String(text.prefix(59)) + "…" : text
}

private func date(_ statement: OpaquePointer, _ column: Int32) -> Date? {
    guard let text = text(statement, column) else { return nil }
    let precise = ISO8601DateFormatter()
    precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return precise.date(from: text) ?? ISO8601DateFormatter().date(from: text)
}
