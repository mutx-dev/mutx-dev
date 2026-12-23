import Foundation
import SQLite3
import Testing

@testable import MUTXCore

/// A disposable T3 home with T3's thread schema, written through SQLite like T3 itself.
final class T3Fixture {
    let home: URL
    let database: OpaquePointer
    var userdata: URL { home.appending(path: ".t3/userdata", directoryHint: .isDirectory) }
    var file: URL { userdata.appending(path: "statev2.sqlite") }

    init(home: URL, wal: Bool = false, index: Bool = true) throws {
        self.home = home
        try FileManager.default.createDirectory(
            at: home.appending(path: ".t3/userdata"), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let path = home.appending(path: ".t3/userdata/statev2.sqlite").path
        guard sqlite3_open(path, &handle) == SQLITE_OK, let handle else {
            throw Failure("Can’t create the database.")
        }
        database = handle
        if wal { try exec("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0") }
        try exec(
            """
            CREATE TABLE orchestration_v2_projection_threads (
              thread_id TEXT PRIMARY KEY, project_id TEXT NOT NULL, title TEXT NOT NULL,
              default_provider TEXT NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
              archived_at TEXT, deleted_at TEXT, payload_json TEXT NOT NULL);
            CREATE TABLE orchestration_v2_projection_runs (
              run_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, ordinal INTEGER NOT NULL, status TEXT NOT NULL,
              payload_json TEXT NOT NULL);
            CREATE UNIQUE INDEX orchestration_v2_projection_runs_thread_ordinal_idx
              ON orchestration_v2_projection_runs(thread_id, ordinal);
            CREATE TABLE orchestration_v2_projection_runtime_requests (
              runtime_request_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, status TEXT NOT NULL,
              payload_json TEXT NOT NULL);
            CREATE INDEX orchestration_v2_projection_runtime_requests_thread_status_idx
              ON orchestration_v2_projection_runtime_requests(thread_id, status);
            """)
        if index {
            try exec(
                """
                CREATE INDEX orchestration_v2_projection_threads_worktree_path_key_idx
                  ON orchestration_v2_projection_threads(
                    CASE WHEN json_valid(payload_json)
                      THEN lower(rtrim(replace(trim(json_extract(payload_json, '$.worktreePath')), '\\', '/'), '/'))
                    END);
                """)
        }
    }

    deinit { sqlite3_close(database) }

    func exec(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw Failure(String(cString: sqlite3_errmsg(database)))
        }
    }

    static func iso(_ date: Date) -> String {
        date.formatted(
            .iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .omitted))
    }

    /// One thread on `worktree`. `payload` adds T3's payload fields such as `settledOverride` or `pinnedAt`.
    func thread(
        _ id: String, title: String, worktree: String, project: String = "p1", payload: [String: Any] = [:],
        archived: Date? = nil, deleted: Bool = false
    ) throws {
        var fields = payload
        fields["worktreePath"] = worktree
        let json = String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
        let quote = { (value: String) in "'" + value.replacingOccurrences(of: "'", with: "''") + "'" }
        try exec(
            """
            INSERT INTO orchestration_v2_projection_threads VALUES (
              \(quote(id)), \(quote(project)), \(quote(title)), 'codex', '2026-11-01T00:00:00.000Z',
              '2026-11-01T00:00:00.000Z', \(archived.map { quote(Self.iso($0)) } ?? "NULL"),
              \(deleted ? "'2026-11-02T00:00:00.000Z'" : "NULL"), \(quote(json)))
            """)
    }

    func run(_ thread: String, _ ordinal: Int, _ status: String) throws {
        try exec(
            "INSERT INTO orchestration_v2_projection_runs VALUES ('\(thread)-\(ordinal)', '\(thread)', \(ordinal), '\(status)', '{}')"
        )
    }

    func request(_ thread: String, _ status: String) throws {
        try exec(
            "INSERT INTO orchestration_v2_projection_runtime_requests VALUES ('\(thread)-r', '\(thread)', '\(status)', '{}')"
        )
    }

    func settings(_ object: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: object).write(to: userdata.appending(path: "settings.json"))
    }
}

@Suite(.attended) struct T3StateTests {
    private let root = StorageLocation.physical(URL.temporaryDirectory).appending(
        path: "MUTX-t3-\(UUID().uuidString)", directoryHint: .isDirectory)
    private var home: URL { root.appending(path: "home", directoryHint: .isDirectory) }
    private var trees: URL { home.appending(path: ".t3/worktrees/app", directoryHint: .isDirectory) }
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func tree(_ name: String) -> URL { trees.appending(path: name, directoryHint: .isDirectory) }

    @Test func threadStatesDecideWhetherT3StillUsesAWorktree() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try T3Fixture(home: home)
        let settled = ["settledOverride": "settled", "settledAt": T3Fixture.iso(now - 3 * 86_400)]
        // T3 keys worktrees case-insensitively and without a trailing slash.
        try fixture.thread(
            "a", title: "Settled work", worktree: tree("A").path.uppercased() + "/", payload: settled)
        try fixture.thread("b", title: "Pinned", worktree: tree("B").path, payload: ["pinnedAt": "2026-11-01"])
        try fixture.thread("c", title: "Running", worktree: tree("C").path, payload: settled)
        try fixture.run("c", 1, "completed")
        try fixture.run("c", 2, "running")
        try fixture.thread("d", title: "Asking", worktree: tree("D").path, payload: settled)
        try fixture.request("d", "pending")
        try fixture.thread("e", title: "Archived", worktree: tree("E").path, archived: now - 86_400)
        try fixture.thread("f", title: "Open", worktree: tree("F").path)
        try fixture.thread(
            "g", title: "Snoozed", worktree: tree("G").path,
            payload: ["snoozedUntil": T3Fixture.iso(now + 3600)])
        var woke = settled
        woke["snoozedUntil"] = T3Fixture.iso(now - 3600)
        try fixture.thread("h", title: "Woke", worktree: tree("H").path, payload: woke)
        try fixture.thread(
            "i", title: "Deleted", worktree: tree("I").path, payload: ["pinnedAt": "x"], deleted: true)
        try fixture.thread("j1", title: "Older", worktree: tree("J").path, payload: settled)
        try fixture.thread("j2", title: "Newer", worktree: tree("J").path, archived: now - 3600)
        try fixture.request("j1", "resolved")

        let names = ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K"]
        let state = T3State.read(home: home, now: now, worktrees: names.map(tree))
        func owner(_ name: String) -> T3State.Ownership? { state.ownership(of: tree(name)) }
        #expect(owner("A") == .settled(title: "Settled work", since: now - 3 * 86_400, archived: false))
        #expect(owner("B") == .active(title: "Pinned", why: "pinned"))
        #expect(owner("C") == .active(title: "Running", why: "running"))
        #expect(owner("D") == .active(title: "Asking", why: "waiting for a reply"))
        #expect(owner("E") == .settled(title: "Archived", since: now - 86_400, archived: true))
        #expect(owner("F") == .active(title: "Open", why: "open"))
        #expect(owner("G") == .active(title: "Snoozed", why: "snoozed"))
        #expect(owner("H") == .settled(title: "Woke", since: now - 3 * 86_400, archived: false))
        #expect(owner("I") == nil && owner("K") == nil)
        #expect(owner("J") == .settled(title: "Newer", since: now - 3600, archived: true))
        #expect(state.roots == [home.appending(path: ".t3/worktrees", directoryHint: .isDirectory)])
    }

    @Test func t3CleanupSettingsAndCustomWorktreeFolders() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try T3Fixture(home: home)
        let custom = home.appending(path: "agent-trees/app", directoryHint: .isDirectory)
        try fixture.settings([
            "worktreesDirectory": " ~/agent-trees ", "previousWorktreesDirectories": ["/old/trees", ""],
            "storageCleanup": ["worktreeOnMerge": true, "worktreeAfterDays": NSNull()],
            "projectSettingsOverrides": ["p2": ["worktreeCleanup": ["mode": "off"]]],
        ])
        let settled = ["settledOverride": "settled"]
        try fixture.thread("a", title: "Mine", worktree: custom.appending(path: "a").path, payload: settled)
        try fixture.thread(
            "b", title: "Opted out", worktree: custom.appending(path: "b").path, project: "p2", payload: settled
        )
        try fixture.thread("c", title: "Elsewhere", worktree: root.appending(path: "c").path, payload: settled)

        #expect(
            T3State.roots(home: home).map(\.path) == [
                home.appending(path: ".t3/worktrees").path, home.appending(path: "agent-trees").path,
                "/old/trees",
            ])
        let paths = [custom.appending(path: "a"), custom.appending(path: "b"), root.appending(path: "c")]
        let state = T3State.read(home: home, now: now, worktrees: paths)
        #expect(state.ownership(of: paths[0]) == .managed)
        #expect(state.ownership(of: paths[1]) == .settled(title: "Opted out", since: nil, archived: false))
        #expect(state.ownership(of: paths[2]) == .settled(title: "Elsewhere", since: nil, archived: false))
        #expect(state.ownership(of: custom.appending(path: "untracked")) == .managed)
        #expect(
            WorktreeCensus.harness(
                of: paths[0], home: home, temporaries: [], t3: T3State.roots(home: home)) == .t3)

        // T3 layers the global triggers, a top-level override and per-project rules.
        typealias Cleanup = T3State.Cleanup
        #expect(!Cleanup([:]).enabled(nil))
        #expect(Cleanup(["storageCleanup": ["worktreeSettledAfterDays": 0]]).enabled(nil))
        #expect(
            !Cleanup(["storageCleanup": ["worktreeOnDelete": false, "worktreeAfterDays": NSNull()]]).enabled(
                nil))
        let off: [String: Any] = [
            "storageCleanup": ["worktreeAfterDays": 7], "worktreeCleanup": ["mode": "off"],
            "projectSettingsOverrides": [
                "p3": ["worktreeCleanup": ["mode": "custom", "rules": ["worktreeAfterDays": NSNull()]]],
                "p4": ["worktreeCleanup": ["mode": "custom", "rules": ["worktreeUnchanged": true]]],
            ],
        ]
        #expect(!Cleanup(off).enabled(nil) && !Cleanup(off).enabled("p3") && Cleanup(off).enabled("p4"))
    }

    @Test func unreadableOrChangedDatabasesFailClosedInT3Folders() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appending(path: "elsewhere", directoryHint: .isDirectory)
        // No database at all: T3 never ran, so nothing is known or hidden.
        #expect(T3State.read(home: home, now: now, worktrees: [tree("A")]).ownership(of: tree("A")) == nil)

        do {
            let fixture = try T3Fixture(home: home, index: false)
            try fixture.thread("a", title: "Pinned", worktree: tree("A").path, payload: ["pinnedAt": "x"])
        }
        let unindexed = T3State.read(home: home, now: now, worktrees: [tree("A"), outside])
        #expect(unindexed.ownership(of: tree("A")) == .unknown)
        #expect(unindexed.ownership(of: outside) == nil)

        try Data("not a database".utf8).write(to: home.appending(path: ".t3/userdata/statev2.sqlite"))
        #expect(T3State.read(home: home, now: now, worktrees: [tree("A")]).ownership(of: tree("A")) == .unknown)
    }

    @Test func readsAnOpenWALDatabaseWithoutWritingIt() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try T3Fixture(home: home, wal: true)
        try fixture.thread("a", title: "Fresh", worktree: tree("A").path, payload: ["pinnedAt": "x"])
        let wal = fixture.file.path + "-wal"
        #expect(FileManager.default.fileExists(atPath: wal))
        let before = try Data(contentsOf: fixture.file)
        let walBefore = try Data(contentsOf: URL(filePath: wal))

        let state = T3State.read(home: home, now: now, worktrees: [tree("A")])
        #expect(state.ownership(of: tree("A")) == .active(title: "Fresh", why: "pinned"))
        #expect(try Data(contentsOf: fixture.file) == before)
        #expect(try Data(contentsOf: URL(filePath: wal)) == walBefore)
        #expect(!FileManager.default.fileExists(atPath: fixture.file.path + "-journal"))
    }

    @Test func t3HomeFollowsT3CodeHomeOnlyForTheRealHome() {
        let real = URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory)
        let environment = ["T3CODE_HOME": "/Volumes/Work/t3"]
        #expect(T3State.home(for: real, environment: environment).path == "/Volumes/Work/t3")
        #expect(T3State.home(for: real, environment: [:]).path == real.appending(path: ".t3").path)
        #expect(T3State.home(for: home, environment: environment).path == home.appending(path: ".t3").path)
    }
}
