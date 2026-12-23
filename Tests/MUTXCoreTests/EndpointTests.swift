import Darwin
import Foundation
import Testing

@testable import MUTXSystem

/// The Endpoint Security client's logic, fed synthetic events. No entitlement or root needed.
@Suite(.attended) struct EndpointTests {
    static let claude = EndpointResponsible(name: "Claude Code", executable: "/u/.local/bin/claude", pid: 90)
    static let codex = EndpointResponsible(name: "Codex", executable: "/opt/homebrew/bin/codex", pid: 70)
    static let start = Date(timeIntervalSince1970: 1_800_000_000)

    static func event(
        _ kind: EndpointEvent.Kind, _ path: String, inode: UInt64 = 1, allocated: Int64 = 0,
        source: String? = nil,
        links: Int = 1, uid: UInt32 = 501
    ) -> EndpointEvent {
        EndpointEvent(
            kind: kind, pid: 100, uid: uid, path: path, source: source, device: 1, inode: inode,
            allocated: allocated,
            links: links)
    }

    @Test func growthCountsEveryWriteToAnOpenFileOnce() throws {
        var aggregator = EndpointAggregator(start: Self.start)
        aggregator.add(Self.event(.create, "/private/tmp/run/log"), charged: Self.claude)
        aggregator.add(Self.event(.write, "/private/tmp/run/log", allocated: 4096), charged: Self.claude)
        aggregator.add(Self.event(.write, "/private/tmp/run/log", allocated: 8192), charged: Self.claude)
        aggregator.add(Self.event(.close, "/private/tmp/run/log", allocated: 8192), charged: Self.claude)
        // A file first seen at a write starts from its size then; shrinking it frees bytes.
        aggregator.add(
            Self.event(.write, "/private/tmp/run/big", inode: 2, allocated: 1 << 20), charged: Self.codex)
        aggregator.add(
            Self.event(.truncate, "/private/tmp/run/big", inode: 2, allocated: 0), charged: Self.codex)
        aggregator.add(Self.event(.unlink, "/private/tmp/run/log", allocated: 8192), charged: Self.codex)
        // Moving a file shifts bytes between folders without charging anyone; clones share blocks.
        aggregator.add(
            Self.event(
                .rename, "/private/tmp/b/moved", inode: 3, allocated: 4096, source: "/private/tmp/a/moved"),
            charged: Self.codex)
        aggregator.add(
            Self.event(.clone, "/private/tmp/b/copy", source: "/private/tmp/b/moved"), charged: Self.codex)

        let records = aggregator.flush(end: Self.start.addingTimeInterval(60))
        let record = try #require(records.first)
        #expect(records.count == 1 && record.uid == 501 && record.start == Self.start)
        let claude = try #require(record.processes.first { $0.name == "Claude Code" })
        #expect(claude.written == 8192 && claude.created == 1 && claude.freed == 0)
        let codex = try #require(record.processes.first { $0.name == "Codex" })
        #expect(codex.written == 0 && codex.freed == (1 << 20) + 8192 && codex.deleted == 1)
        #expect(record.processes.first == claude)

        let run = try #require(record.directories.first { $0.path == "/private/tmp/run" })
        #expect(
            run.written == 8192 && run.net == 8192 - 8192 - (1 << 20) && run.created == 1 && run.deleted == 1)
        #expect(run.by == [EndpointRecord.Share(process: 0, bytes: 8192)])
        let a = try #require(record.directories.first { $0.path == "/private/tmp/a" })
        let b = try #require(record.directories.first { $0.path == "/private/tmp/b" })
        #expect(a.net == -4096 && a.written == 0 && b.net == 4096 && b.created == 2 && b.by.isEmpty)

        // Sizes survive a flush, so the next write to the same file counts only its growth.
        #expect(aggregator.isEmpty)
        aggregator.add(
            Self.event(.write, "/private/tmp/b/moved", inode: 3, allocated: 12288), charged: Self.codex)
        let next = try #require(aggregator.flush(end: Self.start.addingTimeInterval(120)).first)
        #expect(next.processes.first?.written == 8192 && next.start == Self.start.addingTimeInterval(60))
    }

    @Test func mutedPathsAndHardLinksDontCount() {
        var aggregator = EndpointAggregator(start: Self.start)
        aggregator.add(
            Self.event(.write, "/Library/Application Support/MUTX/Endpoint/501/x.jsonl", allocated: 4096),
            charged: Self.claude)
        aggregator.add(Self.event(.create, "/System/Library/Caches/x"), charged: Self.claude)
        #expect(aggregator.isEmpty)
        aggregator.add(
            Self.event(.unlink, "/private/tmp/linked", allocated: 4096, links: 2), charged: Self.claude)
        let record = aggregator.flush(end: Self.start).first
        #expect(record?.processes.first?.freed == 0 && record?.processes.first?.deleted == 1)
        #expect(EndpointMutes.muted("/Library/Application Support/MUTX/Held/x"))
        #expect(!EndpointMutes.muted("/usr/bin/git") && !EndpointMutes.processes.contains("/usr/bin/"))
    }

    @Test func recordsFoldDeepFoldersIntoTheirParentsPastTheLimit() throws {
        var aggregator = EndpointAggregator(start: Self.start, limit: 2)
        for (index, path) in ["/w/a/b/c/f", "/w/a/b/d/f", "/w/a/e/f"].enumerated() {
            aggregator.add(
                Self.event(.create, path, inode: UInt64(index + 10), allocated: 4096), charged: Self.claude)
        }
        let record = try #require(aggregator.flush(end: Self.start).first)
        #expect(record.directories.map(\.path) == ["/w/a/b", "/w/a/e"])
        #expect(record.directories.map(\.written) == [8192, 4096])
        #expect(record.directories.map(\.created) == [2, 1])
    }

    @Test func writesAreChargedToTheNearestAgentElseTheApp() {
        let table: [Int32: EndpointProcess] = [
            100: EndpointProcess(pid: 100, parent: 95, executable: "/usr/bin/git"),
            95: EndpointProcess(
                pid: 95, parent: 90, executable: "/opt/homebrew/bin/node", script: "/x/build.js"),
            90: EndpointProcess(pid: 90, parent: 80, executable: "/Users/u/.local/share/claude/versions/2.1.0"),
            80: EndpointProcess(pid: 80, parent: 70, executable: "/bin/zsh"),
            70: EndpointProcess(
                pid: 70, parent: 1,
                executable: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"),
            60: EndpointProcess(pid: 60, parent: 70, executable: "/bin/zsh"),
            50: EndpointProcess(pid: 50, parent: 60, executable: "/usr/local/bin/codexfoo"),
        ]
        let attribution = EndpointAttribution { table[$0] }
        #expect(
            attribution.responsible(for: 100)
                == EndpointResponsible(
                    name: "Claude Code", executable: "/Users/u/.local/share/claude/versions/2.1.0", pid: 90))
        #expect(attribution.responsible(for: 50).name == "Terminal")
        #expect(attribution.responsible(for: 4242).name == "process 4242")

        func agent(_ executable: String, _ script: String? = nil) -> String? {
            EndpointAttribution.agent(
                EndpointProcess(pid: 1, parent: 0, executable: executable, script: script))
        }
        #expect(
            agent("/opt/homebrew/bin/node", "/lib/node_modules/@anthropic-ai/claude-code/cli.js")
                == "Claude Code")
        #expect(agent("/opt/homebrew/bin/node", "/lib/node_modules/@openai/codex/bin/codex.js") == "Codex")
        #expect(agent("/Applications/Codex.app/Contents/Resources/codex") == "Codex")
        #expect(agent("/usr/local/bin/codexfoo") == nil)
        #expect(agent("/opt/homebrew/bin/node", "/x/server.js") == nil)
    }

    @Test func spoolKeepsEachUsersRecordsPrivateAndPrunesOldDays() throws {
        let path = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        let root = String(cString: path) + "/endpoint-" + UUID().uuidString
        free(path)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let spool = EndpointSpool(root: root, days: 2)
        var aggregator = EndpointAggregator(start: Self.start)
        aggregator.add(Self.event(.write, "/private/tmp/x", allocated: 0, uid: getuid()), charged: Self.claude)
        aggregator.add(
            Self.event(.write, "/private/tmp/x", allocated: 4096, uid: getuid()), charged: Self.claude)
        let old = try #require(aggregator.flush(end: Self.start.addingTimeInterval(-3 * 86400)).first)
        aggregator.add(
            Self.event(.write, "/private/tmp/x", allocated: 8192, uid: getuid()), charged: Self.claude)
        let recent = try #require(aggregator.flush(end: Self.start).first)
        try spool.write(old)
        try spool.write(recent)

        var info = stat()
        #expect(lstat(root + "/\(getuid())", &info) == 0 && info.st_mode & 0o777 == 0o711)
        let file = root + "/\(getuid())/" + EndpointSpool.day(Self.start) + ".jsonl"
        #expect(lstat(file, &info) == 0 && info.st_mode & 0o777 == 0o600)
        #expect(
            spool.records(of: getuid(), since: Self.start.addingTimeInterval(-10 * 86400), now: Self.start) == [
                old, recent,
            ])
        #expect(
            spool.records(of: getuid(), since: Self.start.addingTimeInterval(-60), now: Self.start) == [recent])

        spool.prune(now: Self.start)
        #expect(
            spool.records(of: getuid(), since: Self.start.addingTimeInterval(-10 * 86400), now: Self.start) == [
                recent
            ])

        // The extension refuses to write through a link someone planted.
        let other = EndpointSpool(root: root + "/planted")
        try FileManager.default.createSymbolicLink(
            atPath: root + "/planted", withDestinationPath: "/private/tmp")
        #expect(throws: SystemRefusal.self) { try other.write(recent) }
    }

    @Test func growthReadsAsWhoWroteHowMuchWhere() {
        var aggregator = EndpointAggregator(start: Self.start)
        let home = "/Users/u"
        let temporary = "/private/var/folders/ab/xyz/T"
        aggregator.add(
            Self.event(.create, "/private/tmp/w/a", inode: 1, allocated: 3 << 30), charged: Self.claude)
        aggregator.add(
            Self.event(.create, temporary + "/n/b", inode: 2, allocated: 1 << 30), charged: Self.claude)
        aggregator.add(
            Self.event(.create, home + "/Developer/r/c", inode: 3, allocated: 2 << 30), charged: Self.codex)
        let records = aggregator.flush(end: Self.start)
        let growth = EndpointGrowth.summarize(records, home: home, temporary: temporary)
        #expect(growth.map(\.area) == ["/private/tmp", "~/Developer", "$TMPDIR"])
        #expect(growth.map(\.name) == ["Claude Code", "Codex", "Claude Code"])
        #expect(
            growth[0].sentence.hasPrefix("Claude Code wrote 3")
                && growth[0].sentence.hasSuffix("in /private/tmp"))
        #expect(
            EndpointGrowth.changedDirectories(records + records)
                == ["/Users/u/Developer/r", "/private/tmp/w", temporary + "/n"].sorted())
    }
}
