import Darwin
import Foundation

extension SpaceReview {
    /// A separate, on-demand review. Each bundle and each verified payload gets its own choice.
    package static func apps(_ context: TidyContext) async -> Self {
        await apps(context, minimumResidueBytes: MacAppScan.minimumResidue)
    }

    static func apps(_ context: TidyContext, minimumResidueBytes: Int64) async -> Self {
        let disk = DiskIndex.current
        let resident = SharedIndex.current
        let task = Task.detached(priority: .utility) {
            let shared =
                resident ?? context.caches.flatMap { SharedIndex.open(in: DiskIndex.directory(default: $0)) }
            return MacAppScan(context, disk: disk, shared: shared, minimumResidueBytes: minimumResidueBytes)
                .collect()
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

/// Only the personal review constructs these findings. Even explicitly surveying the rule returns nothing.
struct MacAppRule: TidyRule {
    static let ruleID = "personal-apps"
    let id = Self.ruleID
    let title = "Mac apps and caches"
    let summary = "Move only the app bundles and individual download caches you choose to Trash."
    let group = TidyGroup.caches
    let safety = TidySafety.irreplaceable
    let defaultHours = 24

    func territory(in context: TidyContext) -> [URL] {
        applicationRoots(context) + [cacheRoot(context)]
    }

    fileprivate func applicationRoots(_ context: TidyContext) -> [URL] {
        var roots = [context.home.appending(path: "Applications", directoryHint: .isDirectory)]
        // A review of a different home must never reach into the host Mac's Applications folder.
        if context.home.path == StorageLocation.physical(FileManager.default.homeDirectoryForCurrentUser).path {
            roots.append(URL(filePath: "/Applications", directoryHint: .isDirectory))
        }
        return roots
    }

    fileprivate func cacheRoot(_ context: TidyContext) -> URL {
        context.home.appending(path: "Library/Caches", directoryHint: .isDirectory)
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] { [] }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        try Task.checkCancellation()
        guard finding.rule == id, finding.action.kind == .trash, finding.action.arguments.count == 1,
            let path = finding.path, path.hasPrefix("/"), !path.utf8.contains(0),
            !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
            let url = finding.url, url.path == path, inScope(url, context: context),
            let current = MacAppScan(context).collect(only: url).findings.first(where: { $0.path == path }),
            current.bytes == finding.bytes, current.lastActivity == finding.lastActivity,
            current.title == finding.title, current.owner == finding.owner
        else { throw Failure("The app or cache changed, is in use or couldn’t be verified. Review it again.") }
        try Toolchain.confirm(current, matches: finding)
    }

    private func inScope(_ url: URL, context: TidyContext) -> Bool {
        let parent = url.deletingLastPathComponent()
        if url.lastPathComponent.hasSuffix(".app") {
            return applicationRoots(context).contains { $0.path == parent.path }
        }
        return url.lastPathComponent == "fsCachedData" && MacAppInfo.bundleID(parent.lastPathComponent)
            && parent.deletingLastPathComponent().path == cacheRoot(context).path
    }
}

private struct MacAppInfo {
    let identifier: String
    let executable: String
    let plistIdentity: PathIdentity

    static func allowed(_ name: String) -> Bool {
        let key = name.lowercased()
        return !key.hasPrefix("com.apple.") && !key.hasPrefix("dev.mutx.") && !key.hasSuffix(".agent")
            && !["mutx", "safari", "arc", "opera", "dia", "zen"].contains(key)
            && ![
                "helper", "daemon", "updater", "browser", "chrome", "chromium", "firefox", "vivaldi",
                "edgemac", "microsoft edge", "brave", "duckduckgo", "waterfox", "mozilla", "operasoftware",
                "thebrowser", "zen-browser",
            ].contains(where: key.contains)
    }

    static func bundleID(_ name: String) -> Bool {
        name.utf8.count <= 255
            && name.wholeMatch(of: #/[a-zA-Z][a-zA-Z0-9-]*(\.[a-zA-Z0-9][a-zA-Z0-9-]*)+/#) != nil
            && allowed(name)
    }

    /// Parse only a bounded, ordinary Info.plist. Never instantiate a bundle, load its code or open its binary.
    init?(_ app: URL, device: dev_t) {
        guard let (root, key) = try? openRoot(app) else { return nil }
        defer { close(root) }
        guard key.device == device, MacAppScan.local(app) else { return nil }
        let url = app.appending(path: "Contents/Info.plist", directoryHint: .notDirectory)
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == device, info.st_uid == geteuid(),
            AgentRule.isPlain(info), AgentRule.isFile(info), info.st_size > 0, info.st_size <= 512 * 1024,
            MacAppScan.local(url),
            let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(
                upToCount: Int(info.st_size)),
            data.count == info.st_size, PathIdentity.of(url.path) == PathIdentity(info),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            plist["CFBundlePackageType"] as? String == "APPL",
            let id = plist["CFBundleIdentifier"] as? String, Self.bundleID(id),
            let binary = plist["CFBundleExecutable"] as? String, !binary.isEmpty,
            binary.utf8.count <= 255, !binary.hasPrefix("."), !binary.contains("/"),
            binary.rangeOfCharacter(from: .controlCharacters) == nil, Self.allowed(binary),
            Self.allowed(app.deletingPathExtension().lastPathComponent),
            plist["SMPrivilegedExecutables"] == nil, plist["NSExtension"] == nil,
            plist["LSBackgroundOnly"] == nil || plist["LSBackgroundOnly"] as? Bool == false,
            plist["LSUIElement"] == nil || plist["LSUIElement"] as? Bool == false
        else { return nil }
        if let types = plist["CFBundleURLTypes"] {
            guard let registrations = types as? [[String: Any]] else { return nil }
            for registration in registrations {
                guard let schemes = registration["CFBundleURLSchemes"] as? [String],
                    !schemes.contains(where: { ["http", "https"].contains($0.lowercased()) })
                else { return nil }
            }
        }
        identifier = id
        executable = binary
        plistIdentity = PathIdentity(info)
    }
}

private final class MacAppScan {
    static let minimumResidue: Int64 = 50_000_000
    private let context: TidyContext
    private let disk: DiskIndex?
    private let shared: SharedIndex?
    private let minimumResidueBytes: Int64
    private let rule = MacAppRule()
    private let reader = DirectoryReader()
    private let deadline = Date().addingTimeInterval(20)
    private let incomplete = "Some apps or caches couldn’t be fully measured. Unverified items were kept."
    private var problems = Set<String>()
    private var device: dev_t = 0

    init(
        _ context: TidyContext, disk: DiskIndex? = nil, shared: SharedIndex? = nil,
        minimumResidueBytes: Int64 = MacAppScan.minimumResidue
    ) {
        self.minimumResidueBytes = minimumResidueBytes
        self.context = TidyContext(
            home: context.home, temporary: context.temporary, now: context.now, liveness: context.liveness,
            policy: context.policy.fresh(), projectFolders: context.projectFolders)
        self.disk = disk
        self.shared = shared?.stats.uncertain == false ? shared : nil
    }

    private func checkTime() throws {
        try Task.checkCancellation()
        guard Date() < deadline else { throw Failure(incomplete) }
    }

    static func local(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isAliasFileKey, .isUbiquitousItemKey]),
            values.isAliasFile == false
        else { return false }
        return !(values.isUbiquitousItem ?? FileManager.default.isUbiquitousItem(at: url))
    }

    /// Keep the no-download policy on this thread through the entire synchronous walk.
    func collect(only target: URL? = nil) -> SpaceReview {
        let kind = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(kind, IOPOL_SCOPE_THREAD)
        guard previous >= 0, setiopolicy_np(kind, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        else { return .init(items: [], problems: [incomplete]) }
        defer { setiopolicy_np(kind, IOPOL_SCOPE_THREAD, previous) }
        guard !Task.isCancelled, context.home.path != "/", geteuid() != 0,
            let (fd, key) = try? openRoot(context.home)
        else { return .init(items: [], problems: [incomplete]) }
        defer { close(fd) }
        var volume = statfs()
        guard fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            return .init(items: [], problems: [incomplete])
        }
        device = key.device
        let caches = rule.cacheRoot(context)
        let cacheID =
            target?.lastPathComponent == "fsCachedData"
            ? target?.deletingLastPathComponent().lastPathComponent.lowercased() : nil
        var items = [SpaceReview.Item]()
        var owners = [String: [SpaceReview.Item]]()
        var complete = true
        for root in rule.applicationRoots(context) {
            do {
                for url in try children(root, applications: true) {
                    try checkTime()
                    if let target, cacheID == nil, url.path != target.path { continue }
                    let app = MacAppInfo(url, device: device)
                    if let cacheID, app?.identifier.lowercased() != cacheID { continue }
                    let item = application(url, info: app, measuring: target == nil)
                    if let app { owners[app.identifier.lowercased(), default: []].append(item) }
                    if cacheID == nil { items.append(item) }
                }
            } catch POSIXError.ENOENT {
                continue
            } catch {
                complete = false
                problems.insert(incomplete)
            }
        }
        if target == nil || cacheID != nil {
            do {
                let folders = try children(caches, applications: false)
                // Measure known app caches first. Unmatched folders can only ever be suggestions.
                let groups = Dictionary(grouping: folders) { owners[$0.lastPathComponent.lowercased()] != nil }
                for matched in [true, false] {
                    let until = matched ? deadline : min(deadline, Date().addingTimeInterval(3))
                    for folder in groups[matched] ?? [] {
                        try checkTime()
                        let key = folder.lastPathComponent.lowercased()
                        if let cacheID, key != cacheID { continue }
                        let matches = owners[key] ?? []
                        let owner = complete && matches.count == 1 ? matches.first?.finding : nil
                        if let item = cache(folder, owner: owner, measuring: target == nil, until: until) {
                            items.append(item)
                        }
                    }
                }
            } catch POSIXError.ENOENT {
            } catch { problems.insert(incomplete) }
        }
        if Task.isCancelled { return .init(items: [], problems: [incomplete]) }
        return .init(
            items: items.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes },
            problems: problems.sorted())
    }

    private func children(_ root: URL, applications: Bool) throws -> [URL] {
        try checkTime()
        let (fd, key) = try openRoot(root, anyOwner: root.path == "/Applications")
        defer { close(fd) }
        var info = stat()
        guard key.device == device, fstat(fd, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0,
            Self.local(root)
        else { throw Failure(incomplete) }
        var children = [URL]()
        var count = 0
        let status = try reader.read(fd) { entry in
            count += 1
            if count & 255 == 0 { try checkTime() }
            guard count <= 25_000, entry.error == 0, let name = entry.name else { throw Failure(incomplete) }
            guard entry.type == S_IFDIR, !entry.isDataless, !entry.isMountPoint, entry.info.st_dev == device,
                !name.hasPrefix("."), !TidyPolicy.keeps(name),
                name.rangeOfCharacter(from: .controlCharacters) == nil,
                applications
                    ? name.hasSuffix(".app") : MacAppInfo.bundleID(name) && entry.info.st_uid == geteuid()
            else { return }
            children.append(root.appending(component: name, directoryHint: .isDirectory))
        }
        guard status == 0, PathIdentity.of(root.path) == PathIdentity(info) else { throw Failure(incomplete) }
        return children.sorted { $0.path < $1.path }
    }

    private func permitted(_ url: URL) -> Bool {
        guard context.liveness.summary.complete, context.liveness.summary.bollardProblem == nil,
            context.policy.mode(for: rule) != .off, context.blocker(for: url) == nil,
            access(url.deletingLastPathComponent().path, W_OK | X_OK) == 0,
            !TidyExecutor.inside(url, context.projectFolders),
            !context.projectFolders.contains(where: { TidyExecutor.inside($0, [url]) }),
            Self.local(url)
        else { return false }
        var parent = url.deletingLastPathComponent()
        while parent.path != "/" {
            var info = stat()
            guard lstat(parent.path + "/.git", &info) != 0, errno == ENOENT else { return false }
            if parent.path == context.home.path { break }
            parent = parent.deletingLastPathComponent()
        }
        return true
    }

    private func application(_ url: URL, info: MacAppInfo?, measuring: Bool) -> SpaceReview.Item {
        let title = url.lastPathComponent
        let name = url.deletingPathExtension().lastPathComponent
        let detail = "Only the app bundle moves. Check that you can reinstall it. Settings and documents stay."
        var reason = "Review in Finder. MUTX couldn’t verify a standalone, user-owned app."
        if !context.liveness.summary.complete || context.liveness.summary.bollardProblem != nil {
            reason = "Activity couldn’t be verified. Check again when process and Bollard checks are available."
        } else if let info, permitted(url) {
            let folder = rule.cacheRoot(context).appending(
                component: info.identifier, directoryHint: .isDirectory)
            if running([name, info.executable, info.identifier]) || context.liveness.holder(of: folder) != nil {
                reason = "In use. Quit the app and its helpers before reviewing it again."
            } else if let result = try? inspect(url, app: info, owner: name, title: title, detail: detail) {
                return result
            } else {
                reason = "Kept because the bundle changed recently or contains files MUTX couldn’t verify."
            }
        } else if context.liveness.holder(of: url) != nil {
            reason = "In use. Quit the app before reviewing it again."
        } else if context.policy.protects(url) {
            reason = "Protected. This app stays in place."
        }
        let bytes = measuring ? size(url, until: deadline) : 0
        return .init(url: url, title: title, detail: reason, bytes: bytes, finding: nil, groups: [])
    }

    private func running(_ names: Set<String>) -> Bool {
        if context.liveness.running(names) { return true }
        let folded = names.map { $0.lowercased() }
        return context.liveness.programs.contains { process in
            let program = process.lowercased()
            return folded.contains { name in
                program == name || program.hasPrefix(name + " ") || program.hasPrefix(name + "helper")
                    || program.hasPrefix(name + "-helper") || program.hasPrefix(name + ".helper")
            }
        }
    }

    private func cache(_ folder: URL, owner: TidyFinding?, measuring: Bool, until: Date) -> SpaceReview.Item? {
        guard permitted(folder) else { return nil }
        let payload = folder.appending(path: "fsCachedData", directoryHint: .isDirectory)
        if let owner, let name = owner.owner, permitted(payload),
            let result = try? inspect(
                payload, app: nil, owner: name, title: "\(name) download cache",
                detail:
                    "Only cached responses move. The app may download them again. Its database and settings stay.",
                source: owner)
        {
            return result
        }
        guard measuring else { return nil }
        let bytes = size(folder, until: until)
        guard bytes >= minimumResidueBytes else { return nil }
        let note =
            owner == nil
            ? "No single eligible app was verified in Applications. It may be installed elsewhere. Check in Finder."
            : "This cache may contain other data. Manage it in the app’s settings."
        return .init(
            url: folder, title: "\(folder.lastPathComponent) cache", detail: note, bytes: bytes,
            finding: nil, groups: [])
    }

    /// Index totals can explain a retained item. They never qualify a move.
    private func size(_ url: URL, until: Date) -> Int64 {
        guard let (fd, key) = try? openRoot(url, anyOwner: true) else { problems.insert(incomplete); return 0 }
        defer { close(fd) }
        var start = stat()
        guard key.device == device, fstat(fd, &start) == 0, start.st_flags & UInt32(SF_DATALESS) == 0,
            Self.local(url)
        else { problems.insert(incomplete); return 0 }
        if let walk = shared?.walk(url, limit: .max) ?? disk?.walk(url, limit: .max),
            walk.complete && !walk.dataless
        {
            return walk.bytes
        }
        guard Date() < until else { problems.insert(incomplete); return 0 }
        let stats = TreeStats.measure(url, limit: 150_000, deadline: until)
        guard stats.complete, PathIdentity.of(url.path) == PathIdentity(start) else {
            problems.insert(incomplete)
            return 0
        }
        return stats.bytes
    }

    /// The cache database is evidence of URLCache, never part of the selection. Require a matching
    /// eligible app and only UUID-named, non-executable payloads. A folder name alone proves nothing.
    private func inspect(
        _ url: URL, app: MacAppInfo?, owner: String, title: String, detail: String, source: TidyFinding? = nil
    ) throws -> SpaceReview.Item {
        let failure = Failure(incomplete)
        let fingerprint = try Fingerprint.of(url)
        var evidence = OutputEvidence(device: device)
        if app == nil {
            let database = url.deletingLastPathComponent().appending(
                path: "Cache.db", directoryHint: .notDirectory)
            guard let source, source.action.arguments.count == 1, let info = Toolchain.info(database),
                info.st_dev == device, info.st_uid == geteuid(), AgentRule.isFile(info),
                AgentRule.isPlain(info),
                info.st_size > 0, info.st_mode & 0o111 == 0, Self.local(database)
            else { throw failure }
            evidence.record(info)
        }
        var metadata = false
        var binary = false
        var seal = false
        var entries = 0
        guard let root = PathIdentity.of(url.path) else { throw failure }
        var pending = [(url, root)]
        while let (folder, identity) = pending.popLast() {
            try checkTime()
            let (fd, key) = try openRoot(folder)
            defer { close(fd) }
            var info = stat()
            guard key.device == device, fstat(fd, &info) == 0, PathIdentity(info) == identity,
                AgentRule.isPlain(info), info.st_flags & UInt32(UF_HIDDEN) == 0, Self.local(folder)
            else { throw failure }
            evidence.record(info)
            let status = try reader.read(fd) { entry in
                entries += 1
                if entries & 255 == 0 { try checkTime() }
                guard entries <= 150_000, entry.error == 0, let name = entry.name,
                    entry.info.st_dev == device, entry.info.st_uid == geteuid(), !entry.isMountPoint,
                    AgentRule.isPlain(entry.info), entry.info.st_flags & UInt32(UF_HIDDEN) == 0,
                    !name.hasPrefix("."), !TidyPolicy.keeps(name)
                else { throw failure }
                let directory = entry.type == S_IFDIR
                let child = folder.appending(
                    component: name, directoryHint: directory ? .isDirectory : .notDirectory)
                if let app {
                    let relative = String(child.path.dropFirst(url.path.count + 1))
                    guard Self.bundlePart(relative, name: name, directory: directory) else { throw failure }
                    if relative == "Contents/Info.plist" {
                        metadata = !directory && PathIdentity(entry.info) == app.plistIdentity
                    } else if relative.hasPrefix("Contents/MacOS/") {
                        guard relative == "Contents/MacOS/" + app.executable else { throw failure }
                        binary = !directory && entry.info.st_mode & 0o111 != 0 && entry.info.st_size > 0
                    } else if relative.hasPrefix("Contents/_CodeSignature/") {
                        guard relative == "Contents/_CodeSignature/CodeResources" else { throw failure }
                        seal = !directory && entry.info.st_size > 0
                    }
                } else {
                    guard !directory, UUID(uuidString: name) != nil, entry.info.st_mode & 0o111 == 0
                    else { throw failure }
                }
                if directory {
                    pending.append((child, PathIdentity(entry.info)))
                } else {
                    guard Self.local(child) else { throw failure }
                    evidence.record(entry.info)
                    evidence.bytes += Int64(entry.info.st_blocks) * 512
                }
            }
            guard status == 0, PathIdentity.of(folder.path) == identity else { throw failure }
        }
        guard app == nil || (metadata && binary && seal), evidence.bytes > 0,
            evidence.latest <= Toolchain.cutoff(rule, context),
            permitted(url), Date() < deadline
        else { throw failure }
        try Fingerprint.verify(url, fingerprint)
        let scope = url.path + "\0" + (app?.identifier ?? source?.action.arguments.first ?? "")
        let finding = TidyFinding(
            rule: rule.id, path: url.path, title: title, detail: detail, bytes: evidence.bytes,
            lastActivity: evidence.latest, owner: owner,
            action: TidyAction(.trash, [evidence.digest(nil, scope: scope)]), fingerprint: fingerprint)
        return .init(url: url, title: title, detail: detail, bytes: finding.bytes, finding: finding, groups: [])
    }

    private static func bundlePart(_ relative: String, name: String, directory: Bool) -> Bool {
        if relative == "Contents" { return directory }
        guard relative.hasPrefix("Contents/") else { return false }
        let tail = relative.dropFirst("Contents/".count)
        if !tail.contains("/") {
            if directory { return ["MacOS", "Resources", "Frameworks", "_CodeSignature"].contains(name) }
            return ["Info.plist", "PkgInfo"].contains(name)
        }
        let lower = name.lowercased()
        let ext = String(lower.split(separator: ".").last ?? "")
        return !MediaKind.audio.contains(ext) && !MediaKind.video.contains(ext)
            && !MediaKind.projectMarker(name) && !PythonEnvironment.isNamed(name)
            && ![
                "documents", "sessions", "preferences", "application support", "logs", "backups", "drafts",
                "downloads", "userdata", "user data", "cookies", "history", "local storage",
            ].contains(lower)
            && ![
                ".app", ".log", ".db", ".sql", ".icloud", ".nosync", ".md", ".txt", ".pdf", ".zip",
                ".dmg", ".pkg", ".swift", ".py", ".sh",
            ].contains(where: lower.hasSuffix)
    }
}
