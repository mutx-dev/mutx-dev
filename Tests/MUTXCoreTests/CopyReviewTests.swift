import Darwin
import Foundation
import Testing
import os

@testable import MUTXCore

@Suite(.attended) struct CopyReviewTests {
    private let rule = CopyReviewRule()

    private func home() throws -> TidyFixture {
        let f = try TidyFixture()
        _ = try f.file("home/Library/Safari/Bookmarks.plist", "")
        return f
    }

    @Test func metadataOnlyPairsKeepOneOriginalAcrossFoldersEvenWhenContentsDiffer() async throws {
        let f = try home()
        let kept = try f.file("home/Movies/Trips/Rome.mov", "abcd")
        let variants = try [
            "Downloads/Rome.mov", "Downloads/Rome (1).mov", "Movies/Trips/Rome copy.mov",
            "Movies/Trips/Rome copy 2.mov", "Downloads/From camera/Rome 2.mov",
        ].map { try f.file("home/" + $0, "wxyz") }
        _ = try f.file("home/Downloads/Rome (3).mov", "different length")
        _ = try f.file("home/Downloads/Rome (1) (2).mov", "abcd")
        _ = try f.file("home/Downloads/Paris.mov", "abcd")
        let context = f.context()
        let review = await SpaceReview.copies(context)
        #expect(review.problems.isEmpty)
        #expect(Set(review.items.map(\.url.path)) == Set(variants.map(\.path)))
        #expect(
            review.items.allSatisfy {
                $0.compareWith?.path == kept.path && $0.detail.contains("Possible match by name and size")
                    && $0.groups.isEmpty
            })
        #expect(review.findings.count == variants.count)
        #expect(review.findings.allSatisfy { $0.rule == rule.id && $0.action.kind == .trash })
        let again = await SpaceReview.copies(context)
        #expect(review.findings.map(\.action) == again.findings.map(\.action))
        let possible = try #require(review.items.first)
        let different = try await review.compare(possible, in: context)
        #expect(!different.equal)
        let candidate = try #require(possible.finding)
        let attempted = await review.comparing([different]).apply(
            [candidate.id],
            created: context.now, in: context, executor: f.executor([rule]))
        #expect(attempted.entries.isEmpty && !attempted.skipped.isEmpty)
        for finding in review.findings {
            #expect(try rule.retained(finding, in: context).path == kept.path)
            #expect(!finding.action.arguments.contains { $0.contains(f.home.path) })
            let paths = rule.activityTargets(for: finding, in: context).map(\.path)
            #expect(paths.contains(kept.path) && paths.contains(kept.deletingLastPathComponent().path))
        }
        #expect(try await rule.findings(in: context).isEmpty)
        #expect(!TidyEngine.rules.contains { $0.id == rule.id })
        #expect(rule.safety == .irreplaceable && rule.defaultMode == .review && !rule.permitsAutomatic)
    }

    @Test func aCopyInDocumentsAlwaysStays() async throws {
        let f = try home()
        let kept = try f.file("home/Documents/Jumps/Exit (1).mov", "abcd")
        let copy = try f.file("home/Downloads/Exit.mov", "abcd")
        _ = try f.file("home/Documents/Jumps/Old/Exit.mov", "abcd")
        let context = f.context()
        let review = await SpaceReview.copies(context)
        #expect(review.items.map(\.url.path) == [copy.path])
        let stays = try #require(review.items.first?.compareWith)
        #expect(stays.path.hasPrefix(f.home.path + "/Documents/"))
        #expect(FileManager.default.fileExists(atPath: kept.path))
        let finding = try #require(review.findings.first)
        #expect(try rule.retained(finding, in: context).path == stays.path)
        let item = try #require(review.items.first)
        let result = try await review.compare(item, in: context)
        #expect(result.equal)
        let run = await review.comparing([result]).apply(
            [finding.id], created: context.now, in: context, executor: f.executor([rule]))
        #expect(run.entries.count == 1, "\(run.skipped)")
        #expect(FileManager.default.fileExists(atPath: stays.path))
        #expect(!FileManager.default.fileExists(atPath: copy.path))
    }

    @Test func largeFilesOfOneTypeAndExactSizeArePossibleCopiesUnderAnotherName() async throws {
        let f = try home()
        let length = UInt64(CopyReviewRule.renamedMinimum) + 1
        // One written byte keeps the file allocated; the rest stays sparse, so the fixture stays small on disk.
        func sized(_ path: String, _ size: UInt64) throws -> URL {
            let url = try f.file("home/" + path, "")
            let handle = try FileHandle(forWritingTo: url)
            try handle.write(contentsOf: Data([1]))
            try handle.truncate(atOffset: size)
            try handle.close()
            return url
        }
        let kept = try sized("Movies/Trip/Final cut.mov", length)
        let renamed = try sized("Downloads/export-2.mov", length)
        _ = try sized("Downloads/other type.mp4", length)
        _ = try sized("Pictures/Prints/small.png", 4096)
        _ = try sized("Pictures/Prints/another.png", 4096)
        let context = f.context()
        let review = await SpaceReview.copies(context)
        #expect(review.problems.isEmpty)
        #expect(review.items.map(\.url.path) == [renamed.path])
        let item = try #require(review.items.first)
        #expect(item.compareWith?.path == kept.path && item.detail.contains("under another name"))
        let finding = try #require(item.finding)
        #expect(try rule.retained(finding, in: context).path == kept.path)
        let result = try await review.compare(item, in: context)
        #expect(result.equal)
        let run = await review.comparing([result]).apply(
            [finding.id], created: context.now, in: context, executor: f.executor([rule]))
        #expect(run.entries.count == 1 && run.skipped.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: renamed.path))
        #expect(FileManager.default.fileExists(atPath: kept.path))
    }

    @Test func relatedDownloadsNeverFollowLinksOrPromoteUnknownArchivesToCleanup() async throws {
        let f = try home()
        _ = try f.file("home/Downloads/Data.zip", "abc")
        _ = try f.file("home/Downloads/Data (1).zip", "abc")
        let real = try f.file("home/Downloads/Audio.mp3", "abc")
        try FileManager.default.linkItem(at: real, to: f.home.appending(path: "Downloads/Audio 2.mp3"))
        let other = try f.file("home/elsewhere.mov", "abc")
        try FileManager.default.createSymbolicLink(
            at: f.home.appending(path: "Downloads/Film.mov"), withDestinationURL: other)
        _ = try f.file("home/Downloads/Film copy.mov", "abc")
        let review = await SpaceReview.copies(f.context())
        #expect(review.items.map(\.title) == ["Data (1).zip"])
        #expect(review.items.first?.compareWith?.lastPathComponent == "Data.zip")
        #expect(review.findings.isEmpty)
        #expect(DownloadNames.original(of: f.home.appending(path: "Movie (1) (2).mp4")) == nil)
    }

    @Test func acceptsIndividualMediaAndInstallerFilesAndSkipsOtherData() async throws {
        let f = try home()
        let accepted = [
            "Pictures/Prints/Photo.jpg", "Music/Albums/Artist/Track.flac", "Downloads/Setup.pkg",
            "Downloads/Install Example.dmg", "Downloads/Xcode.xip",
        ]
        let excluded = [
            "Downloads/Personal.dmg", "Downloads/Letter.pdf", "Downloads/Key.pem", "Downloads/credentials.zip",
            "Downloads/Backup/Track.mp3", "Downloads/secret.png", "Music/Music/Media/Track.mp3",
            "Music/PIONEER/Track.mp3", "Movies/TV/Film.mp4", "Pictures/Family.photoslibrary/Private.jpg",
            "Pictures/Store.app/Cover.png", "Movies/.hidden/Film.mkv", "Pictures/Private.nosync/Photo.jpg",
            "Library/Files/Track.mp3", "Documents/Records/Video.mov", "Desktop/Film.mp4",
            "Downloads/Projects/Tools/Asset.png", "Downloads/Archive-2025/Audio.flac",
            "Movies/Local/Production/Shot.mov", "Pictures/Exports/Image.png", "Music/Demos/Take.wav",
        ]
        for path in accepted + excluded {
            let url = try f.file("home/" + path)
            let stem = url.deletingPathExtension().lastPathComponent
            _ = try f.file(
                "home/" + (path as NSString).deletingLastPathComponent + "/" + stem + " copy."
                    + url.pathExtension)
        }
        _ = try f.file("home/Movies/Local/Production/.git/HEAD")
        _ = try f.file("home/Pictures/Exports/package.json")
        _ = try f.file("home/Music/Demos/.mutx-keep")
        let review = await SpaceReview.copies(f.context())
        #expect(
            Set(review.items.compactMap { $0.compareWith?.path })
                == Set(accepted.map { f.home.path + "/" + $0 }))
        #expect(review.findings.count == accepted.count)
        for finding in review.findings { try await rule.revalidate(finding, in: f.context()) }
    }

    @Test func checksBothMembersAndTheirCollectionsAgainstFreshActivityAndPolicy() async throws {
        let f = try home()
        let kept = try f.file("home/Music/Albums/A/Track.mp3")
        let copy = try f.file("home/Downloads/Mixes/B/Track copy.mp3")
        let review = await SpaceReview.copies(f.context())
        let finding = try #require(review.findings.first)
        let targets = rule.activityTargets(for: finding, in: f.context())
        #expect(
            Set(targets.map(\.path))
                == Set([kept.path, copy.path, f.home.path + "/Music/Albums", f.home.path + "/Downloads/Mixes"]))
        for url in [kept, copy] {
            var policy = f.policy
            policy.protect(url)
            #expect(await SpaceReview.copies(f.context(policy: policy)).items.isEmpty)
            #expect(throws: Failure.self) { try rule.retained(finding, in: f.context(policy: policy)) }
            let project = TidyContext(
                home: f.home, temporary: f.root, now: Date(), liveness: f.context().liveness,
                policy: f.policy, projectFolders: [url.deletingLastPathComponent()])
            #expect(await SpaceReview.copies(project).items.isEmpty)
            #expect(throws: Failure.self) { try rule.retained(finding, in: project) }
        }
        var activity = targets.map {
            Liveness(holders: [.init(pid: 7, name: "Player", path: $0.path)], programs: [], complete: true)
        }
        activity.append(.init(holders: [], programs: [], complete: false))
        activity.append(.init(holders: [], programs: [], complete: true, bollardProblem: "Unavailable"))
        for live in activity {
            #expect(await SpaceReview.copies(f.context(liveness: live)).items.isEmpty)
            #expect(throws: Failure.self) { try rule.retained(finding, in: f.context(liveness: live)) }
        }
        var policy = f.policy
        policy.modes[rule.id] = .off
        #expect(await SpaceReview.copies(f.context(policy: policy)).items.isEmpty)
        #expect(throws: Failure.self) { try rule.retained(finding, in: f.context(policy: policy)) }
    }

    @Test func rechecksTargetAndRetainedFingerprintsEvenAfterEqualLengthReplacements() async throws {
        let f = try home()
        let kept = try f.file("home/Movies/Master.mov", "aaaa")
        let copy = try f.file("home/Movies/Master copy.mov", "bbbb")
        let before = await SpaceReview.copies(f.context())
        let finding = try #require(before.findings.first)
        try "cccc".write(to: kept, atomically: true, encoding: .utf8)
        await #expect(throws: Failure.self) { try await rule.revalidate(finding, in: f.context()) }
        let replaced = await SpaceReview.copies(f.context())
        let fresh = try #require(replaced.findings.first)
        #expect(fresh.action != finding.action && fresh.fingerprint == finding.fingerprint)
        try "dddd".write(to: copy, atomically: true, encoding: .utf8)
        await #expect(throws: Failure.self) { try await rule.revalidate(fresh, in: f.context()) }
        let latest = await SpaceReview.copies(f.context())
        let valid = try #require(latest.findings.first)
        try FileManager.default.removeItem(at: kept)
        await #expect(throws: Failure.self) { try await rule.revalidate(valid, in: f.context()) }
        #expect(await SpaceReview.copies(f.context()).items.isEmpty)
        #expect(FileManager.default.fileExists(atPath: copy.path))
    }

    @Test func rejectsNewProjectMarkersLinksAndExchangedAncestors() async throws {
        let f = try home()
        let kept = try f.file("home/Pictures/Album/Original/Photo.png")
        let copy = try f.file("home/Downloads/Imports/Photo (1).png")
        let before = await SpaceReview.copies(f.context())
        let finding = try #require(before.findings.first)
        let fm = FileManager.default
        for path in [
            "home/Downloads/Imports/.mutx-keep", "home/Pictures/Album/Project.xcodeproj",
            "home/Pictures/Album/Original/.git",
        ] {
            let marker = try f.file(path)
            #expect(throws: Failure.self) { try rule.retained(finding, in: f.context()) }
            try fm.removeItem(at: marker)
        }
        let old = try f.folder("home/Pictures/Album")
        let moved = f.root.appending(path: "elsewhere")
        try fm.moveItem(at: old, to: moved)
        try fm.createSymbolicLink(at: old, withDestinationURL: moved)
        #expect(await SpaceReview.copies(f.context()).items.isEmpty)
        #expect(throws: Failure.self) { try rule.retained(finding, in: f.context()) }
        try fm.removeItem(at: old)
        _ = try f.folder("home/Pictures/Album")
        try fm.moveItem(at: moved.appending(path: "Original"), to: old.appending(path: "Original"))
        try Fingerprint.verify(copy, finding.fingerprint)
        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(throws: Failure.self) { try rule.retained(finding, in: f.context()) }
        let fresh = await SpaceReview.copies(f.context())
        let selected = try #require(fresh.findings.first)
        try fm.linkItem(at: kept, to: f.root.appending(path: "other-link"))
        #expect(await SpaceReview.copies(f.context()).items.isEmpty)
        #expect(throws: Failure.self) { try rule.retained(selected, in: f.context()) }
    }

    @Test func rejectsForgedPathsActionsAndCancelledScans() async throws {
        let f = try home()
        let original = try f.file("home/Downloads/Clip.mov")
        let copy = try f.file("home/Downloads/Clip (1).mov")
        _ = try f.file("home/Documents/Clip.mov", "different length")
        let review = await SpaceReview.copies(f.context())
        let selected = try #require(review.findings.first)
        func forged(path: String? = nil, action: TidyAction? = nil) -> TidyFinding {
            TidyFinding(
                rule: rule.id, path: path ?? selected.path, title: selected.title, detail: selected.detail,
                bytes: selected.bytes, lastActivity: selected.lastActivity, owner: selected.owner,
                action: action ?? selected.action, fingerprint: selected.fingerprint)
        }
        for path in [
            "Downloads/../Documents/Clip.mov", "/Downloads/Clip.mov",
            "Downloads//Clip.mov", "Downloads/.private/Clip.mov", "Downloads/Clip.mov\0.other", "Downloads",
        ] {
            let fake = forged(action: .init(.trash, [path] + selected.action.arguments.dropFirst()))
            #expect(rule.activityTargets(for: fake, in: f.context()).isEmpty)
            #expect(throws: Failure.self) { try rule.retained(fake, in: f.context()) }
            #expect(throws: Failure.self) {
                try rule.retained(forged(path: f.home.path + "/" + path), in: f.context())
            }
        }
        // A file in Documents can stay as the original but never be the one that moves.
        let documents = forged(path: f.home.path + "/Documents/Clip.mov")
        #expect(rule.activityTargets(for: documents, in: f.context()).isEmpty)
        for fake in [
            documents, forged(path: original.path), forged(action: .report), forged(action: .trash),
            forged(action: .init(.trash, ["Downloads/Clip.mov", "unverified"])),
        ] {
            #expect(throws: Failure.self) { try rule.retained(fake, in: f.context()) }
        }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await SpaceReview.copies(f.context())
        }
        #expect(await task.value.items.isEmpty)
        #expect(FileManager.default.fileExists(atPath: copy.path))
    }

    @Test func skipsHiddenExecutableAndOverlyDeepFilesWithoutDisclosingTheirNames() async throws {
        let f = try home()
        let deep = "home/Pictures/" + String(repeating: "PrivateName/", count: 18)
        _ = try f.file(deep + "File.png")
        _ = try f.file(deep + "File copy.png")
        _ = try f.file("home/Movies/Normal.mov")
        let hidden = try f.file("home/Movies/Normal copy.mov")
        let executable = try f.file("home/Movies/Normal (2).mov")
        try #require(chflags(hidden.path, UInt32(UF_HIDDEN)) == 0)
        try #require(chmod(executable.path, 0o700) == 0)
        let review = await SpaceReview.copies(f.context())
        #expect(review.items.isEmpty && !review.problems.isEmpty)
        #expect(review.problems.allSatisfy { !$0.contains("PrivateName") && !$0.contains(f.home.path) })
    }

    @Test func onlyConfirmedCopiesMoveToFixtureTrashAndRemainRecoverable() async throws {
        let f = try home()
        let kept = try f.file("home/Movies/Film.mov")
        let first = try f.file("home/Movies/Film copy.mov")
        let second = try f.file("home/Movies/Film (1).mov")
        let unselected = try f.file("home/Movies/Film 3.mov")
        let context = f.context()
        let review = await SpaceReview.copies(context)
        let selection = Set(review.findings.filter { $0.path != unselected.path }.map(\.id))
        try #require(selection.count == 2)
        let executor = f.executor([rule])
        let premature = await review.apply(selection, created: context.now, in: context, executor: executor)
        #expect(premature.entries.isEmpty && !premature.skipped.isEmpty)
        var verified = [SpaceReview.Comparison]()
        for item in review.items where item.url.path != unselected.path {
            verified.append(try await review.compare(item, in: context))
        }
        try #require(verified.count == 2 && verified.allSatisfy(\.equal))
        let confirmed = review.comparing(verified)
        let plan = TidyPlan(findings: review.findings, created: context.now)
        for trigger in [TidyTrigger.cli, .mcp, .scheduled, .hook] {
            try executor.approve(plan, until: Date().addingTimeInterval(60))
            let run = await executor.apply(plan, trigger: trigger, context: context)
            #expect(run.entries.isEmpty && run.skipped.count == plan.findings.count)
        }
        let active = Liveness.Holder(pid: 42, name: "Viewer", path: kept.path)
        var busy = f.executor([rule])
        let firstCensus = OSAllocatedUnfairLock(initialState: true)
        busy.census = { _ in
            let initial = firstCensus.withLock { initial in
                defer { initial = false }
                return initial
            }
            return Liveness(holders: initial ? [] : [active], programs: [], complete: true)
        }
        let blocked = await confirmed.apply(
            selection, created: context.now, in: context, executor: busy)
        #expect(blocked.entries.isEmpty && blocked.skipped.count == 2)
        let run = await confirmed.apply(selection, created: context.now, in: context, executor: executor)
        #expect(Set(run.entries.map(\.original)) == [first.path, second.path])
        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(FileManager.default.fileExists(atPath: unselected.path))
        for entry in run.entries {
            #expect(entry.trashed?.hasPrefix(f.trash.path + "/") == true)
            try await TidyJournal(directory: f.support).restore(entry)
            #expect(FileManager.default.fileExists(atPath: entry.original))
        }
    }
}
