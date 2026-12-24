import Darwin
import Foundation
import Testing

@testable import MUTXCore

/// Items that rebuild themselves skip Trash: one rename into MUTX's purge folder, deleted in the background.
@Suite(.attended) struct PurgeTests {
    private func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private func purgeFolder(_ fixture: TidyFixture) -> URL {
        fixture.support.appending(path: "Purge", directoryHint: .isDirectory)
    }

    @Test func itemsThatRebuildThemselvesAreDeletedForGoodWithoutPutBack() async throws {
        let fixture = try TidyFixture()
        let file = try fixture.file("home/scratch/old.log")
        let build = try fixture.file("home/scratch/build/objects/a.o").deletingLastPathComponent()
            .deletingLastPathComponent()
        _ = try fixture.file("home/scratch/build/c.o")
        // Package caches often make folders read-only. Deleting must not stop there.
        let locked = try fixture.file("home/scratch/build/locked/d.o").deletingLastPathComponent()
        #expect(chmod(locked.path, 0o555) == 0)
        let findings = [
            try fixture.finding(file, rule: "scratch"), try fixture.finding(build, rule: "scratch"),
        ]
        let executor = fixture.executor([StubRule(id: "scratch")], purge: true)

        let run = await executor.apply(
            TidyPlan(findings: findings, created: Date()), trigger: .manual, context: fixture.context())

        #expect(run.skipped.isEmpty)
        #expect(run.entries.map(\.state) == [.deleted, .deleted])
        #expect(Set(run.entries.map(\.original)) == [file.path, build.path])
        #expect(run.entries.allSatisfy { $0.trashed == nil && $0.restore == nil })
        #expect(run.deleted == run.promised && run.deleted > 0 && run.inTrash == 0)
        #expect(!exists(file) && !exists(build))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.trash.path).isEmpty)

        await Purger.shared.drained()
        #expect(!exists(purgeFolder(fixture).appending(path: run.id)))
        let journal = TidyJournal(directory: fixture.support)
        let recorded = try #require(await journal.runs().first { $0.id == run.id })
        #expect(recorded.entries.map(\.state) == [.deleted, .deleted])
        #expect(await journal.undoable(recorded.entries).isEmpty)
        let failures = await executor.restore(recorded.entries)
        #expect(failures.count == 2)
        #expect(await journal.runs().first { $0.id == run.id }?.entries.map(\.state) == [.deleted, .deleted])
    }

    @Test func unattendedRunsDeleteAutomaticItemsThatRebuildThemselves() async throws {
        let fixture = try TidyFixture()
        let item = try fixture.file("home/scratch/auto.tmp")
        var policy = fixture.policy
        policy.automatic = true
        policy.consented = ["scratch"]
        let run = await fixture.executor([StubRule(id: "scratch")], purge: true).apply(
            TidyPlan(findings: [try fixture.finding(item, rule: "scratch")], created: Date()),
            trigger: .scheduled, context: fixture.context(policy: policy))
        #expect(run.entries.map(\.state) == [.deleted])
        #expect(!exists(item))
        await Purger.shared.drained()
    }

    @Test func irreplaceableItemsWorktreeFoldersAndKeepInTrashStillUseTrashWithPutBack() async throws {
        let fixture = try TidyFixture()
        var worktree = StubRule(id: "worktree-folders")
        worktree.group = .worktrees
        let rules: [any TidyRule] = [
            StubRule(id: "downloads", safety: .irreplaceable), StubRule(id: "evidence", safety: .irreplaceable),
            worktree, StubRule(id: "scratch"),
        ]
        let downloads = try fixture.file("home/scratch/download.zip")
        let evidence = try fixture.file("home/scratch/evidence.txt")
        let folder = try fixture.folder("home/scratch/empty-worktree")
        let scratch = try fixture.file("home/scratch/kept.tmp")
        let executor = fixture.executor(rules, purge: true)
        var policy = fixture.policy
        policy.keepInTrash = true

        let reviewed = await executor.apply(
            TidyPlan(
                findings: [
                    try fixture.finding(downloads, rule: "downloads"),
                    try fixture.finding(evidence, rule: "evidence"),
                    try fixture.finding(folder, rule: "worktree-folders"),
                ], created: Date()), trigger: .manual, context: fixture.context())
        let kept = await executor.apply(
            TidyPlan(findings: [try fixture.finding(scratch, rule: "scratch")], created: Date()),
            trigger: .manual, context: fixture.context(policy: policy))

        let entries = reviewed.entries + kept.entries
        #expect(reviewed.skipped.isEmpty && kept.skipped.isEmpty)
        #expect(entries.count == 4 && entries.allSatisfy { $0.state == .trashed })
        for entry in entries { #expect(exists(URL(filePath: try #require(entry.trashed)))) }
        #expect(!exists(purgeFolder(fixture).appending(path: reviewed.id)))
        let journal = TidyJournal(directory: fixture.support)
        #expect(await journal.undoable(entries).count == 4)
        #expect(await executor.restore(entries).isEmpty)
        for url in [downloads, evidence, folder, scratch] { #expect(exists(url)) }
    }

    @Test func whatToolsDownloadAgainNeverGoesToTrash() async throws {
        let fixture = try TidyFixture()
        let downloads = StubRule(id: "downloads", safety: .recoverable)
        let item = try fixture.file("home/scratch/modules/a/b.js").deletingLastPathComponent()
        for rule in [downloads, DeveloperOutputRule(), BrowserCacheRule()] as [any TidyRule] {
            let finding = try fixture.finding(item, rule: rule.id)
            #expect(TidyExecutor.removesForGood(finding, rule: rule, policy: fixture.policy))
        }
        let evidence = StubRule(id: "evidence", safety: .irreplaceable)
        #expect(
            !TidyExecutor.removesForGood(
                try fixture.finding(item, rule: evidence.id), rule: evidence, policy: fixture.policy))

        var policy = fixture.policy
        policy.automatic = true
        policy.modes["downloads"] = .automatic
        policy.consented = ["downloads"]
        let run = await fixture.executor([downloads], purge: true).apply(
            TidyPlan(findings: [try fixture.finding(item, rule: "downloads")], created: Date()),
            trigger: .scheduled, context: fixture.context(policy: policy))
        #expect(run.entries.map(\.state) == [.deleted])
        await Purger.shared.drained()
    }

    @Test func aCheckoutGoesToTrashWithoutItsDependencies() async throws {
        let fixture = try TidyFixture()
        var rule = StubRule(id: "orphans", safety: .irreplaceable)
        rule.group = .worktrees
        let tree = try fixture.folder("home/scratch/orphan")
        let kept = ["package.json", "src/main.js", "notes/node_modules/mine.txt", "Package.swift", "target/x"]
        let gone = [
            "node_modules/a/b.js", ".build/debug/x", "src/__pycache__/m.pyc", "py/.venv/pyvenv.cfg",
            "py/.venv/bin/activate", "py/.venv/lib/python3.13/site-packages/a.py",
        ]
        for path in kept + gone { _ = try fixture.file("home/scratch/orphan/" + path) }
        let executor = fixture.executor([rule], purge: true)
        let run = await executor.apply(
            TidyPlan(findings: [try fixture.finding(tree, rule: "orphans")], created: Date()),
            trigger: .manual, context: fixture.context())
        let entry = try #require(run.entries.first, "\(run.skipped)")
        let trashed = URL(filePath: try #require(entry.trashed))
        for path in kept { #expect(exists(trashed.appending(path: path)), "\(path)") }
        for path in ["node_modules", ".build", "src/__pycache__", "py/.venv"] {
            #expect(!exists(trashed.appending(path: path)), "\(path)")
        }
        #expect(await executor.restore([entry]).isEmpty)
        #expect(exists(tree.appending(path: "src/main.js")))
    }

    @Test func aPurgeFolderMUTXCantUseFallsBackToTrash() async throws {
        let fixture = try TidyFixture()
        let rule = StubRule(id: "scratch")
        // A file where the folder belongs, and a folder other people could read.
        let blocked = try fixture.file("support/blocked")
        let shared = try fixture.folder("support/shared")
        #expect(chmod(shared.path, 0o755) == 0)
        for folder in [blocked, shared] {
            let item = try fixture.file("home/scratch/\(folder.lastPathComponent).tmp")
            var executor = fixture.executor([rule])
            executor.purge = PurgeFolder(url: folder)
            let run = await executor.apply(
                TidyPlan(findings: [try fixture.finding(item, rule: "scratch")], created: Date()),
                trigger: .manual, context: fixture.context())
            #expect(run.entries.map(\.state) == [.trashed])
            #expect(exists(URL(filePath: try #require(run.entries.first?.trashed))))
            #expect(!exists(item))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: shared.path).isEmpty)
    }

    @Test func symbolicLinksInsideADeletedItemAreNeverFollowed() async throws {
        let fixture = try TidyFixture()
        let precious = try fixture.file("home/keep/precious.txt")
        let item = try fixture.folder("home/scratch/tmp-links")
        let nested = try fixture.folder("home/scratch/tmp-links/nested")
        let manager = FileManager.default
        try manager.createSymbolicLink(
            at: item.appending(path: "folder"), withDestinationURL: precious.deletingLastPathComponent())
        try manager.createSymbolicLink(at: item.appending(path: "file"), withDestinationURL: precious)
        try manager.createSymbolicLink(at: nested.appending(path: "home"), withDestinationURL: fixture.home)
        let run = await fixture.executor([StubRule(id: "scratch")], purge: true).apply(
            TidyPlan(findings: [try fixture.finding(item, rule: "scratch")], created: Date()),
            trigger: .manual, context: fixture.context())
        #expect(run.entries.map(\.state) == [.deleted])
        await Purger.shared.drained()
        #expect(!exists(item) && !exists(purgeFolder(fixture).appending(path: run.id)))
        #expect(try String(contentsOf: precious, encoding: .utf8) == "fixture")
        #expect(exists(fixture.home.appending(path: "keep")))
    }

    @Test(.timeLimit(.minutes(3))) func aMountPointInsideThePurgeFolderIsNeverEnteredOrCountedAsFreed()
        async throws
    {
        let fixture = try TidyFixture()
        let root = try fixture.folder("support/Purge")
        #expect(chmod(root.path, 0o700) == 0)
        let run = TidyRun(id: TidyExecutor.newID(), trigger: .manual, started: Date())
        let item = TidyExecutor.newID()
        let local = try fixture.file("support/Purge/\(run.id)/\(item)/local.o")
        let mount = try fixture.folder("support/Purge/\(run.id)/\(item)/volume")
        let journal = TidyJournal(directory: fixture.support)
        try await journal.begin(run)
        try await journal.record(
            TidyEntry(
                id: item, run: run.id, rule: "scratch",
                original: fixture.home.appending(path: "scratch/x").path,
                trashed: nil, bytes: 8192, date: Date(), state: .deleted, restore: nil, freeable: 8192),
            identity: nil, unattended: false)
        let image = fixture.root.appending(path: "volume.dmg")
        try Self.hdiutil([
            "create", "-size", "4m", "-fs", "APFS", "-volname", "mutx-purge-test", "-layout", "NONE", "-quiet",
            image.path,
        ])
        try Self.hdiutil([
            "attach", "-nobrowse", "-noverify", "-noautoopen", "-quiet", "-mountpoint", mount.path, image.path,
        ])
        defer { try? Self.hdiutil(["detach", mount.path, "-force", "-quiet"]) }
        let inside = mount.appending(path: "kept.txt")
        try Data("on another volume".utf8).write(to: inside)
        var outer = stat()
        var volume = stat()
        #expect(
            lstat(root.path, &outer) == 0 && lstat(mount.path, &volume) == 0 && outer.st_dev != volume.st_dev)

        let executor = fixture.executor([StubRule(id: "scratch")], purge: true)
        await executor.reconcile()
        await Purger.shared.drained()

        #expect(!exists(local))
        #expect(try String(contentsOf: inside, encoding: .utf8) == "on another volume")
        // The volume stayed, so the item isn't gone and its space isn't counted.
        let receipt = try #require(await journal.runs().first { $0.id == run.id })
        #expect(receipt.entries.map(\.state) == [.retained])
        #expect(receipt.deleted == 0 && receipt.retained == 1)
        #expect(await journal.reclaimed(since: .distantPast) == 0)
        // A report made when the run returned is corrected the same way.
        var returned = receipt
        returned.entries[0].state = .deleted
        let settled = await TidyEngine.settled(returned, journal: journal)
        #expect(settled.entries.map(\.state) == [.retained] && settled.deleted == 0)

        // Once the volume is gone, the next launch finishes the job.
        try Self.hdiutil(["detach", mount.path, "-force", "-quiet"])
        await executor.reconcile()
        await Purger.shared.drained()
        let retried = try #require(await journal.runs().first { $0.id == run.id })
        #expect(retried.entries.map(\.state) == [.deleted] && retried.deleted == 8192)
        #expect(!exists(root.appending(path: run.id)))
    }

    @Test func anItemMUTXRefusedAfterMovingItIsNeverDeleted() async throws {
        let fixture = try TidyFixture()
        let swapped = try fixture.file("home/scratch/swapped.tmp")
        let other = try fixture.file("home/scratch/other.tmp")
        let replacement = try fixture.file("home/elsewhere/replacement/precious.txt")
            .deletingLastPathComponent()
        let away = fixture.root.appending(path: "away")
        var executor = fixture.executor([StubRule(id: "scratch")], purge: true)
        // Something else takes the item's place just as it moves, then putting it back and Trash both fail.
        executor.rename = { from, name, to, newName in
            if newName == swapped.lastPathComponent {
                errno = EEXIST
                return -1
            }
            guard renameatx_np(from, name, to, newName, UInt32(RENAME_EXCL)) == 0 else { return -1 }
            if name == swapped.lastPathComponent {
                #expect(renameat(to, newName, AT_FDCWD, away.path) == 0)
                #expect(renameat(AT_FDCWD, replacement.path, to, newName) == 0)
            }
            return 0
        }
        executor.trash = { _ in throw Failure("Trash is unavailable.") }

        let run = await executor.apply(
            TidyPlan(
                findings: [
                    try fixture.finding(swapped, rule: "scratch"), try fixture.finding(other, rule: "scratch"),
                ],
                created: Date()), trigger: .manual, context: fixture.context())

        #expect(run.entries.map(\.original) == [other.path] && run.entries.map(\.state) == [.deleted])
        let reason = try #require(run.skipped.first?.reason)
        #expect(run.skipped.count == 1 && reason.contains("won’t delete"))
        let folder = purgeFolder(fixture).appending(path: run.id, directoryHint: .isDirectory)
        await Purger.shared.drained()
        // The next launch empties leftovers too. Neither deletes what the journal doesn't record as deleted.
        await executor.reconcile()
        await Purger.shared.drained()

        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(left.count == 1 && !run.entries.contains { $0.id == left.first })
        let kept = folder.appending(path: try #require(left.first)).appending(path: "precious.txt")
        #expect(try String(contentsOf: kept, encoding: .utf8) == "fixture")
        #expect(reason.contains(folder.appending(path: try #require(left.first)).path))
        #expect(exists(away) && !exists(other))
        let journal = TidyJournal(directory: fixture.support)
        #expect(await journal.purgeable(run: run.id) == Set(run.entries.map(\.id)))
    }

    @Test func interruptedDeletionsAreFinishedAtTheNextLaunchAndNothingUnrecordedIsDeleted() async throws {
        let fixture = try TidyFixture()
        let item = try fixture.file("home/scratch/crash/a.log").deletingLastPathComponent()
        let spot = try #require(TidyJournal.Spot(item))
        let journal = TidyJournal(directory: fixture.support)
        let run = TidyRun(id: TidyExecutor.newID(), trigger: .manual, started: Date())
        try await journal.begin(run)
        let id = TidyExecutor.newID()
        let bin = try #require(PurgeFolder(url: purgeFolder(fixture)).open(run: run.id, device: spot.device))
        close(bin.fd)
        let destination = bin.url.appending(path: id)
        try await journal.intend(
            .init(
                id: id, run: run.id, finding: "crash", rule: "scratch", bytes: 4096, unattended: false,
                target: spot, purge: destination.path))
        // MUTX quit after the rename, before it recorded the item or emptied the folder.
        #expect(rename(item.path, destination.path) == 0)
        // A run folder the journal has no deleted entries for, and something MUTX never puts there.
        let older = try fixture.file("support/Purge/\(TidyExecutor.newID())/\(TidyExecutor.newID())/b.log")
        let stray = try fixture.file("support/Purge/notes.txt")

        await fixture.executor([StubRule(id: "scratch")], purge: true).reconcile()
        await Purger.shared.drained()

        let entries = try #require(await journal.runs().first { $0.id == run.id }).entries
        #expect(entries.map(\.state) == [.deleted] && entries.first?.original == item.path)
        #expect(!exists(destination) && !exists(bin.url))
        #expect(exists(older) && exists(stray))
    }

    private static func hdiutil(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure("hdiutil \(arguments[0]) exited with status \(process.terminationStatus).")
        }
    }
}
