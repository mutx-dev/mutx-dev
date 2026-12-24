import Darwin
import Foundation
import Testing

@testable import MUTXCore

@Suite(.attended) struct SpaceReviewTests {
    private let rule = PersonalMediaRule(minimumBytes: 1)

    /// A disposable home with a successful local access probe. No system libraries, media or cloud services.
    private func home() throws -> TidyFixture {
        let f = try TidyFixture()
        _ = try f.file("home/Library/Safari/Bookmarks.plist", "")
        return f
    }

    private func review(_ fixture: TidyFixture, policy: TidyPolicy? = nil, holders: [Liveness.Holder] = [])
        async -> SpaceReview
    {
        let live = Liveness(holders: holders, programs: [], complete: true)
        return await SpaceReview.scan(fixture.context(liveness: live, policy: policy), minimumBytes: 1)
    }

    @Test func managedAttachmentSizesAreSuggestionsOnlyAndNeverFollowLinkedParents() async throws {
        let f = try home()
        _ = try f.file("home/Library/Messages/Attachments/99/hidden-title.mov", "abc")
        _ = try f.file("home/Library/Containers/com.apple.mail/Data/Library/Mail Downloads/report.pdf", "abc")
        let outside = try f.file("home/Outside/Accounts/mail.emlx", "abc").deletingLastPathComponent()
        try FileManager.default.createSymbolicLink(
            at: f.home.appending(path: "Library/Mail"), withDestinationURL: outside)
        let result = await review(f)
        #expect(Set(result.items.map(\.title)) == ["Messages attachments", "Mail downloads"])
        #expect(result.findings.isEmpty)
        #expect(!result.items.contains { $0.detail.contains("hidden-title") })
    }

    @Test func groupsSeasonsAndDJMusicWithoutOfferingLibrariesOrCloudDownloads() async throws {
        let f = try home()
        let paths = [
            "Movies/Series/Season 1/Episode 1.mkv", "Movies/Series/Season 1/Episode 1.srt",
            "Movies/Series/Season 2/Episode 1.mp4", "Music/DJ Music/Set 1/Track.flac",
            "Music/DJ Music/Set 2/Track.AIFF", "Music/DJ Music/.DS_Store",
            "Music/Playlist/Track.mp3", "Music/Playlist/Mix.m3u", "Music/Music/Media/Track.mp3",
            "Music/Local.musiclibrary/Music Library.musicdb", "Pictures/Screenshots/Capture.png",
            "Pictures/Family.photoslibrary/originals/private.jpg", "Movies/Screen Recording.mov",
            "Downloads/Setup.pkg", "Downloads/Personal.dmg", "Downloads/Installer.app/MacOS/Installer",
            "Downloads/Mixed/Movie.mpg", "Downloads/Mixed/notes.md", "Downloads/Archive.zip",
            "Library/Mobile Documents/com~apple~CloudDocs/Downloads/Cloud.mov",
            "Library/Mobile Documents/com~apple~CloudDocs/Downloads/Temp.nosync/untouched.mov",
            "Documents/Personal/notes.md", "Desktop/Screen Recording 2026.mov", "Screen Recordings/direct.mov",
        ]
        for path in paths { _ = try f.file("home/" + path) }
        let scope = DiskIndexScope(root: f.home, fullDiskAccess: true)
        let index = try DiskIndex.build(scope, volume: "", cursor: 0, created: Date())
        let result = await DiskIndex.$current.withValue(index) { await review(f) }
        #expect(result.problems.isEmpty)
        let items = Dictionary(uniqueKeysWithValues: result.items.map { ($0.title, $0) })
        #expect(items["Family.photoslibrary"]?.detail.contains("iCloud Photos") == true)
        #expect(items["iCloud Downloads"]?.detail.contains("Remove Download") == true)
        #expect(items["Personal"]?.detail.contains("iCloud Drive") == true)
        #expect(items["DJ Music"]?.detail.contains("playlist") == true)
        #expect(items["Series"]?.detail.contains("iCloud Drive") == true)
        #expect(result.items.map(\.bytes) == result.items.map(\.bytes).sorted(by: >))
        #expect(
            Set(items.keys) == [
                "Series", "DJ Music", "Playlist", "Music", "Local.musiclibrary", "Screenshots",
                "Family.photoslibrary", "Screen Recording.mov", "Setup.pkg", "Personal.dmg", "Installer.app",
                "Mixed", "Archive.zip", "iCloud Downloads", "Personal", "Screen Recording 2026.mov",
                "Screen Recordings",
            ])
        let candidates = result.items.compactMap(\.finding)
        #expect(
            Set(candidates.map(\.title)) == [
                "Series", "DJ Music", "Screenshots", "Screen Recording.mov", "Setup.pkg", "Screen Recordings",
            ])
        for item in candidates {
            #expect(item.rule == rule.id && item.action.kind == .trash && item.action.arguments.count == 1)
            #expect(!item.action.arguments[0].contains(f.home.path))
            try await rule.revalidate(item, in: f.context())
        }
        #expect(await SpaceReview.scan(f.context()).items.isEmpty)
        #expect(try await rule.findings(in: f.context()).isEmpty)
        #expect(rule.defaultMode == .review && rule.safety == .irreplaceable && rule.defaultHours == 0)
        #expect(!TidyEngine.rules.contains { $0.id == rule.id })
    }

    @Test func archivesAndDiskImagesLeftInDownloadsBecomeChoicesAfterNinetyDays() async throws {
        let f = try home()
        for path in [
            "Downloads/Example.dmg", "Downloads/dataset.zip", "Downloads/Letter.pdf",
            "Downloads/Install Tool.dmg",
            "Movies/clip.zip",
        ] {
            _ = try f.file("home/" + path)
        }
        let live = Liveness(holders: [], programs: [], complete: true)
        let fresh = await review(f)
        #expect(Set(fresh.findings.map(\.title)) == ["Install Tool.dmg"])
        let example = fresh.items.first { $0.title == "Example.dmg" }
        #expect(example?.detail.contains("Archive or disk image") == true)
        let later = TidyContext(
            home: f.home, temporary: f.root, now: Date().addingTimeInterval(91 * 86_400), liveness: live,
            policy: f.policy, projectFolders: [])
        let old = await SpaceReview.scan(later, minimumBytes: 1)
        #expect(Set(old.findings.map(\.title)) == ["Example.dmg", "dataset.zip", "Install Tool.dmg"])
        for finding in old.findings {
            #expect(finding.rule == rule.id && finding.action.kind == .trash)
            try await rule.revalidate(finding, in: later)
        }
        #expect(MediaKind.download("Backup.tar.gz"))
        #expect(!MediaKind.download(".zip") && !MediaKind.download("notes"))
    }

    @Test func unpackedArchivesAndInstallersOfInstalledAppsNeedNoWait() async throws {
        let f = try home()
        for path in ["Downloads/photos.zip", "Downloads/Lumen Studio-2.1.dmg", "Downloads/other.zip"] {
            _ = try f.file("home/" + path)
        }
        _ = try f.file("home/Downloads/photos/a.txt")
        _ = try f.folder("home/Applications/Lumen Studio.app")
        let found = await review(f)
        #expect(Set(found.findings.map(\.title)) == ["photos.zip", "Lumen Studio-2.1.dmg"])
        #expect(found.items.first { $0.title == "photos.zip" }?.detail.contains("Already unpacked") == true)
        #expect(
            found.items.first { $0.title == "Lumen Studio-2.1.dmg" }?.detail.contains(
                "Lumen Studio is already installed") == true)
    }

    @Test func finderMetadataIsAllowedButOtherHiddenFilesAndIncompleteLivenessStillBlockRemoval() async throws {
        let f = try home()
        let episode = try f.file("home/Movies/Series/Season 1/Episode.mkv")
        let store = try f.file("home/Movies/Series/.DS_Store")
        try #require(chflags(store.path, UInt32(UF_HIDDEN)) == 0)
        let reviewable = await review(f)
        let item = try #require(reviewable.items.first)
        let whole = try #require(item.finding)
        #expect(item.groups.isEmpty && reviewable.findings.map(\.title) == ["Series"])
        try await rule.revalidate(whole, in: f.context())
        let incomplete = Liveness(holders: [], programs: [], complete: false)
        let unknown = await SpaceReview.scan(f.context(liveness: incomplete), minimumBytes: 1)
        #expect(unknown.findings.isEmpty)
        #expect(unknown.items.first?.detail.contains("process") == true)
        let failed = Liveness(holders: [], programs: [], complete: true, bollardProblem: "Unavailable")
        let unavailable = await SpaceReview.scan(f.context(liveness: failed), minimumBytes: 1)
        #expect(unavailable.findings.isEmpty)
        #expect(unavailable.items.first?.detail.contains("Bollard") == true)
        await #expect(throws: Failure.self) {
            try await rule.revalidate(whole, in: f.context(liveness: failed))
        }
        try #require(chflags(episode.path, UInt32(UF_HIDDEN)) == 0)
        #expect(await review(f).findings.isEmpty)
        await #expect(throws: Failure.self) { try await rule.revalidate(whole, in: f.context()) }
    }

    @Test func oneMixedCollectionOffersOnlyDisjointAlbumsAndTracksAndLeavesAllOtherData() async throws {
        let f = try home()
        let base = "home/Music/DJ Music/"
        let album = try f.folder(base + "Albums")
        _ = try f.file(base + "Albums/Artist/a.flac")
        _ = try f.file(base + "Albums/Artist/b.aiff")
        let loose = try f.file(base + "Loose/track.wav")
        let kept = try [
            "Loose/library.DAT", "Loose/library.EXT", "Loose/set.m3u8", "Loose/cover.jpg",
            "Loose/.hidden.mp3", "Loose/session.unknown", "PIONEER/export.mp3", "Project/.git/HEAD",
            "Project/Assets/track.flac", "Held/.mutx-keep", "Held/track.flac", "Studio/Foo.xcodeproj/track.mp3",
            "Studio/Assets/original.wav", "Set/Song.als", "Set/Samples/kick.wav",
            "Library.musiclibrary/song.mp3", "Private.nosync/song.mp3", ".Hidden/track.mp3",
        ].map { try f.file(base + $0) }
        let executable = try f.file(base + "Loose/utility.mp3")
        try #require(chmod(executable.path, 0o700) == 0)
        try FileManager.default.createSymbolicLink(
            at: loose.deletingLastPathComponent().appending(path: "link.mp3"), withDestinationURL: loose)
        let context = f.context()
        let result = await SpaceReview.scan(context, minimumBytes: 1)
        let item = try #require(result.items.first)
        #expect(item.finding == nil && item.groups.count == 1)
        let group = try #require(item.groups.first)
        #expect(group.title == "Music in DJ Music" && group.mediaCount == 3)
        #expect(group.bytes == group.findings.reduce(0) { $0 + $1.bytes })
        #expect(group.bytes < item.bytes)
        #expect(result.findings.count == 2)
        #expect(Set(result.findings.compactMap { $0.url?.path }) == [album.path, loose.path])
        for finding in group.findings { try await rule.revalidate(finding, in: f.context()) }
        let run = await result.apply(
            Set(group.findings.map(\.id)), created: context.now, in: context, executor: f.executor([rule]))
        #expect(Set(run.entries.map(\.original)) == [album.path, loose.path])
        #expect(kept.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        #expect(FileManager.default.fileExists(atPath: executable.path))
    }

    @Test func nestedSelectionsRecheckTheEntireAncestryAndMediaContents() async throws {
        let f = try home()
        let root = "home/Music/DJ Sets/"
        _ = try f.file(root + "Master.db")
        _ = try f.file(root + "Tracks/Album/first.flac")
        let loose = try f.file(root + "Loose/two.mp3")
        _ = try f.file(root + "Loose/list.m3u")
        let result = await review(f)
        let folder = try #require(result.findings.first { $0.title == "Tracks" })
        let song = try #require(result.findings.first { $0.title == "two.mp3" })
        let active = Liveness.Holder(pid: 8, name: "Player", path: loose.path)
        #expect(await review(f, holders: [active]).findings.isEmpty)
        _ = try f.file(root + "Loose/Package.swift")
        _ = try f.file(root + "Tracks/Album/new.DAT")
        for old in [folder, song] {
            await #expect(throws: Failure.self) { try await rule.revalidate(old, in: f.context()) }
        }
        let updated = await review(f)
        #expect(updated.findings.map(\.title) == ["first.flac"])
        _ = try f.file(root + ".mutx-keep", "")
        #expect(await review(f).findings.isEmpty)
        let track = try #require(updated.findings.first)
        await #expect(throws: Failure.self) { try await rule.revalidate(track, in: f.context()) }
    }

    @Test func groupsKeepUnrelatedMediaAndNeverExpandIntoDownloadsOrConfiguredProjects() async throws {
        let f = try home()
        let track = try f.file("home/Music/Album/track.mp3")
        _ = try f.file("home/Music/Album/art.jpg")
        let episode = try f.file("home/Movies/Show/Season/episode.mkv")
        _ = try f.file("home/Movies/Show/Season/episode.srt")
        _ = try f.file("home/Movies/Show/notes.md")
        _ = try f.file("home/Downloads/Assorted/footage.mov")
        _ = try f.file("home/Downloads/Assorted/other.mp3")
        let result = await review(f)
        #expect(result.items.compactMap(\.finding).isEmpty)
        #expect(Set(result.items.flatMap(\.groups).map(\.title)) == ["Music in Album", "Videos in Show"])
        #expect(
            Set(result.findings.compactMap { $0.url?.path }) == [
                track.path, episode.deletingLastPathComponent().path,
            ])
        let context = f.context()
        let project = TidyContext(
            home: f.home, temporary: f.root, now: context.now, liveness: context.liveness,
            policy: f.policy, projectFolders: [track.deletingLastPathComponent()])
        let changed = await SpaceReview.scan(project, minimumBytes: 1)
        #expect(changed.findings.map(\.title) == ["Season"])
        let song = try #require(result.findings.first { $0.title == "track.mp3" })
        await #expect(throws: Failure.self) { try await rule.revalidate(song, in: project) }
    }

    @Test func documentsAndCloudAreAdviceOnlyAndNoUnindexedFoldersAreWalked() async throws {
        let f = try home()
        _ = try f.file("home/Documents/report.pdf")
        _ = try f.file("home/Documents/Local/notes.pdf")
        _ = try f.file("home/Documents/Private.nosync/large.pdf")
        _ = try f.file("home/Documents/credentials.json")
        _ = try f.file("home/Library/Mobile Documents/com~apple~CloudDocs/Downloads/Cloud.mov")
        let result = await review(f)
        #expect(result.items.map(\.title) == ["report.pdf"])
        #expect(result.findings.isEmpty)
        let scope = DiskIndexScope(root: f.home, fullDiskAccess: true)
        let index = try DiskIndex.build(scope, volume: "", cursor: 0, created: Date())
        let indexed = await DiskIndex.$current.withValue(index) { await review(f) }
        #expect(Set(indexed.items.map(\.title)) == ["Local", "report.pdf", "iCloud Downloads"])
        #expect(indexed.findings.isEmpty)
    }

    @Test func needsTheExactReviewedMetadataEvenWithTheSameTopDirectoryAndAStaleIndex() async throws {
        let f = try home()
        let track = try f.file("home/DJ Music/Artist/Original.mp3")
        let scope = DiskIndexScope(root: f.home, fullDiskAccess: true)
        let index = try DiskIndex.build(scope, volume: "", cursor: 0, created: Date())
        let before = await review(f)
        let saved = try #require(before.items.first?.finding)
        let parent = try #require(saved.url)
        try await rule.revalidate(saved, in: f.context())
        try FileManager.default.moveItem(
            at: track, to: track.deletingLastPathComponent().appending(path: "Renamed.mp3"))
        try Fingerprint.verify(parent, saved.fingerprint)
        await DiskIndex.$current.withValue(index) {
            await #expect(throws: Failure.self) { try await rule.revalidate(saved, in: f.context()) }
        }
        let after = await review(f)
        let fresh = try #require(after.items.first?.finding)
        #expect(fresh.action != saved.action && fresh.fingerprint == saved.fingerprint)
        var policy = f.policy
        policy.protect(parent.appending(path: "Artist/Renamed.mp3"))
        #expect(await review(f, policy: policy).items.first?.finding == nil)
        await #expect(throws: Failure.self) { try await rule.revalidate(fresh, in: f.context(policy: policy)) }
        let live = Liveness.Holder(
            pid: 8, name: "Player", path: parent.appending(path: "Artist/Renamed.mp3").path)
        #expect(await review(f, holders: [live]).items.first?.finding == nil)
        let unknown = Liveness(holders: [], programs: [], complete: false)
        await #expect(throws: Failure.self) {
            try await rule.revalidate(fresh, in: f.context(liveness: unknown))
        }
        _ = try f.file("home/DJ Music/Artist/.env.local", "")
        #expect(await review(f).items.first?.finding == nil)
        await #expect(throws: Failure.self) { try await rule.revalidate(fresh, in: f.context()) }
    }

    @Test func doesNotFollowLinksOfferPartialFoldersOrLeakPrivateNamesInProblems() async throws {
        let f = try home()
        let outside = try f.file("home/Documents/outside.mp4")
        let inside = try f.file("home/Movies/Series/a.mp4")
        let manager = FileManager.default
        try manager.createSymbolicLink(
            at: f.home.appending(path: "Movies/shortcut.mov"), withDestinationURL: outside)
        try manager.createSymbolicLink(
            at: inside.deletingLastPathComponent().appending(path: "other.mov"), withDestinationURL: outside)
        _ = try f.file("home/Movies/Keep/clip.mov")
        _ = try f.file("home/Movies/Keep/.mutx-keep", "")
        _ = try f.file("home/Movies/Mixed/episode.mov")
        _ = try f.file("home/Movies/Mixed/.secret")
        _ = try f.file("home/Movies/Subtitles/text.srt")
        _ = try f.file("home/Movies/Shared/readme.mov")
        try manager.linkItem(at: outside, to: f.home.appending(path: "Movies/Shared/movie.mov"))
        let denied = try f.folder("home/Movies/PrivateName")
        try #require(chmod(denied.path, 0) == 0)
        defer { chmod(denied.path, 0o700) }
        let result = await review(f)
        #expect(result.items.compactMap(\.finding).isEmpty)
        #expect(!result.items.contains { $0.title == "shortcut.mov" || $0.title == "outside.mp4" })
        #expect(!result.problems.isEmpty)
        #expect(result.problems.allSatisfy { !$0.contains("PrivateName") && !$0.contains(f.home.path) })
    }

    @Test func onlyTheConfirmedItemMovesToTheFixtureTrashAndUndoRestoresIt() async throws {
        let f = try home()
        let movie = try f.file("home/Movies/Season/episode.mp4")
        let track = try f.file("home/Music/keep.flac")
        let context = f.context()
        let result = await SpaceReview.scan(context, minimumBytes: 1)
        let season = try #require(result.items.first { $0.title == "Season" }?.finding)
        let executor = f.executor([rule])
        let invalid = await result.apply(
            [season.id, "unreviewed"], created: context.now, in: context, executor: executor)
        #expect(invalid.entries.isEmpty && !invalid.skipped.isEmpty)
        #expect(FileManager.default.fileExists(atPath: movie.path))
        let confirmed = await result.apply(
            [season.id], created: context.now, in: context, executor: executor)
        #expect(confirmed.entries.map(\.original) == [movie.deletingLastPathComponent().path])
        #expect(!FileManager.default.fileExists(atPath: movie.path))
        #expect(FileManager.default.fileExists(atPath: track.path))
        let entry = try #require(confirmed.entries.first)
        #expect(entry.trashed?.hasPrefix(f.trash.path + "/") == true)
        try await TidyJournal(directory: f.support).restore(entry)
        #expect(FileManager.default.fileExists(atPath: movie.path))
    }

    @Test func refusesWholeRootsUnexpectedPathsAndForgedActions() async throws {
        let f = try home()
        let video = try f.file("home/Movies/Show/Episode.mp4")
        let cloud = try f.file("home/Library/Mobile Documents/com~apple~CloudDocs/Downloads/Film.mov")
        let result = await review(f)
        let real = try #require(result.items.compactMap(\.finding).first)
        for target in [f.home, f.home.appending(path: "Movies"), video, cloud] {
            let forged = try f.finding(target, rule: rule.id, action: real.action)
            await #expect(throws: Failure.self) { try await rule.revalidate(forged, in: f.context()) }
        }
        let invalid = try f.finding(video.deletingLastPathComponent(), rule: rule.id)
        await #expect(throws: Failure.self) { try await rule.revalidate(invalid, in: f.context()) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await SpaceReview.scan(f.context(), minimumBytes: 1)
        }
        #expect(await task.value.items.isEmpty)
    }
}
