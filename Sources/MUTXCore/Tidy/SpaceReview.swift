import CryptoKit
import Darwin
import Foundation
import MUTXSystem

/// Local sizes for an explicit personal-space review. Only confirmed actions enter the journal.
package struct SpaceReview: Sendable {
    package struct MediaGroup: Identifiable, Sendable {
        package let url: URL
        package let title: String
        package let detail: String
        package let mediaCount: Int
        package let bytes: Int64
        package let findings: [TidyFinding]
        package var id: String { url.path }
    }

    package struct Item: Identifiable, Sendable {
        package let url: URL
        package let title: String
        package let detail: String
        package let bytes: Int64
        /// A mixed folder never qualifies as a whole. Separate choices can cover only its verified media.
        package let finding: TidyFinding?
        package let groups: [MediaGroup]
        /// A local sibling with a matching name and logical length. Never proof of identical contents.
        package var compareWith: URL?
        package var id: String { url.path }
    }

    package let items: [Item]
    package let problems: [String]
    var verifiedCopies = Set<TidyFinding>()
    package var findings: [TidyFinding] {
        items.flatMap { item in
            if let finding = item.finding { return [finding] }
            return item.groups.flatMap(\.findings)
        }
    }
    static let minimum: Int64 = 100_000_000
    /// Downloads fills up with many smaller files, so anything worth a click there is listed.
    static let downloadMinimum: Int64 = 5_000_000

    package static func scan(_ context: TidyContext) async -> Self {
        await scan(context, minimumBytes: minimum)
    }

    static func scan(_ context: TidyContext, minimumBytes: Int64) async -> Self {
        let disk = DiskIndex.current
        let resident = SharedIndex.current
        let task = Task.detached(priority: .caller) {
            let shared =
                resident ?? context.caches.flatMap { SharedIndex.open(in: DiskIndex.directory(default: $0)) }
            let scan = MediaScan(context, minimum: minimumBytes, disk: disk, shared: shared)
            return scan.collect()
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

/// Registered only with the executor for a person's separate, explicit selection. Never discover via a tidy rule.
struct PersonalMediaRule: TidyRule {
    let id = "personal-media"
    let title = "Personal media"
    let summary = "Only local media, installers or old downloads you selected individually."
    let group = TidyGroup.captures
    let safety = TidySafety.irreplaceable
    let defaultHours = 0
    let minimumBytes: Int64

    init(minimumBytes: Int64 = SpaceReview.minimum) { self.minimumBytes = minimumBytes }

    func territory(in context: TidyContext) -> [URL] {
        MediaArea.local.map { context.home.appending(path: $0, directoryHint: .isDirectory) }
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] { [] }

    /// A track in a mixed folder is eligible only while the whole collection is idle.
    func activityTargets(for url: URL, in context: TidyContext) -> [URL] {
        guard let source = MediaArea.collection(of: url, home: context.home), source.root.path != url.path
        else { return [url] }
        return [url, source.root]
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        try Task.checkCancellation()
        guard finding.rule == id, finding.action.kind == .trash, let url = finding.url,
            let source = MediaArea.collection(of: url, home: context.home)
        else { throw Failure("Choose an individual item from the personal media review.") }
        let scan = MediaScan(context, minimum: minimumBytes)
        let fresh = try scan.recheck(url, in: source.area, collection: source.root)
        guard let fresh, fresh.bytes == finding.bytes, fresh.lastActivity == finding.lastActivity else {
            throw Failure("These files changed, are in use or can’t be safely moved.")
        }
        try Toolchain.confirm(fresh, matches: finding)
    }
}

/// A season or album stays together. No whole media or downloads root qualifies.
enum MediaArea: String, CaseIterable {
    case movies = "Movies", music = "Music", pictures = "Pictures", downloads = "Downloads"
    case cloud = "Library/Mobile Documents/com~apple~CloudDocs/Downloads"
    case documents = "Documents", desktop = "Desktop", applications = "Applications", home = ""

    static let homeCollections = [
        "DJ Music", "DJ Sets", "Videos", "TV Shows", "Screenshots", "Screen Recordings",
    ]
    static let local = [movies, music, pictures, downloads, applications].map(\.rawValue) + homeCollections

    func root(_ home: URL) -> URL {
        self == .home ? home : home.appending(path: rawValue, directoryHint: .isDirectory)
    }

    static func collection(of url: URL, home: URL) -> (area: Self, root: URL)? {
        guard !url.pathComponents.contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        var root = url
        while root.path.hasPrefix(home.path + "/") {
            let parent = root.deletingLastPathComponent()
            if parent.path == home.path {
                return homeCollections.contains(root.lastPathComponent) ? (.home, root) : nil
            }
            if let area = [Self.movies, .music, .pictures, .downloads, .applications].first(where: {
                $0.root(home).path == parent.path
            }) {
                return (area, root)
            }
            root = parent
        }
        return nil
    }

    func group(for name: String) -> MediaGroupKind? {
        switch self {
        case .movies: .video
        case .music: .audio
        case .pictures: .image
        case .home where name.hasPrefix("DJ "): .audio
        case .home where name == "Screenshots": .image
        case .home: .video
        default: nil
        }
    }

    func includes(_ name: String, directory: Bool) -> Bool {
        guard !name.hasPrefix("."), !name.lowercased().hasSuffix(".nosync") else { return false }
        let lower = name.lowercased()
        switch self {
        case .home: return directory && Self.homeCollections.contains(name)
        case .desktop:
            return lower.hasPrefix("screen recording") || lower.hasPrefix("screenshot")
        case .applications:
            return lower.hasPrefix("install ") || lower.hasSuffix(".pkg") || lower.hasSuffix(".xip")
        default: return true
        }
    }
}

enum MediaGroupKind: String {
    case audio = "Music", video = "Videos", image = "Pictures"

    var advice: String {
        switch self {
        case .audio: "Playlists, databases and other files stay. Moving tracks can break links in DJ software."
        case .video: "Only local videos and video folders with their subtitles. Other files stay in place."
        case .image: "Only local pictures and picture folders. Libraries and other files stay in place."
        }
    }
}

private final class MediaScan {
    let context: TidyContext
    let rule: PersonalMediaRule
    let disk: DiskIndex?
    let shared: SharedIndex?
    let fullAccess: Bool
    /// Names of installed apps, longest first, without short ones that would match by accident.
    private lazy var apps: [String] = ["/Applications", context.home.path + "/Applications"].flatMap {
        (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? []
    }.filter { $0.hasSuffix(".app") }.map { String($0.dropLast(4)) }
        .filter { MediaKind.letters($0).count >= 4 }.sorted { $0.count > $1.count }
    let reader = DirectoryReader()
    let deadline = Date().addingTimeInterval(30)
    var problems = Set<String>()
    private let incomplete = "Some personal items couldn’t be fully checked. They were kept."
    private let permission = "Full Disk Access is needed to include restricted downloads and media libraries."
    private var activityComplete: Bool {
        context.liveness.summary.complete && context.liveness.summary.bollardProblem == nil
    }

    init(_ context: TidyContext, minimum: Int64, disk: DiskIndex? = nil, shared: SharedIndex? = nil) {
        self.context = TidyContext(
            home: context.home, temporary: context.temporary, now: context.now, liveness: context.liveness,
            policy: context.policy.fresh(), projectFolders: context.projectFolders)
        rule = PersonalMediaRule(minimumBytes: minimum)
        self.disk = disk
        self.shared = shared?.stats.uncertain == false ? shared : nil
        fullAccess = CoverageReport.hasFullDiskAccess(home: context.home)
    }

    /// The I/O policy is thread-local. Never suspend or switch executors while it is in effect.
    private func localOnly<T>(_ body: (dev_t) throws -> T) throws -> T {
        try checkTime()
        let kind = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(kind, IOPOL_SCOPE_THREAD)
        guard previous >= 0, setiopolicy_np(kind, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        else { throw Failure(incomplete) }
        defer { setiopolicy_np(kind, IOPOL_SCOPE_THREAD, previous) }
        guard context.home.path != "/" else { throw Failure(incomplete) }
        let (fd, key) = try openRoot(context.home)
        defer { close(fd) }
        return try body(key.device)
    }

    private func checkTime() throws {
        try Task.checkCancellation()
        guard Date() < deadline else { throw Failure(incomplete) }
    }

    func collect() -> SpaceReview {
        var items = [SpaceReview.Item]()
        do {
            try localOnly { device in
                for area in MediaArea.allCases {
                    try checkTime()
                    if !fullAccess && [.cloud, .desktop, .downloads, .documents].contains(area) {
                        problems.insert(permission)
                        continue
                    }
                    let entries: [DirectoryEntry]
                    let root = area.root(context.home)
                    // Never enumerate a cloud provider. An existing complete index can report local downloads.
                    if area == .cloud
                        || ([.desktop, .documents].contains(area)
                            && FileManager.default.isUbiquitousItem(at: root))
                    {
                        if let size = indexedBytes(root), size >= rule.minimumBytes {
                            items.append(
                                .init(
                                    url: root, title: "iCloud \(root.lastPathComponent)",
                                    detail:
                                        "Check sync in Finder before using Remove Download. This keeps the iCloud copy.",
                                    bytes: size, finding: nil, groups: []))
                        }
                        continue
                    }
                    do { entries = try list(root, device: device) } catch POSIXError.ENOENT { continue } catch {
                        problems.insert(incomplete); continue
                    }
                    for entry in entries {
                        try checkTime()
                        guard let name = entry.name, area.includes(name, directory: entry.type == S_IFDIR),
                            entry.info.st_dev == device, !entry.isMountPoint, !entry.isDataless,
                            entry.type == S_IFDIR || entry.type == S_IFREG
                        else { continue }
                        let url = root.appending(
                            path: name, directoryHint: entry.type == S_IFDIR ? .isDirectory : .notDirectory)
                        do {
                            if area == .documents {
                                if let item = document(url, info: entry.info) { items.append(item) }
                                continue
                            }
                            if let item = try review(url, in: area, device: device) { items.append(item) }
                        } catch { problems.insert(incomplete) }
                    }
                }
                if fullAccess { try addManagedStorage(to: &items, device: device) }
            }
        } catch { problems.insert(incomplete) }
        if Task.isCancelled { return SpaceReview(items: [], problems: [incomplete]) }
        return SpaceReview(
            items: items.sorted {
                $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes
            }, problems: problems.sorted())
    }

    /// No message, attachment or library internals leave the scan. Show only whole-folder sizes.
    private func addManagedStorage(to items: inout [SpaceReview.Item], device: dev_t) throws {
        let until = min(deadline, Date().addingTimeInterval(2))
        for area in ManagedStorage.areas {
            try checkTime()
            let url = context.home.appending(path: area.path, directoryHint: .isDirectory)
            guard !context.policy.protects(url), !AppData.closed(url.path),
                let (fd, key) = try? openRoot(url)
            else { continue }
            defer { close(fd) }
            var info = stat()
            guard key.device == device, fstat(fd, &info) == 0, info.st_uid == geteuid(),
                info.st_flags & UInt32(SF_DATALESS) == 0,
                !FileManager.default.isUbiquitousItem(at: url)
            else { continue }
            let size: Int64
            if let cached = indexedBytes(url) {
                size = cached
            } else {
                guard Date() < until else { problems.insert(incomplete); continue }
                let measured = TreeStats.measure(url, limit: 150_000, deadline: until)
                guard measured.complete else { problems.insert(incomplete); continue }
                size = measured.bytes
            }
            guard size >= rule.minimumBytes, PathIdentity.of(url.path) == PathIdentity(info) else { continue }
            items.append(
                .init(url: url, title: area.name, detail: area.note, bytes: size, finding: nil, groups: []))
        }
    }

    private func indexedBytes(_ url: URL) -> Int64? {
        if let folder = shared?.folder(url.path), folder.measurable, folder.complete, !folder.dataless {
            return folder.bytes
        }
        guard let walk = disk?.walk(url, limit: .max), walk.complete, !walk.dataless else { return nil }
        return walk.bytes
    }

    /// Only direct entries in Documents, without walking a single document folder.
    private func document(_ url: URL, info: stat) -> SpaceReview.Item? {
        let name = url.lastPathComponent
        guard info.st_uid == geteuid(), info.st_flags & UInt32(UF_HIDDEN | SF_DATALESS) == 0,
            info.st_mode & S_IFMT == S_IFDIR || info.st_nlink == 1,
            !MediaKind.managed(name), !TidyPolicy.keeps(name), !PythonEnvironment.isNamed(name)
        else { return nil }
        let size = info.st_mode & S_IFMT == S_IFDIR ? indexedBytes(url) : Int64(info.st_blocks) * 512
        guard let size, size >= rule.minimumBytes,
            let values = try? url.resourceValues(forKeys: [.isAliasFileKey, .isUbiquitousItemKey]),
            values.isAliasFile == false
        else { return nil }
        let cloud = values.isUbiquitousItem ?? FileManager.default.isUbiquitousItem(at: url)
        return .init(
            url: url, title: name,
            detail: cloud
                ? "Check sync in Finder before using Remove Download. This keeps the iCloud copy."
                : "Consider iCloud Drive for documents you want across devices. Check sync before removing local copies.",
            bytes: size, finding: nil, groups: [])
    }

    func recheck(_ url: URL, in area: MediaArea, collection: URL) throws -> TidyFinding? {
        try localOnly { device -> TidyFinding? in
            guard activityComplete, fullAccess || area != .downloads else { return nil }
            let (fd, key) = try openRoot(area.root(context.home))
            defer { close(fd) }
            guard key.device == device else { return nil }
            if url.path != collection.path {
                guard let kind = area.group(for: collection.lastPathComponent),
                    area.includes(collection.lastPathComponent, directory: true),
                    context.policy.mode(for: rule) != .off, outsideProject(collection, in: area),
                    context.blocker(for: collection) == nil, context.blocker(for: url) == nil,
                    !MediaKind.library(collection.lastPathComponent, area: area)
                else { return nil }
                // A moved parent, new project marker or managed ancestor invalidates an individual track too.
                var parent = url.deletingLastPathComponent()
                while true {
                    guard try ordinaryAncestor(parent, device: device) else { return nil }
                    if parent.path == collection.path { break }
                    guard parent.path.hasPrefix(collection.path + "/") else { return nil }
                    parent = parent.deletingLastPathComponent()
                }
                var info = stat()
                guard lstat(url.path, &info) == 0, info.st_dev == device
                else { return nil }
                var linked = Set<DiskKey>()
                let proof = try measure(url, info: info, device: device, allow: true, linked: &linked)
                return choice(url, info, proof, kind: kind)?.finding
            }
            return try review(url, in: area, device: device)?.finding
        }
    }

    /// Siblings aren't being moved. Stream only their names to catch a newly created project or keep marker.
    /// A previous move changes the directory, so no earlier result can safely substitute for this check.
    private func ordinaryAncestor(_ url: URL, device: dev_t) throws -> Bool {
        guard MediaKind.plainFolder(url.lastPathComponent) else { return false }
        let (fd, key) = try openRoot(url)
        guard let stream = fdopendir(fd) else {
            close(fd)
            throw Failure(incomplete)
        }
        defer { closedir(stream) }
        var start = stat()
        guard key.device == device, fstat(fd, &start) == 0 else { return false }
        var check = MediaProof()
        check.record(url, start, directory: true, installer: false)
        guard check.eligible else { return false }
        var count = 0
        while true {
            if count & 255 == 0 { try checkTime() }
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0, PathIdentity.of(url.path) == PathIdentity(start) else {
                    throw Failure(incomplete)
                }
                return true
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }
            guard let name else { throw Failure(incomplete) }
            if name == "." || name == ".." { continue }
            guard count < 150_000 else { throw Failure(incomplete) }
            if MediaKind.projectMarker(name) { return false }
            count += 1
        }
    }

    private func list(_ url: URL, device: dev_t) throws -> [DirectoryEntry] {
        try checkTime()
        let (fd, key) = try openRoot(url)
        defer { close(fd) }
        var start = stat()
        guard key.device == device, fstat(fd, &start) == 0, start.st_flags & UInt32(SF_DATALESS) == 0,
            let values = try? url.resourceValues(forKeys: [.isAliasFileKey, .isUbiquitousItemKey]),
            values.isAliasFile == false,
            !(values.isUbiquitousItem ?? FileManager.default.isUbiquitousItem(at: url))
        else { throw Failure(incomplete) }
        var entries = [DirectoryEntry]()
        let status = try reader.read(fd) { entry in
            if entries.count & 255 == 0 { try checkTime() }
            guard entry.error == 0, entry.name != nil, entries.count < 150_000 else {
                throw Failure(incomplete)
            }
            entries.append(entry)
        }
        guard status == 0, PathIdentity.of(url.path) == PathIdentity(start) else { throw Failure(incomplete) }
        return entries
    }

    private func review(_ url: URL, in area: MediaArea, device: dev_t) throws -> SpaceReview.Item? {
        let name = url.lastPathComponent
        let minimum =
            area == .downloads ? min(rule.minimumBytes, SpaceReview.downloadMinimum) : rule.minimumBytes
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_dev == device, info.st_uid == geteuid(),
            info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0
        else { return nil }
        let directory = info.st_mode & S_IFMT == S_IFDIR
        guard directory || info.st_mode & S_IFMT == S_IFREG, area.includes(name, directory: directory) else {
            return nil
        }
        let photos = directory && MediaKind.photos(name)
        let library = directory && MediaKind.library(name, area: area)
        // An old archive or disk image in Downloads is usually unpacked or installed long ago.
        let stale = !directory && area == .downloads && !MediaKind.installer(name) && MediaKind.download(name)
        let installer = !directory && (MediaKind.installer(name) || stale)
        let leftover = installer && area == .downloads ? leftover(url) : nil
        let blocked = library || area == .cloud || area == .desktop || (area == .applications && !installer)
        let indexed = directory ? indexedBytes(url) : nil
        if let indexed, indexed < minimum { return nil }
        if !directory && Int64(info.st_blocks) * 512 < minimum { return nil }
        if !fullAccess && library && indexed == nil { problems.insert(permission); return nil }

        var proof = MediaProof()
        let reviewable =
            !blocked && activityComplete && context.policy.mode(for: rule) != .off
            && context.blocker(for: url) == nil && outsideProject(url, in: area)
        let group = reviewable && directory ? area.group(for: name) : nil
        if blocked, let indexed {
            proof.bytes = indexed
            proof.eligible = false
        } else {
            var linked = Set<DiskKey>()
            proof = try measure(
                url, info: info, device: device, allow: reviewable, installer: installer,
                group: group, linked: &linked)
        }
        guard proof.bytes >= minimum else { return nil }
        // The cover art and any other media beside the tracks are separate decisions.
        if directory && (proof.kinds.count > 1 || (proof.subtitles && !proof.video)) {
            proof.eligible = false
        }
        let detail: String
        if photos {
            detail = "Use iCloud Photos and Optimize Mac Storage in Photos. Keep the library in place."
        } else if area == .cloud || proof.cloud {
            detail = "Already managed by iCloud. Check sync in Finder before using Remove Download."
        } else if library {
            detail = "Keep this library together. Manage its storage in the app that owns it."
        } else if !context.liveness.summary.complete {
            detail = "Kept because MUTX couldn’t check every process. Check again when activity is available."
        } else if context.liveness.summary.bollardProblem != nil {
            detail = "Kept because MUTX couldn’t check Bollard workloads. Try again when Bollard is available."
        } else if context.liveness.holder(of: url) != nil {
            detail = "In use. Close the files and review again before moving them."
        } else if proof.music || area == .music {
            detail = "Keep tracks used by playlists or DJ software local. Moving them can break links."
        } else if let leftover {
            detail = leftover
        } else if stale {
            detail =
                "Archive or disk image download. Check you kept what was inside and can download it again before moving it to Trash."
        } else if installer {
            detail = "Installer download. Check you still have a trusted source before moving it to Trash."
        } else if proof.eligible && proof.media {
            detail =
                "Consider iCloud Drive for files you want to keep. Check sync before removing local copies."
        } else {
            detail = "Review in Finder. Mixed folders, apps and protected or active items stay in place."
        }
        let finding: TidyFinding?
        let hours =
            stale && leftover == nil
            ? max(context.hours(for: rule), MediaKind.staleDownloadHours) : context.hours(for: rule)
        if proof.eligible, installer || proof.media, !proof.subtitles || proof.video,
            let newest = proof.latest,
            newest <= context.now.addingTimeInterval(-3600 * Double(hours)),
            PathIdentity.of(url.path) == PathIdentity(info), context.blocker(for: url) == nil
        {
            finding = TidyFinding(
                rule: rule.id, path: url.path, title: name, detail: detail, bytes: proof.bytes,
                lastActivity: newest, owner: "Personal media",
                action: TidyAction(.trash, [Data(proof.digest.finalize()).base64EncodedString()]),
                fingerprint: try Fingerprint.of(url))
        } else {
            finding = nil
        }
        var groups = [SpaceReview.MediaGroup]()
        if finding == nil, !proof.eligible, let group, !proof.choices.isEmpty,
            PathIdentity.of(url.path) == PathIdentity(info), context.blocker(for: url) == nil
        {
            let findings = proof.choices.map(\.finding).sorted { $0.id < $1.id }
            let bytes = findings.reduce(Int64.zero) { $0 + $1.bytes }
            if bytes >= minimum {
                groups.append(
                    .init(
                        url: url, title: "\(group.rawValue) in \(name)", detail: group.advice,
                        mediaCount: proof.choices.reduce(0) { $0 + $1.count }, bytes: bytes, findings: findings)
                )
            }
        }
        return SpaceReview.Item(
            url: url, title: name, detail: detail, bytes: proof.bytes, finding: finding, groups: groups)
    }

    /// Why an archive or installer in Downloads has done its job: what it held is beside it or already installed.
    private func leftover(_ url: URL) -> String? {
        var stem = url.deletingPathExtension()
        if stem.pathExtension.lowercased() == "tar" { stem = stem.deletingPathExtension() }
        var info = stat()
        if lstat(stem.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR {
            return "Already unpacked into the folder beside it."
        }
        guard ["dmg", "pkg", "xip"].contains(url.pathExtension.lowercased()) else { return nil }
        let name = MediaKind.letters(stem.lastPathComponent)
        return apps.first { name.hasPrefix(MediaKind.letters($0)) }.map {
            "\($0) is already installed. Its site has the installer again."
        }
    }

    private func outsideProject(_ collection: URL, in area: MediaArea) -> Bool {
        let path = collection.path.lowercased()
        for project in context.projectFolders {
            let root = StorageLocation.physical(project.standardizedFileURL).path.lowercased()
            if root == path || root.hasPrefix(path + "/") || path.hasPrefix(root + "/") { return false }
        }
        var marker = stat()
        return [context.home, area.root(context.home)].allSatisfy {
            lstat($0.appending(path: ".git").path, &marker) != 0 && errno == ENOENT
        }
    }

    private func choice(_ url: URL, _ info: stat, _ proof: MediaProof, kind: MediaGroupKind) -> MediaChoice? {
        guard proof.eligible, proof.kinds == [kind], !proof.subtitles || kind == .video, proof.bytes > 0,
            let newest = proof.latest,
            newest <= context.now.addingTimeInterval(-3600 * Double(context.hours(for: rule)))
        else { return nil }
        let finding = TidyFinding(
            rule: rule.id, path: url.path, title: url.lastPathComponent,
            detail: kind.advice, bytes: proof.bytes, lastActivity: newest, owner: "Personal media",
            action: TidyAction(.trash, [Data(proof.digest.finalize()).base64EncodedString()]),
            fingerprint: SystemFingerprint.of(info))
        return .init(finding: finding, count: proof.count)
    }

    /// Build the proof from the leaves up. A pure album replaces all its descendants in the selection;
    /// a mixed folder keeps only the proven, non-overlapping choices below it.
    private func measure(
        _ url: URL, info: stat, device: dev_t, allow: Bool, installer: Bool = false,
        group: MediaGroupKind? = nil, depth: Int = 0, linked: inout Set<DiskKey>
    ) throws -> MediaProof {
        try checkTime()
        guard depth < 96 else { throw Failure(incomplete) }
        var proof = MediaProof()
        let directory = info.st_mode & S_IFMT == S_IFDIR
        guard directory || info.st_mode & S_IFMT == S_IFREG,
            info.st_flags & UInt32(SF_DATALESS) == 0, info.st_dev == device
        else { proof.eligible = false; return proof }
        let name = url.lastPathComponent
        if directory && (depth > 0 || allow)
            && (!MediaKind.plainFolder(name) || info.st_flags & UInt32(UF_HIDDEN) != 0)
        {
            proof.eligible = false
            return proof
        }
        if !directory {
            if info.st_nlink > 1 {
                proof.eligible = false
                if !linked.insert(DiskKey(info)).inserted { return proof }
            }
            proof.bytes = Int64(info.st_blocks) * 512
        }
        proof.eligible = allow && proof.eligible
        if proof.eligible { proof.record(url, info, directory: directory, installer: installer) }
        if directory {
            if proof.cloud { return proof }
            let entries = try list(url, device: device)
            if entries.contains(where: { MediaKind.projectMarker($0.name) }) { proof.eligible = false }
            let inspect = proof.eligible
            for child in entries.sorted(by: { ($0.name ?? "") > ($1.name ?? "") }) {
                guard let name = child.name, !child.isMountPoint, !child.isDataless,
                    child.type == S_IFDIR || child.type == S_IFREG, child.info.st_dev == device
                else { proof.eligible = false; continue }
                let target = url.appending(
                    path: name,
                    directoryHint: child.type == S_IFDIR ? .isDirectory : .notDirectory)
                let result = try measure(
                    target, info: child.info, device: device, allow: inspect,
                    group: inspect ? group : nil, depth: depth + 1, linked: &linked)
                proof.include(result)
            }
        }
        if depth > 0, let group, let whole = choice(url, info, proof, kind: group) {
            proof.choices = [whole]
        }
        return proof
    }
}

private struct MediaChoice {
    let finding: TidyFinding
    let count: Int
}

enum MediaKind {
    static let markers: Set<String> = [
        ".mutx-keep", ".git", ".hg", ".svn", ".jj", ".bzr", "package.json", "package.swift", "cargo.toml",
        "pyproject.toml", "cmakelists.txt", "go.mod", "project.pbxproj",
        "makefile", "podfile", "gemfile", "composer.json", "setup.py", "pom.xml", "build.gradle",
        "project.godot",
    ]

    static func projectMarker(_ value: String?) -> Bool {
        guard let name = value?.lowercased() else { return true }
        return markers.contains(name) || name.hasSuffix(".xcodeproj") || name.hasSuffix(".xcworkspace")
            || name.hasSuffix(".als") || name.hasSuffix(".logicx") || name.hasSuffix(".band")
    }

    static func plainFolder(_ name: String) -> Bool {
        !name.hasPrefix(".") && !name.lowercased().hasSuffix(".nosync") && !managed(name)
            && !TidyPolicy.keeps(name) && !PythonEnvironment.isNamed(name)
    }

    static func library(_ name: String, area: MediaArea) -> Bool {
        managed(name) || (area == .music && name.lowercased() == "music")
            || (area == .movies && name.lowercased() == "tv")
    }

    static let audio: Set<String> = [
        "mp3", "m4a", "m4b", "flac", "wav", "wave", "aiff", "aif", "aac", "ogg", "opus", "alac",
    ]
    static let video: Set<String> = ["mp4", "m4v", "mov", "mkv", "avi", "webm", "mpg", "mpeg", "wmv", "m2ts"]
    static let images: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "tif", "tiff", "bmp", "avif",
    ]
    static let subtitles: Set<String> = ["srt", "vtt", "ass", "ssa", "sub"]

    static func photos(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".photoslibrary") || lower.hasSuffix(".photolibrary")
    }

    static func managed(_ name: String) -> Bool {
        let lower = name.lowercased()
        return CoverageReport.personalExtensions.contains(where: lower.hasSuffix) || lower.hasSuffix(".app")
            || lower.hasSuffix(".bundle") || lower.hasSuffix(".pkg")
            || lower.hasSuffix(".xcodeproj") || lower.hasSuffix(".xcworkspace")
            || ["pioneer", "_serato_", "rekordbox", "itunes", "apple music", "node_modules"].contains(lower)
    }

    /// Archives and disk images that a download left behind. Only in Downloads, and only after `staleDownloadHours`.
    static let downloads: Set<String> = [
        "zip", "dmg", "iso", "img", "tar", "tgz", "gz", "bz2", "xz", "7z", "rar",
    ]
    static let staleDownloadHours = 90 * 24

    /// Lowercase letters only, so `Some App-2.1 (1).dmg` compares as `someapp`.
    static func letters(_ name: String) -> String { String(name.lowercased().filter(\.isLetter)) }

    static func download(_ name: String) -> Bool {
        let lower = name.lowercased()
        guard let dot = lower.lastIndex(of: "."), !lower.hasPrefix(".") else { return false }
        return downloads.contains(String(lower[lower.index(after: dot)...]))
    }

    static func installer(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".pkg") || lower.hasSuffix(".xip")
            || (lower.hasSuffix(".dmg") && (lower.hasPrefix("install ") || lower.contains("installer")))
    }
}

/// A stable, ordered digest of the local metadata for every item, including directories and hidden files.
private struct MediaProof {
    var eligible = true
    var cloud = false
    var kinds = Set<MediaGroupKind>()
    var choices = [MediaChoice]()
    var count = 0
    var music: Bool { kinds.contains(.audio) }
    var video: Bool { kinds.contains(.video) }
    var media: Bool { count > 0 }
    var subtitles = false
    var latest: Date?
    var bytes: Int64 = 0
    var digest = SHA256()

    mutating func include(_ child: MediaProof) {
        bytes += child.bytes
        count += child.count
        eligible = eligible && child.eligible
        subtitles = subtitles || child.subtitles
        kinds.formUnion(child.kinds)
        choices.append(contentsOf: child.choices)
        if let date = child.latest { latest = max(latest ?? date, date) }
        if eligible { digest.update(data: Data(child.digest.finalize())) }
    }

    mutating func record(_ url: URL, _ info: stat, directory: Bool, installer: Bool) {
        let name = url.lastPathComponent
        // Finder marks its own .DS_Store files hidden. All ownership, link and cloud checks still apply.
        let finder = !directory && name == ".DS_Store"
        let forbidden = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND | SF_DATALESS)
        guard !TidyPolicy.keeps(name), info.st_uid == geteuid(), info.st_flags & forbidden == 0,
            directory || (info.st_nlink == 1 && info.st_mode & 0o111 == 0),
            finder || (!name.hasPrefix(".") && info.st_flags & UInt32(UF_HIDDEN) == 0),
            let values = try? url.resourceValues(forKeys: [
                .isAliasFileKey, .isUbiquitousItemKey, .isPackageKey,
            ]),
            values.isAliasFile == false, !directory || values.isPackage == false
        else { eligible = false; return }
        // Foundation can omit the ubiquitous key on ordinary local files.
        if values.isUbiquitousItem ?? FileManager.default.isUbiquitousItem(at: url) {
            cloud = true
            eligible = false
            return
        }
        if !directory && !installer && !finder {
            let ext = url.pathExtension.lowercased()
            if MediaKind.audio.contains(ext) {
                kinds.insert(.audio)
            } else if MediaKind.video.contains(ext) {
                kinds.insert(.video)
            } else if MediaKind.images.contains(ext) {
                kinds.insert(.image)
            } else if MediaKind.subtitles.contains(ext) {
                subtitles = true
            } else {
                eligible = false; return
            }
            if !kinds.isEmpty { count += 1 }
        }
        let identity = PathIdentity(info)
        let date = Date(timeIntervalSince1970: Double(max(identity.modified, identity.changed)) / 1e9)
        latest = max(latest ?? date, date)
        digest.update(
            data: Data(
                "\(url.path)\0\(identity.device):\(identity.inode):\(identity.modified):\(identity.changed):\(info.st_mode):\(info.st_flags):\(directory ? 0 : info.st_size):\(directory ? 0 : info.st_blocks)\0"
                    .utf8))
    }
}
