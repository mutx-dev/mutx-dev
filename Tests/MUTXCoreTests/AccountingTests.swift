import Darwin
import Foundation
import Testing

@testable import MUTXCore

@Suite(.attended) struct AccountingTests {
    private func file(_ url: URL, size: Int) throws -> Int64 {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 9, count: size).write(to: url)
        var info = stat()
        try #require(lstat(url.path, &info) == 0)
        return info.st_blocks * 512
    }

    private func clone(_ from: URL, _ to: URL) throws {
        try FileManager.default.createDirectory(
            at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #require(clonefile(from.path, to.path, 0) == 0, "clonefile needs APFS")
    }

    @Test func freeableBytesLeaveOutWhatClonesAndHardLinksKeepElsewhere() throws {
        let base = try TestScratch.folder()
        defer { TestScratch.remove(base) }
        let deadline = Date().addingTimeInterval(30)
        // A plain file frees everything it shows.
        let plain = try file(base.appending(path: "plain/a"), size: 300_000)
        let alone = try #require(Freeable.measure(base.appending(path: "plain"), deadline: deadline))
        #expect(alone.apparent == plain && alone.bytes == plain && alone.reason == nil)

        // A clone elsewhere keeps the shared blocks.
        let original = try file(base.appending(path: "cloned/original"), size: 1_000_000)
        try clone(base.appending(path: "cloned/original"), base.appending(path: "elsewhere/copy"))
        let shared = try #require(Freeable.measure(base.appending(path: "cloned"), deadline: deadline))
        #expect(shared.apparent == original)
        #expect(shared.bytes == 0 && shared.cloned == original)
        #expect(shared.reason == "the rest is shared with clones")
        // With every clone inside, the data goes once.
        try clone(base.appending(path: "cloned/original"), base.appending(path: "cloned/second"))
        try FileManager.default.removeItem(at: base.appending(path: "elsewhere"))
        let both = try #require(Freeable.measure(base.appending(path: "cloned"), deadline: deadline))
        #expect(both.apparent == 2 * original && both.bytes == original)

        // A hard link outside keeps the file; one inside doesn't.
        let linked = try file(base.appending(path: "linked/file"), size: 200_000)
        try FileManager.default.linkItem(
            at: base.appending(path: "linked/file"), to: base.appending(path: "outside-link"))
        let held = try #require(Freeable.measure(base.appending(path: "linked"), deadline: deadline))
        #expect(held.apparent == linked && held.bytes == 0 && held.linked == linked)
        #expect(held.reason == "the rest is hard-linked elsewhere")
        let whole = try #require(Freeable.measure(base, deadline: deadline))
        #expect(whole.linked == 0)

        // A single file target, and a deadline already passed.
        let single = try #require(Freeable.measure(base.appending(path: "plain/a"), deadline: deadline))
        #expect(single.bytes == plain)
        for index in 0..<2_100 { _ = try file(base.appending(path: "many/\(index)"), size: 1) }
        #expect(Freeable.measure(base.appending(path: "many"), deadline: Date.distantPast) == nil)
    }

    @Test func plansMeasureWhatActingFreesWithinTheirBudget() async throws {
        let base = try TestScratch.folder()
        defer { TestScratch.remove(base) }
        let size = try file(base.appending(path: "item/original"), size: 3_000_000)
        try clone(base.appending(path: "item/original"), base.appending(path: "keep/copy"))
        func finding(_ path: String, _ action: TidyAction = .trash) throws -> TidyFinding {
            let url = base.appending(path: path)
            return TidyFinding(
                rule: "r", path: url.path, title: path, detail: "", bytes: size, lastActivity: nil, owner: nil,
                action: action, fingerprint: try Fingerprint.of(url))
        }
        let findings = try [finding("item"), finding("item", .report), finding("keep")]
        let measured = await TidyEngine.freeable(findings)
        #expect(measured[0].freeable?.bytes == 0 && measured[0].sharesSpace)
        #expect(measured[0].promised == 0)
        #expect(measured[1].freeable == nil && measured[1].promised == size)
        let late = await TidyEngine.freeable(findings, budget: 0)
        #expect(late[0].freeable == .unmeasured(size) && late[0].promised == size && late[0].sharesSpace)
        // Measuring never changes what a plan is.
        #expect(
            TidyPlan(findings: measured, created: .now).id == TidyPlan(findings: findings, created: .now).id)
    }

    @Test func parsesTheContainerOfTheDataVolume() throws {
        func volume(_ device: String, _ name: String, _ role: String?, _ used: Int64) -> [String: Any] {
            ["DeviceIdentifier": device, "Name": name, "Roles": role.map { [$0] } ?? [], "CapacityInUse": used]
        }
        let listing: [String: Any] = [
            "Containers": [
                [
                    "ContainerReference": "disk1", "CapacityCeiling": 500, "CapacityFree": 400,
                    "Volumes": [volume("disk1s1", "iSCPreboot", "Preboot", 100)],
                ],
                [
                    "ContainerReference": "disk3", "CapacityCeiling": 10_000, "CapacityFree": 3_000,
                    "Volumes": [
                        volume("disk3s1", "Macintosh HD", "System", 1_000),
                        volume("disk3s5", "Data", "Data", 5_500),
                        volume("disk3s6", "VM", "VM", 400),
                    ],
                ],
            ]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: listing, format: .xml, options: 0)
        let usage = try #require(APFSUsage.parse(data, data: "disk3s5"))
        #expect(usage.container == "disk3" && usage.used == 7_000)
        #expect(usage.dataVolume?.used == 5_500 && usage.volumes.count == 3)
        #expect(usage.others.map(\.device) == ["disk1s1"])
        #expect(APFSUsage.parse(data, data: "disk9s9") == nil)
        let snapshots = try PropertyListSerialization.data(
            fromPropertyList: [
                "Snapshots": [["SnapshotName": "com.apple.TimeMachine.2026-12-13-010000.local"]]
            ],
            format: .xml, options: 0)
        #expect(APFSUsage.snapshots(snapshots) == ["com.apple.TimeMachine.2026-12-13-010000.local"])

        // Lines add up to the container's used bytes; more measured than the volume holds shows as clone sharing.
        let measured = Reconciliation.Measured(
            explained: 2_000, project: 1_000, personal: 1_500, system: 1_500, unexplained: 0)
        let reconciliation = Reconciliation(
            usage: usage, used: 7_001, purgeable: 50, drift: 0, measured: measured, privileged: nil,
            unreadable: 3)
        #expect(reconciliation.total == 7_000 && reconciliation.difference == 1)
        #expect(reconciliation.tolerance == 7 && reconciliation.balanced)
        #expect(reconciliation.remainder == -500)
        #expect(reconciliation.lines.contains { $0.id == "clones" && $0.bytes == -500 })
        #expect(reconciliation.lines.first { $0.id == "container" }?.bytes == 100)
        let off = Reconciliation(
            usage: usage, used: 9_000, purgeable: nil, drift: 10, measured: measured, privileged: nil,
            unreadable: 0)
        #expect(!off.balanced && off.tolerance == 10)
    }

    @Test func runsRecordFreeSpaceBeforeAndAfterAndWhatTheyPromised() async throws {
        let fixture = try TidyFixture()
        let item = try fixture.file("home/scratch/blob")
        let spaces = Spaces()
        var executor = fixture.executor([StubRule(id: "scratch")])
        executor.space = { _ in spaces.next() }
        let run = await executor.apply(
            TidyPlan(findings: [try fixture.finding(item, rule: "scratch")], created: Date()), trigger: .manual,
            context: fixture.context())
        let entry = try #require(run.entries.first)
        #expect(entry.freeable != nil && run.promised == entry.promised && run.inTrash == entry.promised)
        #expect(run.space?.before.free == 1_000 && run.space?.after?.free == 1_100 && run.space?.freed == 100)
        #expect(run.space?.before.purgeable == 7)
        let saved = try #require(await TidyJournal(directory: fixture.support).runs().first)
        #expect(saved.space == run.space && saved.entries.first?.freeable == entry.freeable)
    }

    private final class Spaces: @unchecked Sendable {
        private let lock = NSLock()
        private var free: Int64 = 900

        func next() -> VolumeSpace {
            lock.withLock {
                free += 100
                return VolumeSpace(free: free, used: 5_000 - free, purgeable: 7)
            }
        }
    }
}
