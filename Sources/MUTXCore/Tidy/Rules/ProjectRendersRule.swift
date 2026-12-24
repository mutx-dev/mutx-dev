import Darwin
import Foundation

/// Old renders, drafts and captures left in project folders. Git doesn't have them, so only MOAB's reviewed plan can
/// move them, and only to the Trash. Source footage stays: a name on the way down must say the media is output.
struct ProjectRendersRule: TidyRule {
    let id = "personal-renders"
    let title = "Old renders and drafts"
    let summary = "Video, frames and audio in render, draft, cache or archive folders of a project. Not in Git."
    let group = TidyGroup.captures
    let safety = TidySafety.irreplaceable
    let defaultHours = Self.idleHours
    static let idleHours = 3 * 24
    static let minimum: Int64 = 100_000_000
    let minimumBytes: Int64

    init(minimumBytes: Int64 = Self.minimum) { self.minimumBytes = minimumBytes }

    private static let depth = 10
    private static let cues = [
        "render", "draft", "output", "frame", "cache", "archive", "export", "preview", "scratch", "artifact",
        "screening", "capture", "recording", "screenshot", "intermediate", "proof", "temp",
    ]
    private static let exactCues: Set<String> = ["out", "tmp", "old", "wip", "cuts", "takes"]
    /// Finished work. Nothing inside or below is offered, whatever folder it sits in.
    private static let finished = ["final", "master", "deliver", "publish", "release"]
    /// Other rules own these, and none of them holds renders.
    private static let skipped: Set<String> = [
        "node_modules", "pods", "target", "deriveddata", "venv", "worktrees", "vendor", "site-packages",
    ]
    private static let media = MediaKind.audio.union(MediaKind.video).union(MediaKind.images).union([
        "exr", "dpx", "mxf",
    ])

    func territory(in context: TidyContext) -> [URL] { context.projectFolders }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        let roots = Self.roots(in: context)
        var found = [TidyFinding]()
        var known = [String: Contents?]()
        for root in roots {
            try Task.checkCancellation()
            found += try collect(root, below: root, cued: false, depth: 0, context: context, known: &known)
        }
        return try await untracked(TidyEngine.distinct(found))
    }

    /// A cleanup adds every repository it finds to the chosen folders, hundreds of them, so only the topmost of
    /// nested folders is searched. A search from there reaches the rest.
    static func roots(in context: TidyContext) -> [URL] {
        var kept = [URL]()
        let folders = context.projectFolders.map { StorageLocation.physical($0.standardizedFileURL) }.filter {
            $0.path != "/" && !(context.home.path + "/").hasPrefix($0.path + "/")
        }
        // Sorted with a trailing slash, a folder comes right before everything inside it.
        for folder in folders.sorted(by: { $0.path + "/" < $1.path + "/" }) {
            if let last = kept.last, (folder.path + "/").hasPrefix(last.path + "/") { continue }
            kept.append(folder)
        }
        return kept
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, finding.action.kind == .trash, let url = finding.url,
            let root = context.projectFolders.map({ StorageLocation.physical($0.standardizedFileURL) }).first(
                where: { url.path.hasPrefix($0.path + "/") }),
            Self.cued(url, below: root)
        else { throw Failure("Choose a render from a project folder.") }
        if let reason = context.blocker(for: url) { throw Failure(reason) }
        if let holder = context.liveness.holder(of: url) { throw Failure("\(holder.name) is using it.") }
        var known = [String: Contents?]()
        guard let fresh = try inspect(url, context: context, known: &known),
            try await untracked([fresh]).count == 1
        else {
            throw Failure("It changed, is protected or is now in Git.")
        }
        try Toolchain.confirm(fresh, matches: finding)
    }

    private static func cue(_ name: String) -> Bool {
        let lower = name.lowercased()
        return exactCues.contains(lower) || cues.contains(where: lower.contains)
    }

    private static func isFinished(_ name: String) -> Bool {
        let lower = name.lowercased()
        return finished.contains(where: lower.contains)
    }

    private static func cued(_ url: URL, below root: URL) -> Bool {
        let names = url.path.dropFirst(root.path.count + 1).split(separator: "/").map(String.init)
        return names.contains(where: cue) && !names.contains(where: isFinished)
    }

    /// The topmost folder that is all media, or a single large file in a mixed one.
    private func collect(
        _ folder: URL, below root: URL, cued: Bool, depth: Int, context: TidyContext,
        known: inout [String: Contents?]
    ) throws -> [TidyFinding] {
        try Task.checkCancellation()
        guard depth < Self.depth, !context.policy.protects(folder) else { return [] }
        // A linked worktree belongs to the worktree rules. Skipping it here saves most of the reading.
        if let git = Toolchain.info(folder.appending(path: ".git")), git.st_mode & S_IFMT != S_IFDIR {
            return []
        }
        if tooSmall(folder) { return [] }
        var found = [TidyFinding]()
        for entry in Toolchain.list(
            folder, untilCancelled: true,
            where: { name, type in
                !name.hasPrefix(".") && !Self.isFinished(name)
                    && (type == Int32(DT_DIR)
                        ? !Self.skipped.contains(name.lowercased())
                        : type == Int32(DT_REG) && Self.isMedia(name))
            })
        {
            let marked = cued || Self.cue(entry.name)
            if marked, entry.info.st_uid == geteuid(),
                let item = try inspect(entry.url, context: context, known: &known)
            {
                found.append(item)
            } else if entry.isDirectory {
                found += try collect(
                    entry.url, below: root, cued: marked, depth: depth + 1, context: context, known: &known)
            }
        }
        return found
    }

    /// The survey's index knows most folders are too small without opening them.
    private func tooSmall(_ folder: URL) -> Bool {
        guard let known = DiskIndex.current?.subtree(folder.path) else { return false }
        return known.complete && known.bytes < minimumBytes
    }

    /// Nil unless everything of size inside is media that nothing touched for `idleHours`.
    private func inspect(
        _ url: URL, context: TidyContext, known: inout [String: Contents?]
    ) throws -> TidyFinding? {
        guard let info = Toolchain.info(url), !context.policy.protects(url) else { return nil }
        let directory = info.st_mode & S_IFMT == S_IFDIR
        guard directory || info.st_mode & S_IFMT == S_IFREG else { return nil }
        guard directory || (Self.isMedia(url.lastPathComponent) && info.st_nlink == 1) else { return nil }
        if directory {
            guard !tooSmall(url), let contents = try contents(url, depth: 0, known: &known),
                contents.media >= minimumBytes, Double(contents.media) >= Double(contents.total) * 0.95
            else { return nil }
        } else if Int64(info.st_blocks) * 512 < minimumBytes {
            return nil
        }
        let walk = TreeWalk.of(url, deadline: Date().addingTimeInterval(20))
        let hours = max(context.hours(for: self), Self.idleHours)
        guard walk.complete, !walk.dataless, !walk.kept, !walk.checkout, walk.bytes >= minimumBytes,
            let newest = walk.stats.newest, newest <= context.now.addingTimeInterval(-3600 * Double(hours))
        else { return nil }
        return TidyFinding(
            rule: id, path: url.path, title: url.lastPathComponent,
            detail:
                "Media in \(url.deletingLastPathComponent().lastPathComponent), untouched for days. Not in Git.",
            bytes: walk.bytes, lastActivity: newest, owner: url.deletingLastPathComponent().lastPathComponent,
            action: .trash, fingerprint: try Fingerprint.of(url))
    }

    private struct Contents {
        var media: Int64 = 0
        var total: Int64 = 0
    }

    /// Nil as soon as the folder holds a project, a hidden folder or a source file worth keeping apart. The search
    /// asks again one level down after a refusal, so each folder's answer is kept in `known`.
    private func contents(_ folder: URL, depth: Int, known: inout [String: Contents?]) throws -> Contents? {
        if let answer = known[folder.path] { return answer }
        let answer = try read(folder, depth: depth, known: &known)
        known.updateValue(answer, forKey: folder.path)
        return answer
    }

    private func read(_ folder: URL, depth: Int, known: inout [String: Contents?]) throws -> Contents? {
        try Task.checkCancellation()
        guard depth < 32 else { return nil }
        var sum = Contents()
        var folders = [URL]()
        for entry in Toolchain.list(folder, untilCancelled: true) {
            let name = entry.name
            if name == ".DS_Store" { continue }
            if MediaKind.projectMarker(name) || Self.isFinished(name) { return nil }
            if entry.isDirectory {
                guard !name.hasPrefix("."), !Self.skipped.contains(name.lowercased()) else { return nil }
                folders.append(entry.url)
            } else {
                guard entry.isFile, !Self.isSource(name) else { return nil }
                let bytes = Int64(entry.info.st_blocks) * 512
                sum.total += bytes
                if Self.isMedia(name) { sum.media += bytes }
            }
        }
        // Only once this level passes, so one source file here saves reading everything below it.
        for folder in folders {
            guard let inner = try contents(folder, depth: depth + 1, known: &known) else { return nil }
            sum.media += inner.media
            sum.total += inner.total
        }
        return sum
    }

    private static func isMedia(_ name: String) -> Bool {
        media.contains((name as NSString).pathExtension.lowercased())
    }

    /// A project's own work, such as a scene or script. The folder stays and its media is offered one level down.
    private static func isSource(_ name: String) -> Bool {
        [
            "blend", "c4d", "ma", "mb", "aep", "prproj", "drp", "fcpbundle", "psd", "ai", "fig", "swift", "py",
            "js",
            "ts", "tsx", "jsx", "html", "css", "sh", "rs", "go", "c", "h", "cpp", "md", "docx", "pdf", "key",
        ].contains((name as NSString).pathExtension.lowercased())
    }

    /// Inside a checkout, only what Git ignores entirely. Linked worktrees belong to the worktree rules.
    private func untracked(_ items: [TidyFinding]) async throws -> [TidyFinding] {
        var kept = [TidyFinding]()
        var byRepository = [URL: [TidyFinding]]()
        for item in items {
            guard let url = item.url,
                let repository = try? DeveloperDiscovery.repository(above: url.deletingLastPathComponent())
            else {
                if let url = item.url, Self.outsideGit(url) { kept.append(item) }
                continue
            }
            if Toolchain.isDirectory(url) { byRepository[repository, default: []].append(item) }
        }
        for (repository, candidates) in byRepository {
            try Task.checkCancellation()
            kept += (try? await DeveloperOutputRule.ignored(candidates, at: repository)) ?? []
        }
        return kept
    }

    /// `repository(above:)` also fails for linked worktrees and unreadable folders. Neither counts as outside Git.
    private static func outsideGit(_ url: URL) -> Bool {
        do { return try DeveloperDiscovery.repository(above: url.deletingLastPathComponent()) == nil } catch {
            return false
        }
    }
}
