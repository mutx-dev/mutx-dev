import Darwin
import Foundation
import os

/// A linked Git worktree: who made it, whether it holds work found nowhere else, and how much space it takes.
package struct WorktreeRecord: Sendable, Identifiable, Hashable {
    package enum Harness: String, Sendable, Codable, CaseIterable {
        case codex, claude, cursor, t3, tmp, human

        /// The tool named in findings. Nil for worktrees a person made.
        package var owner: String? {
            switch self {
            case .codex: "Codex"
            case .claude: "Claude Code"
            case .cursor: "Cursor"
            case .t3: "T3 Code"
            case .tmp: "Temporary folder"
            case .human: nil
            }
        }
        package var origin: String {
            switch self {
            case .tmp: "in a temporary folder"
            case .human: "made by a person"
            default: "created by \(owner ?? rawValue)"
            }
        }
    }

    /// Physical path of the checkout.
    package let path: URL
    package let commonDir: URL
    package let mainCheckout: URL
    /// Short branch name; nil when detached.
    package let branch: String?
    package let head: String
    package let harness: Harness
    package let locked: Bool
    package let lockReason: String?
    /// Modified, staged or untracked files that aren't ignored, submodules included.
    package var dirty: Bool { changes > 0 }
    package let changes: Int
    /// Ignored files and folders that `git worktree remove` would delete and that no tool rebuilds, or that contain a
    /// Git checkout. "…" stands for entries MUTX couldn't check. See `IgnoredFiles`.
    package let precious: [String]
    /// Ignored build output and caches that removal would delete and a tool recreates. They never keep a worktree.
    package let rebuildable: [String]
    /// Commits reachable from HEAD that no remote-tracking ref contains.
    package let unpushed: Int
    /// The default branch landing was measured against: where it landed, or else the first candidate, such as
    /// "origin/main" or "main". Nil when none exists.
    package let base: String?
    /// HEAD is in `base`, or merging it into `base` would change nothing (squash merges).
    package let landed: Bool
    /// When the repository last fetched (`FETCH_HEAD`), so remote-tracking evidence shows its age. MUTX never fetches.
    package let fetched: Date?
    package let upstreamGone: Bool
    /// Reasons found in the checkout itself that it must be kept, strongest first.
    package let holds: [Hold]
    /// What T3 Code knows about it, if anything.
    package let t3: T3State.Ownership?
    /// Newest of the HEAD file, its reflog, the index and every file in the tree.
    package let lastActivity: Date?
    package let bytes: Int64
    /// False when the tree walk stopped early, so `bytes` and `lastActivity` are lower bounds.
    package let measured: Bool
    /// The checkout folder's identity and its HEAD and index files' identities, captured before inspection.
    package let fingerprint: String?
    package let stamp: String
    package var holder: Liveness.Holder?

    /// Why a worktree is kept. `kind` is a stable id the UI groups by; `text` is one short, specific phrase.
    package struct Hold: Sendable, Hashable, Codable {
        package enum Kind: String, Sendable, Codable, CaseIterable {
            case inUse = "in-use", protected, synced = "icloud", unmeasured, locked, paused, dirty
            case hidden = "hidden-changes", precious = "precious-ignored", detached, unpushed, submodule
            case nested = "nested-repository", t3Active = "t3-active", t3Managed = "t3-managed"
            case t3Unknown = "t3-unknown"
            /// In a temporary folder macOS clears, with work found nowhere else. Flagged only.
            case volatile
        }
        package let kind: Kind
        package let text: String
        package init(_ kind: Kind, _ text: String) {
            self.kind = kind
            self.text = text
        }
    }

    package var id: String { path.path }
    package var name: String { branch ?? head.shortHash }
    package var repository: String { mainCheckout.lastPathComponent }
}

/// A harness worktree folder whose `.git` file points at administrative data that no longer exists.
package struct WorktreeOrphan: Sendable, Identifiable, Hashable {
    package let path: URL
    package let gitdir: String
    package let harness: WorktreeRecord.Harness
    package let bytes: Int64
    package let lastActivity: Date?
    package let measured: Bool
    package let fingerprint: String?
    package var id: String { path.path }
}

package struct WorktreeSurvey: Sendable {
    package struct Prunable: Sendable, Hashable {
        package let commonDir: URL
        package let mainCheckout: URL
        /// Registered paths Git reports as prunable whose folders are gone for good, and their admin entry names
        /// under `worktrees/`. Locked entries and paths on a volume that isn't mounted are left out.
        package let paths: [String]
        package let ids: [String]
        /// Identity of the `worktrees` admin folder, captured before listing.
        package let fingerprint: String?
    }
    /// Linked worktrees, most bytes first. Main checkouts, bare repositories and submodules are not listed.
    package let records: [WorktreeRecord]
    package let orphans: [WorktreeOrphan]
    package let prunable: [Prunable]
    /// Checkouts or repositories that couldn't be inspected in time or at all. The UI shows this beside `records`.
    package let skipped: Int
    /// Every repository found, with all of its checkouts, for rules that look inside Git directories.
    package let repositories: [Repository]

    package struct Repository: Sendable, Hashable {
        package let commonDir: URL
        /// The main checkout first, then linked worktrees, as Git lists them.
        package let checkouts: [URL]
    }
}

/// Finds linked worktrees across agent harnesses, temporary folders and the user's project folders.
/// Uses read-only Git commands with optional locks off, so the index and object metadata stay untouched.
package enum WorktreeCensus {
    package static let sharedTemporary = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
    private static let concurrency = 6
    private static let inspectBudget: TimeInterval = 120
    private static let walkBudget: TimeInterval = 30
    private static let mergeLimit = 50

    /// Linked worktrees for display, most bytes first. Use `survey` to also show how many couldn't be inspected.
    package static func scan(_ context: TidyContext) async throws -> [WorktreeRecord] {
        try await survey(context).records
    }

    /// The full census. Rules evaluated for the same context share one scan; holders always come from `context`.
    package static func survey(_ context: TidyContext, shared: URL = sharedTemporary) async throws
        -> WorktreeSurvey
    {
        let key =
            [context.home.path, context.temporary.path, shared.path, "\(context.now.timeIntervalSince1970)"]
            + context.projectFolders.map(\.path)
        let survey = try await memo.value(for: key.joined(separator: "\u{1F}")) {
            try await measure(context, shared: shared)
        }
        let records = survey.records.map { record in
            var record = record
            record.holder = context.liveness.holder(of: record.path)
            return record
        }
        return WorktreeSurvey(
            records: records, orphans: survey.orphans, prunable: survey.prunable, skipped: survey.skipped,
            repositories: survey.repositories)
    }

    /// Recompute one worktree from scratch, for revalidation.
    package static func record(at url: URL, _ context: TidyContext, shared: URL = sharedTemporary) async throws
        -> WorktreeRecord
    {
        guard let common = try await commonDir(of: url) else { throw Failure("It’s no longer a Git worktree.") }
        let repo = try await load(common)
        guard let entry = repo.entries.dropFirst().first(where: { $0.path.path == url.path }), !entry.prunable,
            !entry.bare
        else {
            throw Failure("It’s no longer a linked worktree of \(repo.main.lastPathComponent).")
        }
        let deadline = Date().addingTimeInterval(inspectBudget)
        let t3 = await offload { T3State.read(home: context.home, now: context.now, worktrees: [entry.path]) }
        guard
            let record = try await inspect(
                entry, repo, context, temporaries: temporaries(context, shared), t3: t3, deadline: deadline)
        else { throw Failure("MUTX couldn’t inspect it.") }
        return record
    }

    /// The `.git` file of `url` when it points at a Git directory that is gone for good, not merely unreachable.
    static func deadLink(_ url: URL) -> String? {
        let marker = url.appending(path: ".git").path
        var st = stat()
        guard lstat(marker, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size < 4096,
            let text = try? String(contentsOfFile: marker, encoding: .utf8),
            text.hasPrefix("gitdir: ")
        else { return nil }
        let link = text.dropFirst(8).trimmingCharacters(in: .newlines)
        guard !link.isEmpty else { return nil }
        let folder = URL(filePath: url.path, directoryHint: .isDirectory)
        let target = URL(filePath: link, relativeTo: folder).standardizedFileURL.path
        return vanished(target) ? target : nil
    }

    /// True when `path` doesn't exist and its nearest existing ancestor is an ordinary folder. A path whose
    /// ancestor is `/`, `/Volumes`, a network mount root or an unmounted `/Volumes/<name>` may only be
    /// unreachable right now, so it doesn't count.
    static func vanished(_ path: String) -> Bool {
        var st = stat()
        guard path.hasPrefix("/"), lstat(path, &st) != 0, errno == ENOENT else { return false }
        var ancestor = URL(filePath: path).deletingLastPathComponent().path
        while lstat(ancestor, &st) != 0 {
            guard errno == ENOENT, ancestor != "/" else { return false }
            ancestor = URL(filePath: ancestor).deletingLastPathComponent().path
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        let folded = ancestor.lowercased()
        if ["/", "/volumes", "/network", "/net", "/system/volumes"].contains(folded) { return false }
        let parts = path.split(separator: "/")
        if parts.count > 1, parts[0].lowercased() == "volumes" {
            var volume = stat()
            var volumes = stat()
            guard lstat("/Volumes/" + parts[1], &volume) == 0, lstat("/Volumes", &volumes) == 0,
                volume.st_dev != volumes.st_dev
            else { return false }
        }
        return true
    }

    /// True for paths that iCloud Drive syncs. Folders ending in `.nosync` are excluded from sync.
    static func synced(_ url: URL, home: URL) -> Bool {
        // APFS is usually case-insensitive and Git records paths as typed.
        let path = url.path.lowercased()
        for folder in ["desktop", "documents", "library/mobile documents"] {
            let root = home.appending(path: folder).path.lowercased()
            guard path == root || path.hasPrefix(root + "/") else { continue }
            return !path.dropFirst(root.count).split(separator: "/").contains { $0.hasSuffix(".nosync") }
        }
        return false
    }

    /// `t3` adds T3's configured worktree folders (`T3State.roots`) to its default one.
    static func harness(of url: URL, home: URL, temporaries: [URL], t3: [URL] = []) -> WorktreeRecord.Harness {
        let path = url.path.lowercased()
        func under(_ root: URL) -> Bool { path.hasPrefix(root.path.lowercased() + "/") }
        func inHome(_ root: String) -> Bool { under(home.appending(path: root)) }
        if inHome(".codex/worktrees") || inHome("Documents/Codex.nosync") { return .codex }
        if path.contains("/.claude/worktrees/") { return .claude }
        if inHome(".cursor/worktrees") { return .cursor }
        if inHome(".t3/worktrees") || t3.contains(where: under) { return .t3 }
        if temporaries.contains(where: under) { return .tmp }
        return .human
    }

    /// Folders that agent harnesses fill with worktrees, and how deep their checkouts sit. T3's configured
    /// folders (`worktreesDirectory` and earlier ones) hold `<project>/<worktree>` like its default.
    static func harnessRoots(home: URL) -> [(URL, Int)] {
        let fixed = [
            (".codex/worktrees", 2), (".claude/worktrees", 2), (".cursor/worktrees", 2), (".t3/worktrees", 2),
            ("Documents/Codex.nosync", 3),
        ].map { (home.appending(path: $0.0, directoryHint: .isDirectory), $0.1) }
        let known = Set(fixed.map { StorageLocation.physical($0.0).path.lowercased() })
        return fixed
            + T3State.roots(home: home).filter { !known.contains($0.path.lowercased()) }.map { ($0, 2) }
    }

    // MARK: - Scan

    struct Entry: Sendable, Codable, Equatable {
        let path: URL
        var head: String?
        var branch: String?
        var bare = false
        var locked = false
        var lockReason: String?
        var prunable = false
        /// Name of its admin folder under `worktrees/`.
        var id: String?
    }

    struct Repo: Sendable {
        let common: URL
        let entries: [Entry]
        /// Identity of the `worktrees` admin folder, captured before listing.
        let fingerprint: String?
        /// Full ref name of the default branch and its display name.
        /// Default-branch refs to measure landing against, in order: remote-tracking before local for each name.
        let bases: [(ref: String, name: String)]
        /// Modification time of `FETCH_HEAD`: when anything was last fetched into this repository.
        let fetched: Date?
        let gone: Set<String>
        var main: URL { entries.first?.path ?? common.deletingLastPathComponent() }
    }

    private static let memo = Memo()

    /// One shared scan per key. The scan is cancelled only once every caller waiting on it has been cancelled.
    private actor Memo {
        private var key: String?
        private var task: Task<WorktreeSurvey, any Error>?
        private var waiting = Set<UUID>()
        private var cancelled = Set<UUID>()

        func value(for key: String, _ make: @escaping @Sendable () async throws -> WorktreeSurvey) async throws
            -> WorktreeSurvey
        {
            let task: Task<WorktreeSurvey, any Error>
            if let current = self.task, self.key == key {
                task = current
            } else {
                task = Task { try await make() }
                self.key = key
                self.task = task
                waiting = []
                cancelled = []
            }
            let caller = UUID()
            waiting.insert(caller)
            defer {
                waiting.remove(caller)
                cancelled.remove(caller)
            }
            do {
                return try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    Task { await self.abandon(caller, task) }
                }
            } catch {
                if self.task == task { self.task = nil }
                throw error
            }
        }

        private func abandon(_ caller: UUID, _ task: Task<WorktreeSurvey, any Error>) {
            guard self.task == task, waiting.contains(caller) else { return }
            cancelled.insert(caller)
            if cancelled == waiting { task.cancel() }
        }
    }

    static func temporaries(_ context: TidyContext, _ shared: URL) -> [URL] {
        [StorageLocation.physical(shared), StorageLocation.physical(context.temporary)]
    }

    /// Every folder the census searches for checkouts, with its depth.
    static func roots(_ context: TidyContext, shared: URL) -> [(URL, Int)] {
        harnessRoots(home: context.home) + temporaries(context, shared).map { ($0, 3) }
            + context.projectFolders.map { (StorageLocation.physical($0.resolvingSymlinksInPath()), 3) }
    }

    /// The common Git directory of the checkout at `url`, read from its `.git` entry and `commondir` file without
    /// running Git. For callers that can't wait, such as `territory`.
    static func commonDirectory(ofCheckout url: URL) -> URL? {
        let marker = url.appending(path: ".git")
        var st = stat()
        guard lstat(marker.path, &st) == 0 else { return nil }
        var admin = URL(filePath: marker.path, directoryHint: .isDirectory)
        if (st.st_mode & S_IFMT) == S_IFREG {
            guard let link = gitdir(of: url) else { return nil }
            admin = link
        } else if (st.st_mode & S_IFMT) != S_IFDIR {
            return nil
        }
        let common =
            (try? String(contentsOfFile: admin.appending(path: "commondir").path, encoding: .utf8)).map {
                URL(
                    filePath: $0.trimmingCharacters(in: .newlines), directoryHint: .isDirectory,
                    relativeTo: admin
                )
                .standardizedFileURL
            } ?? admin
        return StorageLocation.physical(common)
    }

    private static func measure(_ context: TidyContext, shared: URL) async throws -> WorktreeSurvey {
        let temporaries = temporaries(context, shared)
        let t3Roots = T3State.roots(home: context.home)
        let roots = roots(context, shared: shared)
        let found = await offload {
            let cache = SurveyCache.current
            let lists = OSAllocatedUnfairLock(initialState: [[URL]](repeating: [], count: roots.count))
            DispatchQueue.concurrentPerform(iterations: roots.count) { index in
                let found = SurveyCache.$current.withValue(cache) {
                    checkouts(under: roots[index].0, depth: roots[index].1)
                }
                lists.withLock { $0[index] = found }
            }
            return lists.withLock { $0.flatMap { $0 } }
        }
        try Task.checkCancellation()

        var candidates = [String: URL]()
        for url in found { candidates[url.path] = url }
        var orphans = [URL: String]()
        func resolve(_ url: URL) -> (@Sendable () async throws -> (URL, URL)?)? {
            if let gitdir = deadLink(url) {
                orphans[url] = gitdir
                return nil
            }
            return { try await commonDir(of: url).map { (url, $0) } }
        }
        var resolved = try await bounded(candidates.values.sorted { $0.path < $1.path }, resolve)
        // Each main checkout may keep Claude worktrees in its own `.claude/worktrees`; orphans there are invisible to Git.
        let nested = resolved.results.flatMap { checkout, common in
            common.lastPathComponent == ".git" && common.deletingLastPathComponent().path == checkout.path
                ? checkouts(
                    under: checkout.appending(path: ".claude/worktrees", directoryHint: .isDirectory), depth: 1)
                : []
        }
        let extra = try await bounded(nested.filter { candidates[$0.path] == nil }, resolve)
        resolved.results += extra.results

        var commons = [String: URL]()
        for (_, common) in resolved.results { commons[common.path] = common }
        let repos = try await bounded(commons.values.sorted { $0.path < $1.path }) { common in
            { try await load(common) }
        }

        var jobs = [(Entry, Repo)]()
        for repo in repos.results {
            for entry in repo.entries.dropFirst() where !entry.bare && !entry.prunable {
                jobs.append((entry, repo))
            }
        }
        // Each worktree gets its own budget from when its inspection starts, so a large repository can't starve
        // the same tail of worktrees on every run.
        let paths = jobs.map(\.0.path)
        let t3 = await offload { T3State.read(home: context.home, now: context.now, worktrees: paths) }
        let inspected = try await bounded(jobs) { job -> (@Sendable () async throws -> WorktreeRecord?)? in
            let (entry, repo) = job
            return {
                try await inspect(
                    entry, repo, context, temporaries: temporaries, t3: t3,
                    deadline: Date().addingTimeInterval(inspectBudget))
            }
        }

        let agents = orphans.filter {
            ![.human, .tmp].contains(
                harness(of: $0.key, home: context.home, temporaries: temporaries, t3: t3Roots))
        }
        let measuredOrphans = try await bounded(agents.sorted { $0.key.path < $1.key.path }) {
            item -> (@Sendable () async throws -> WorktreeOrphan?)? in
            let (url, gitdir) = (item.key, item.value)
            return {
                let fingerprint = try? Fingerprint.of(url)
                let stats = await offload {
                    TreeStats.measure(url, deadline: Date().addingTimeInterval(walkBudget))
                }
                return WorktreeOrphan(
                    path: url, gitdir: gitdir,
                    harness: harness(of: url, home: context.home, temporaries: temporaries, t3: t3Roots),
                    bytes: stats.bytes,
                    lastActivity: stats.newest, measured: stats.complete, fingerprint: fingerprint)
            }
        }

        var records = [String: WorktreeRecord]()
        for record in inspected.results { records[record.path.path] = record }
        let prunable = repos.results.compactMap(prunable)
        return WorktreeSurvey(
            records: records.values.sorted { ($0.bytes, $1.path.path) > ($1.bytes, $0.path.path) },
            orphans: measuredOrphans.results.sorted { $0.bytes > $1.bytes },
            prunable: prunable,
            skipped: resolved.skipped + extra.skipped + repos.skipped + inspected.skipped
                + measuredOrphans.skipped,
            repositories: repos.results.map { .init(commonDir: $0.common, checkouts: $0.entries.map(\.path)) }
                .sorted { $0.commonDir.path < $1.commonDir.path })
    }

    /// Directories at most `depth` levels below `root` that contain a `.git` entry. Never follows symlinks,
    /// never crosses devices and never descends into a checkout.
    static func checkouts(under root: URL, depth: Int) -> [URL] {
        var top = stat()
        guard lstat(root.path, &top) == 0, (top.st_mode & S_IFMT) == S_IFDIR else { return [] }
        // Paths below a physical root are physical, since only real folders are entered.
        let cache = SurveyCache.current.flatMap { $0.place(root.path) == nil ? nil : $0 }
        var found = [URL]()
        var pending = [(root, 0)]
        while let (folder, level) = pending.popLast() {
            var marker = stat()
            if lstat(folder.appending(path: ".git").path, &marker) == 0,
                [S_IFDIR, S_IFREG].contains(marker.st_mode & S_IFMT)
            {
                found.append(folder)
                continue
            }
            guard level < depth, let names = subfolders(of: folder, physical: true, cache) else { continue }
            for name in names where !ProjectDiscovery.isIgnoredDirectory(name) {
                pending.append((folder.appending(path: name, directoryHint: .isDirectory), level + 1))
            }
        }
        return found
    }

    /// Names of the folders directly in `folder` on its own device, kept in `cache` while `folder` is unchanged.
    private static func subfolders(of folder: URL, physical: Bool, _ cache: SurveyCache?) -> [String]? {
        let place = cache?.place(folder.path, physical: physical)
        if let place, let kept = cache?.folder(place.key), kept.identity == place.identity {
            return kept.children
        }
        var top = stat()
        guard lstat(folder.path, &top) == 0,
            let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
        else { return nil }
        let children = names.filter { name in
            var st = stat()
            return lstat(folder.appending(path: name).path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
                && st.st_dev == top.st_dev
        }
        if let cache, let place, PathIdentity(top) == place.identity {
            cache.remember(SurveyCache.Folder(identity: place.identity, children: children), at: place.key)
        }
        return children
    }

    /// The common Git directory of the checkout at `url`, without falling back to a parent repository. Kept in
    /// the survey's cache while its `.git` entry and the Git directories it names are unchanged.
    private static func commonDir(of url: URL) async throws -> URL? {
        let cache = SurveyCache.current
        let key = "common\u{1F}" + url.path
        let marker = PathIdentity.of(url.appending(path: ".git").path)
        if let cache, let marker, let kept = cache.value(key, as: Resolved.self), kept.marker == marker {
            return kept.common.map { URL(filePath: $0, directoryHint: .isDirectory) }
        }
        let common = try await resolveCommonDir(of: url)
        if let cache, let marker, marker == PathIdentity.of(url.appending(path: ".git").path) {
            let admin = gitdir(of: url) ?? url.appending(path: ".git", directoryHint: .isDirectory)
            cache.remember(
                Resolved(marker: marker, common: common?.path), at: key, subtrees: [],
                folders: [admin] + (common.map { [$0] } ?? []))
        }
        return common
    }

    private struct Resolved: Codable {
        let marker: PathIdentity
        let common: String?
    }

    private static func resolveCommonDir(of url: URL) async throws -> URL? {
        var git = Git(at: url)
        git.settings = ["--git-dir=.git"]
        let result = try await git.run(
            ["rev-parse", "--path-format=absolute", "--git-common-dir"], accepting: [0, 128], timeout: 30)
        guard result.status == 0, let path = String(data: result.out, encoding: .utf8) else { return nil }
        let common = path.trimmingCharacters(in: .newlines)
        return common.hasPrefix("/")
            ? StorageLocation.physical(URL(filePath: common, directoryHint: .isDirectory)) : nil
    }

    private static func repository(_ common: URL) -> Git {
        var git = Git(at: common)
        git.settings = ["--git-dir=" + common.path]
        return git
    }

    /// The entries of `repo` that pruning may remove: not locked, and their folder gone for good.
    static func prunable(_ repo: Repo) -> WorktreeSurvey.Prunable? {
        let entries = repo.entries.filter {
            $0.prunable && !$0.locked && $0.id != nil && vanished($0.path.path)
        }
        guard !entries.isEmpty else { return nil }
        return .init(
            commonDir: repo.common, mainCheckout: repo.main, paths: entries.map(\.path.path),
            ids: entries.compactMap(\.id).sorted(), fingerprint: repo.fingerprint)
    }

    /// A repository's worktree list and default-branch refs. During a survey, kept in its cache while nothing in
    /// the common Git directory's own folder, refs or worktree records changed, the `worktrees` folder has the same
    /// identity and each checkout's `.git` entry is where it was. Lock reasons aren't kept, since they are free text.
    static func load(_ common: URL) async throws -> Repo {
        guard let cache = SurveyCache.current else { return try await read(common) }
        let key = "repo\u{1F}" + common.path
        let admin = common.appending(path: "worktrees", directoryHint: .isDirectory)
        let fingerprint = try? Fingerprint.of(admin)
        if let kept = cache.value(key, as: SavedRepo.self), kept.fingerprint == fingerprint,
            kept.entries.map({ present($0.path) }) == kept.present
        {
            return Repo(
                common: common, entries: kept.entries, fingerprint: kept.fingerprint,
                bases: zip(kept.refs, kept.names).map { (ref: $0, name: $1) }, fetched: kept.fetched,
                gone: Set(kept.gone))
        }
        let repo = try await read(common)
        if repo.fingerprint == fingerprint, !repo.entries.contains(where: { $0.lockReason != nil }) {
            cache.remember(
                SavedRepo(
                    entries: repo.entries, present: repo.entries.map { present($0.path) },
                    fingerprint: repo.fingerprint, refs: repo.bases.map(\.ref), names: repo.bases.map(\.name),
                    fetched: repo.fetched, gone: repo.gone.sorted()),
                at: key, subtrees: [common.appending(path: "refs"), admin], folders: [common])
        }
        return repo
    }

    private struct SavedRepo: Codable {
        let entries: [Entry]
        let present: [Bool]
        let fingerprint: String?
        let refs: [String]
        let names: [String]
        let fetched: Date?
        let gone: [String]
    }

    /// Whether the checkout's `.git` entry exists, which decides whether Git calls a worktree prunable.
    private static func present(_ checkout: URL) -> Bool {
        var st = stat()
        return lstat(checkout.appending(path: ".git").path, &st) == 0
    }

    private static func read(_ common: URL) async throws -> Repo {
        let git = repository(common)
        let admin = common.appending(path: "worktrees", directoryHint: .isDirectory)
        let fingerprint = try? Fingerprint.of(admin)
        var ids = [String: String]()
        for id in (try? FileManager.default.contentsOfDirectory(atPath: admin.path)) ?? [] {
            let folder = admin.appending(path: id, directoryHint: .isDirectory)
            guard
                let text = try? String(contentsOfFile: folder.appending(path: "gitdir").path, encoding: .utf8)
            else { continue }
            // Relative links (`worktree.useRelativePaths`) are relative to the admin folder.
            let link = URL(filePath: text.trimmingCharacters(in: .newlines), relativeTo: folder)
                .standardizedFileURL
            ids[StorageLocation.physical(link.deletingLastPathComponent()).path] = id
        }
        let fields = try await git.fields(["worktree", "list", "--porcelain", "-z"])
        var entries = [Entry]()
        for field in fields {
            if field.hasPrefix("worktree ") {
                let path = StorageLocation.physical(
                    URL(filePath: String(field.dropFirst(9)), directoryHint: .isDirectory))
                entries.append(Entry(path: path, id: ids[path.path]))
                continue
            }
            guard let last = entries.indices.last else { continue }
            let (name, value) = field.split(separator: " ", maxSplits: 1).map(String.init).pair
            switch name {
            case "HEAD": entries[last].head = value
            case "branch": entries[last].branch = value
            case "bare": entries[last].bare = true
            case "locked":
                entries[last].locked = true
                entries[last].lockReason = value
            case "prunable": entries[last].prunable = true
            default: break
            }
        }
        let refs = try await git.string([
            "for-each-ref", "--format=%(refname)%00%(symref)%00%(upstream:track)", "refs/heads",
            "refs/remotes/origin",
        ])
        var names = Set<String>()
        var gone = Set<String>()
        var originHead: String?
        for line in refs.split(separator: "\n") {
            let parts = line.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3 else { continue }
            names.insert(parts[0])
            if parts[0] == "refs/remotes/origin/HEAD", parts[1].hasPrefix("refs/remotes/origin/") {
                originHead = String(parts[1].dropFirst("refs/remotes/origin/".count))
            }
            if parts[2] == "[gone]" { gone.insert(parts[0]) }
        }
        var info = stat()
        let fetched =
            lstat(common.appending(path: "FETCH_HEAD").path, &info) == 0
            ? Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)) : nil
        return Repo(
            common: common, entries: entries, fingerprint: fingerprint, bases: bases(names, originHead),
            fetched: fetched, gone: gone)
    }

    /// The default branch is origin/HEAD's target. When that is unknown or points at a branch that no longer exists,
    /// every existing main, master and trunk counts. Each name is checked on origin, then locally, so a squash merge
    /// that only reached the local default branch still counts as landed.
    static func bases(_ refs: Set<String>, _ originHead: String?) -> [(ref: String, name: String)] {
        func candidates(_ branch: String) -> [(ref: String, name: String)] {
            [("refs/remotes/origin/" + branch, "origin/" + branch), ("refs/heads/" + branch, branch)]
                .filter { refs.contains($0.0) }
        }
        if let originHead, case let found = candidates(originHead), !found.isEmpty { return found }
        return ["main", "master", "trunk"].flatMap(candidates)
    }

    /// What inspecting a worktree found in Git and on disk. Lock state, T3 ownership, harness and holder come from
    /// elsewhere and are added fresh every time.
    private struct Inspection: Codable {
        let fingerprint: String?
        let stamp: String
        let head: String
        let branch: String?
        let common: String
        let bases: [String]
        let changes: Int
        let precious: [String]
        let rebuildable: [String]
        let unpushed: Int
        let landedIn: String?
        /// Holds found in the checkout, between a lock and T3's.
        let holds: [WorktreeRecord.Hold]
        let lastActivity: Date?
        let bytes: Int64
        let measured: Bool

        /// Nothing in it depends on a deadline, so a later survey may reuse it.
        var settled: Bool {
            measured && !precious.contains("…") && !holds.contains { $0.text.hasPrefix("Couldn’t") }
        }
    }

    /// During a survey, an inspection is reused while nothing changed in the checkout, its Git directory, the
    /// repository's own folder, refs, info, submodules or the user's Git ignore and attribute files, and the
    /// checkout and its HEAD and index have the same identities, HEAD and branch.
    private static func inspect(
        _ entry: Entry, _ repo: Repo, _ context: TidyContext, temporaries: [URL], t3: T3State, deadline: Date
    ) async throws -> WorktreeRecord? {
        var st = stat()
        guard let head = entry.head, head.isObjectID, head.contains(where: { $0 != "0" }),
            lstat(entry.path.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR
        else { return nil }
        // Identity first, so any change made while MUTX inspects shows up at revalidation.
        let fingerprint = try? Fingerprint.of(entry.path)
        let admin = gitdir(of: entry.path)
        let stamp = ["HEAD", "index"].map { name in
            admin.flatMap { try? Fingerprint.of($0.appending(path: name)) } ?? "-"
        }.joined(separator: ",")
        let cache = SurveyCache.current
        let key = "worktree\u{1F}" + entry.path.path
        var inspection = cache?.value(key, as: Inspection.self)
        if let kept = inspection,
            kept.fingerprint != fingerprint || kept.stamp != stamp || kept.head != head
                || kept.branch != entry.branch || kept.common != repo.common.path
                || kept.bases != repo.bases.map(\.ref)
        {
            inspection = nil
        }
        if inspection == nil {
            let fresh = try await examine(
                entry, repo, head: head, fingerprint: fingerprint, stamp: stamp, admin: admin,
                deadline: deadline)
            if let cache, let admin, fresh.settled {
                cache.remember(
                    fresh, at: key,
                    subtrees: [
                        entry.path, admin, repo.common.appending(path: "refs"),
                        repo.common.appending(path: "info"),
                        repo.common.appending(path: "modules"), context.home.appending(path: ".config/git"),
                    ], folders: [repo.common])
            }
            inspection = fresh
        }
        guard let found = inspection else { return nil }

        var holds = [WorktreeRecord.Hold]()
        if entry.locked {
            holds.append(.init(.locked, entry.lockReason.map { "Locked (\($0))" } ?? "Locked"))
        }
        holds += found.holds
        let owner = t3.ownership(of: entry.path)
        switch owner {
        case .active(let title, let why)?: holds.append(.init(.t3Active, "T3 thread ‘\(title)’ is \(why)"))
        case .managed?: holds.append(.init(.t3Managed, "T3’s own cleanup manages it"))
        case .unknown?: holds.append(.init(.t3Unknown, "Couldn’t read T3’s thread state"))
        case .settled?, nil: break
        }
        return WorktreeRecord(
            path: entry.path, commonDir: repo.common, mainCheckout: repo.main,
            branch: entry.branch.map { String($0.dropFirst("refs/heads/".count)) }, head: head,
            harness: harness(of: entry.path, home: context.home, temporaries: temporaries, t3: t3.roots),
            locked: entry.locked, lockReason: entry.lockReason, changes: found.changes,
            precious: found.precious,
            rebuildable: found.rebuildable, unpushed: found.unpushed,
            base: found.landedIn ?? repo.bases.first?.name, landed: found.landedIn != nil,
            fetched: repo.fetched,
            upstreamGone: entry.branch.map(repo.gone.contains) ?? false, holds: holds, t3: owner,
            lastActivity: found.lastActivity, bytes: found.bytes, measured: found.measured,
            fingerprint: fingerprint, stamp: stamp, holder: context.liveness.holder(of: entry.path))
    }

    private static func examine(
        _ entry: Entry, _ repo: Repo, head: String, fingerprint: String?, stamp: String, admin: URL?,
        deadline: Date
    ) async throws -> Inspection {
        var git = Git(at: entry.path)
        git.settings = ["--git-dir=.git"]
        // `git worktree remove` deletes ignored files without asking, so they are listed too.
        let status = try await git.run(
            [
                "status", "--porcelain=v1", "-z", "--ignored=matching", "--untracked-files=normal",
                "--ignore-submodules=none",
            ], limit: 1 << 20, timeout: 60)
        let (changes, ignored) = try Self.changes(status.out)
        let path = entry.path
        let walk: @Sendable () -> Date = { min(deadline, Date().addingTimeInterval(walkBudget)) }
        let sorted = await offload { IgnoredFiles.classify(ignored, in: path, deadline: walk()) }
        var precious = sorted.precious
        if status.truncated { precious.append("…") }
        let count = try await git.text("rev-list", "--count", head, "--not", "--remotes")
        guard let unpushed = Int(count) else { throw Failure("Git returned an unexpected commit count.") }
        var landedIn: String?
        for base in repo.bases where try await landed(head, in: base.ref, git) {
            landedIn = base.name
            break
        }
        let landed = landedIn != nil

        var holds = [WorktreeRecord.Hold]()
        if let paused = try await pausedOperation(git) { holds.append(.init(.paused, paused)) }
        if changes > 0 {
            holds.append(.init(.dirty, changes == 1 ? "1 uncommitted file" : "\(changes) uncommitted files"))
        }
        switch try await hiddenChanges(git, in: path) {
        case 0?: break
        case let hidden?:
            holds.append(
                .init(
                    .hidden,
                    hidden == 1
                        ? "1 hidden edit (skip-worktree or assume-unchanged)"
                        : "\(hidden) hidden edits (skip-worktree or assume-unchanged)"))
        case nil: holds.append(.init(.hidden, "Couldn’t check skip-worktree files"))
        }
        if !precious.isEmpty { holds.append(.init(.precious, "Ignored files: \(listed(precious))")) }
        var detached = 0
        if entry.branch == nil {
            let count = try await git.text("rev-list", "--count", head, "--not", "--branches", "--remotes")
            detached = Int(count) ?? 1
        }
        if detached > 0 {
            holds.append(
                .init(
                    .detached,
                    "Detached HEAD with \(detached == 1 ? "1 commit" : "\(detached) commits") on no branch"))
        } else if unpushed > 0 && !landed {
            holds.append(.init(.unpushed, unpushed == 1 ? "1 unpushed commit" : "\(unpushed) unpushed commits"))
        }
        let modules = try await submodules(in: path)
        holds += modules.problems.map { .init(.submodule, $0) }
        switch await offload({ nestedRepositories(in: path, except: modules.paths, deadline: walk()) }) {
        case let nested? where !nested.isEmpty:
            holds.append(.init(.nested, "Nested repository: \(listed(nested))"))
        case nil: holds.append(.init(.nested, "Couldn’t finish checking for nested repositories"))
        default: break
        }

        var newest: Date?
        if let admin {
            var st = stat()
            for name in ["HEAD", "index", "logs/HEAD"] where lstat(admin.appending(path: name).path, &st) == 0 {
                let date = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
                newest = max(newest ?? date, date)
            }
        }
        let stats = await offload { TreeStats.measure(path, deadline: walk()) }
        if let tree = stats.newest { newest = max(newest ?? tree, tree) }
        return Inspection(
            fingerprint: fingerprint, stamp: stamp, head: head, branch: entry.branch, common: repo.common.path,
            bases: repo.bases.map(\.ref), changes: changes, precious: precious, rebuildable: sorted.rebuildable,
            unpushed: unpushed, landedIn: landedIn, holds: holds, lastActivity: newest, bytes: stats.bytes,
            measured: stats.complete)
    }

    /// Counts changed paths in `git status --porcelain=v1 -z` output and lists the ignored ones. A rename or copy
    /// carries its source as an extra field, which isn't counted again.
    static func changes(_ output: Data) throws -> (changed: Int, ignored: [String]) {
        var changed = 0
        var ignored = [String]()
        var fields = try output.nulFields().makeIterator()
        while let field = fields.next() {
            if field.hasPrefix("!! ") {
                ignored.append(String(field.dropFirst(3)))
                continue
            }
            changed += 1
            if field.prefix(2).contains(where: { $0 == "R" || $0 == "C" }) { _ = fields.next() }
        }
        return (changed, ignored)
    }

    static func listed(_ paths: [String]) -> String {
        paths.count <= 3
            ? paths.joined(separator: ", ")
            : paths.prefix(3).joined(separator: ", ") + " and \(paths.count - 3) more"
    }

    // MARK: - Guards

    /// Git operations a person or agent stopped halfway, which removal would throw away, by their marker files.
    private static let pausedMarkers = [
        ("rebase-merge", "Rebase in progress"), ("rebase-apply", "Rebase or am in progress"),
        ("MERGE_HEAD", "Merge in progress"), ("CHERRY_PICK_HEAD", "Cherry-pick in progress"),
        ("REVERT_HEAD", "Revert in progress"), ("sequencer", "Cherry-pick sequence in progress"),
        ("BISECT_LOG", "Bisect in progress"), ("index.lock", "Git’s index is locked"),
    ]

    /// The first paused operation in the worktree, found with one `rev-parse --git-path` and an lstat per marker.
    static func pausedOperation(_ git: Git) async throws -> String? {
        let paths = try await git.string(
            ["rev-parse", "--path-format=absolute"] + pausedMarkers.flatMap { ["--git-path", $0.0] }
        ).split(separator: "\n")
        guard paths.count == pausedMarkers.count else { return "Git didn’t report its operation state" }
        var st = stat()
        return zip(paths, pausedMarkers).first { lstat(String($0.0), &st) == 0 }?.1.1
    }

    /// How many skip-worktree or assume-unchanged files differ from the index, which `git status` doesn't show and
    /// removal would delete. Only flagged paths are hashed, without filters, so no repository code runs; a filtered
    /// file can only look changed. Nil when more than 500 flagged files are on disk or Git's listing was cut short.
    static func hiddenChanges(_ git: Git, in root: URL) async throws -> Int? {
        let listing = try await git.run(["ls-files", "-v", "-z"], limit: 64 << 20, timeout: 60)
        guard !listing.truncated else { return nil }
        var flagged = [String: Bool]()
        for field in try listing.out.nulFields() {
            guard let tag = field.unicodeScalars.first, field.dropFirst().first == " " else { continue }
            // Lowercase tags are assume-unchanged; "S" is skip-worktree.
            if tag == "S" || CharacterSet.lowercaseLetters.contains(tag) {
                flagged[String(field.dropFirst(2))] = tag.properties.isLowercase
            }
        }
        guard !flagged.isEmpty else { return 0 }
        var hidden = 0
        var present = [String]()
        for (path, assumed) in flagged.sorted(by: { $0.key < $1.key }) {
            var st = stat()
            if lstat(root.appending(path: path).path, &st) != 0 {
                // A sparse checkout leaves skip-worktree files out on purpose; a missing assumed file was deleted.
                if assumed || ![ENOENT, ENOTDIR].contains(errno) { hidden += 1 }
            } else if (st.st_mode & S_IFMT) != S_IFREG {
                hidden += 1
            } else {
                present.append(path)
            }
        }
        guard !present.isEmpty else { return hidden }
        guard present.count <= 500 else { return nil }
        var staged = [String: String]()
        for record in try await git.fields(["ls-files", "-s", "-z", "--"] + present) {
            let parts = record.split(separator: "\t", maxSplits: 1)
            let meta = parts.first?.split(separator: " ") ?? []
            if parts.count == 2, meta.count == 3 { staged[String(parts[1])] = String(meta[1]) }
        }
        let hashes = try await git.string(["hash-object", "--no-filters", "--"] + present).split(
            separator: "\n")
        guard hashes.count == present.count else { return nil }
        for (path, hash) in zip(present, hashes) where staged[path] != String(hash) { hidden += 1 }
        return hidden
    }

    /// Initialized submodules and what keeps them: unpushed commits, or a check that failed or ran out of time.
    static func submodules(in root: URL) async throws -> (paths: [String], problems: [String]) {
        var st = stat()
        guard lstat(root.appending(path: ".gitmodules").path, &st) == 0 else { return ([], []) }
        let config = try? await Git(at: root).run(
            ["config", "-z", "-f", ".gitmodules", "--get-regexp", #"^submodule\..*\.path$"#],
            accepting: [0, 1],
            limit: 1 << 20, timeout: 10)
        guard let config, !config.truncated else { return ([], ["Couldn’t read .gitmodules"]) }
        let paths = try config.out.nulFields().compactMap { record in
            record.split(separator: "\n", maxSplits: 1).dropFirst().first.map(String.init)
        }
        var problems = [String]()
        for path in paths.prefix(50) {
            let folder = root.appending(path: path, directoryHint: .isDirectory)
            guard lstat(folder.appending(path: ".git").path, &st) == 0 else { continue }
            var git = Git(at: folder)
            git.settings = ["--git-dir=.git"]
            let count = try? await git.run(
                ["rev-list", "--count", "HEAD", "--not", "--remotes"], limit: 4096, timeout: 20)
            switch count.flatMap({
                Int(String(decoding: $0.out, as: UTF8.self).trimmingCharacters(in: .newlines))
            }) {
            case 0?: break
            case let n?:
                problems.append(
                    "Submodule \(path) has \(n == 1 ? "1 unpushed commit" : "\(n) unpushed commits")")
            case nil: problems.append("Couldn’t check submodule \(path)")
            }
        }
        if paths.count > 50 { problems.append("Couldn’t check \(paths.count - 50) more submodules") }
        return (paths, problems)
    }

    /// Git checkouts at most four levels inside `root` that aren't its submodules, relative to `root`. Build output
    /// and dependency folders aren't entered: ignored ones are checked by `IgnoredFiles`, and anything else shows up
    /// as untracked. Nil when the walk couldn't finish.
    static func nestedRepositories(in root: URL, except submodules: [String], deadline: Date) -> [String]? {
        let paths = [strdup(root.path), nil]
        defer { free(paths[0]) }
        guard
            let stream = fts_open(
                paths.map { UnsafeMutablePointer($0) }, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR | FTS_NOSTAT, nil)
        else { return nil }
        defer { fts_close(stream) }
        let skip = Set(submodules.map { $0.split(separator: "/").joined(separator: "/") })
        let prefix = root.path.count + 1
        var found = [String]()
        var count = 0
        while let entry = fts_read(stream) {
            count += 1
            if count & 1023 == 0, Date() > deadline { return nil }
            let info = Int32(entry.pointee.fts_info)
            if info == FTS_DNR || info == FTS_ERR { return nil }
            let level = Int(entry.pointee.fts_level)
            guard level > 0, info != FTS_DP else { continue }
            let path = String(cString: entry.pointee.fts_path)
            let name = path.split(separator: "/").last.map(String.init) ?? ""
            if name == ".git" {
                if info == FTS_D { fts_set(stream, entry, FTS_SKIP) }
                guard level > 1 else { continue }
                let folder = String(path.dropFirst(prefix).dropLast(5))
                if !skip.contains(folder) { found.append(folder + "/") }
                continue
            }
            if info == FTS_D, level >= 4 || IgnoredFiles.rebuildableDirectory(name) {
                fts_set(stream, entry, FTS_SKIP)
            }
        }
        return found.sorted()
    }

    private static func gitdir(of checkout: URL) -> URL? {
        guard let text = try? String(contentsOfFile: checkout.appending(path: ".git").path, encoding: .utf8),
            text.hasPrefix("gitdir: ")
        else { return nil }
        let link = text.dropFirst(8).trimmingCharacters(in: .newlines)
        return URL(filePath: link, directoryHint: .isDirectory, relativeTo: checkout).standardizedFileURL
    }

    /// True when `head` is in `base`, or when a three-way merge of `head` into `base` would leave `base` unchanged.
    /// The merge is evaluated path by path with `merge-file -p`, which writes nothing, so no object in the
    /// repository is created or freshened. Renames aren't detected, which can only make the answer more cautious.
    static func landed(_ head: String, in base: String, _ git: Git) async throws -> Bool {
        let ancestor = try await git.run(["merge-base", "--is-ancestor", head, base], accepting: [0, 1])
        if ancestor.status == 0 { return true }
        let bases = try await git.run(["merge-base", "--all", base, head], accepting: [0, 1])
        let found = String(decoding: bases.out, as: UTF8.self).split(separator: "\n")
        guard bases.status == 0, found.count == 1 else { return false }
        let branch = try await changes(String(found[0]), head, git)
        let gap = try await changes(head, base, git)
        let overlap = branch.keys.filter { gap[$0] != nil }
        guard overlap.count <= mergeLimit else { return false }
        for path in overlap {
            guard let before = branch[path], let after = gap[path], before.new == after.old,
                let original = before.old, let ours = after.new, let theirs = after.old,
                [original.mode, ours.mode].allSatisfy({ $0 == theirs.mode }),
                ["100644", "100755"].contains(theirs.mode)
            else { return false }
            let merged = try await git.run(
                ["merge-file", "-p", "--object-id", ours.oid, original.oid, theirs.oid], accepting: Set(0...255)
            )
            guard merged.status == 0, !merged.truncated else { return false }
            let hash = try await git.run(["hash-object", "--no-filters", "--stdin"], input: merged.out)
            guard String(decoding: hash.out, as: UTF8.self).trimmingCharacters(in: .newlines) == ours.oid
            else { return false }
        }
        return true
    }

    struct Blob: Equatable {
        let mode: String
        let oid: String
    }

    /// Paths that differ between two commits, with each side's blob (nil when absent).
    private static func changes(_ from: String, _ to: String, _ git: Git) async throws
        -> [String: (old: Blob?, new: Blob?)]
    {
        let fields = try await git.fields([
            "diff-tree", "-r", "-z", "--no-renames", "--no-abbrev", "--ignore-submodules=none", from, to,
        ])
        var result = [String: (old: Blob?, new: Blob?)]()
        var index = 0
        while index + 1 < fields.count {
            let meta = fields[index].dropFirst().split(separator: " ").map(String.init)
            index += 2
            guard meta.count >= 4 else { throw Failure("Git returned an unexpected comparison.") }
            func blob(_ mode: String, _ oid: String) -> Blob? {
                mode == "000000" ? nil : Blob(mode: mode, oid: oid)
            }
            result[fields[index - 1]] = (blob(meta[0], meta[2]), blob(meta[1], meta[3]))
        }
        return result
    }

    /// Runs the jobs `prepare` returns with at most six at a time. `prepare` runs on the calling task in order,
    /// so it may keep state; nil skips an item. Failed jobs count as skipped; cancellation propagates.
    private static func bounded<Item, Value: Sendable>(
        _ items: [Item], _ prepare: (Item) -> (@Sendable () async throws -> Value?)?
    ) async throws -> (results: [Value], skipped: Int) {
        var results = [Value]()
        var skipped = 0
        try await withThrowingTaskGroup(of: Value?.self) { group in
            var active = 0
            var queue = items.makeIterator()
            while true {
                while active < concurrency, let item = queue.next() {
                    guard let job = prepare(item) else { continue }
                    active += 1
                    group.addTask {
                        do {
                            return try await job()
                        } catch {
                            try Task.checkCancellation()
                            return nil
                        }
                    }
                }
                guard active > 0, let value = try await group.next() else { break }
                active -= 1
                if let value { results.append(value) } else { skipped += 1 }
            }
        }
        return (results, skipped)
    }

    /// File-system walks block, so keep them off the cooperative pool. The survey's cache goes along.
    private static func offload<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        let cache = SurveyCache.current
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: SurveyCache.$current.withValue(cache) { work() })
            }
        }
    }
}

/// Splits the ignored files `git worktree remove` would delete into rebuildable output and precious files, from a
/// fixed table. Rebuildable means a package manager, compiler, test runner or generator recreates it from tracked
/// files, or that it holds nothing but symbolic links, so removal deletes only the links (agents link a worktree's
/// `.context` or `node_modules` to the main checkout's). Precious is everything else: `.env*`, `*.local`, `.context` (agent research), keys (`*.pem`, `*.key`,
/// `id_*`), databases (`*.sqlite`, `*.db`), notes and any name MUTX doesn't know.
package enum IgnoredFiles {
    /// Folders whose whole content is dependency, build or cache output. Matched as any path component, lowercase.
    /// `.cache` counts because every entry here is inside a checkout, never a home-level cache.
    static let rebuildableDirectories: Set<String> = [
        "node_modules", ".venv", "venv", ".build", "target", "dist", "build", "out", ".next", ".nuxt", ".turbo",
        ".svelte-kit", ".astro", ".parcel-cache", ".vite", ".expo", "coverage", ".nyc_output", "__pycache__",
        ".eggs", ".mypy_cache", ".ruff_cache", ".pytest_cache", ".tox", ".nox", ".hypothesis", ".gradle",
        "deriveddata", ".swiftpm", "pods", ".dart_tool", ".cache",
    ]
    static let rebuildableDirectorySuffixes = [".egg-info"]
    static let rebuildableFiles: Set<String> = [".ds_store", ".eslintcache"]
    static let rebuildableFileSuffixes = [".pyc", ".pyo", ".tsbuildinfo"]
    /// Xcode projects count only when a generator's manifest sits beside them: XcodeGen's `project.yml` or
    /// `project.json`, or Tuist's `Project.swift`. A hand-made project is precious.
    static let generatedProjects = [".xcodeproj", ".xcworkspace"]
    static let projectManifests = ["project.yml", "project.json", "Project.swift"]

    /// `entries` as `git status --ignored=matching` lists them, relative to `root`; folders end in "/". A
    /// rebuildable folder that holds a Git checkout, such as a nested worktree, is precious, and so is one the walk
    /// couldn't finish by `deadline`. SwiftPM's own clones in `.build/checkouts` and `.build/repositories` are rebuilt.
    package static func classify(_ entries: [String], in root: URL, deadline: Date) -> (
        precious: [String], rebuildable: [String]
    ) {
        var precious = [String]()
        var rebuildable = [String]()
        for entry in entries {
            if onlyLinks(root.appending(path: entry), deadline: deadline) == true
                || isRebuildable(entry, in: root)
                    && !(entry.hasSuffix("/")
                        && holdsCheckout(root.appending(path: entry), deadline: deadline) != false)
            {
                rebuildable.append(entry)
            } else {
                precious.append(entry)
            }
        }
        return (precious, rebuildable)
    }

    /// The entries removal would lose for good. For the executor's last check before `git worktree remove`.
    package static func precious(_ entries: [String], in root: URL, deadline: Date) -> [String] {
        classify(entries, in: root, deadline: deadline).precious
    }

    /// True when `entry` is, or is inside, rebuildable output by name alone (plus the manifest check for projects).
    static func isRebuildable(_ entry: String, in root: URL) -> Bool {
        let parts = entry.split(separator: "/").map(String.init)
        for (index, part) in parts.enumerated() {
            let name = part.lowercased()
            if index < parts.count - 1 || entry.hasSuffix("/") {
                if rebuildableDirectory(part) { return true }
                if generatedProjects.contains(where: name.hasSuffix) {
                    let folder = parts[..<index].reduce(root) {
                        $0.appending(path: $1, directoryHint: .isDirectory)
                    }
                    var st = stat()
                    if projectManifests.contains(where: { lstat(folder.appending(path: $0).path, &st) == 0 }) {
                        return true
                    }
                }
            } else if rebuildableFiles.contains(name) || rebuildableFileSuffixes.contains(where: name.hasSuffix)
                || rebuildableDirectory(part)
            {
                // Without a trailing slash a dependency folder name is a link, such as a worktree's `node_modules`
                // pointing at the main checkout's. Removal deletes only the link.
                return true
            }
        }
        return false
    }

    static func rebuildableDirectory(_ name: String) -> Bool {
        let name = name.lowercased()
        return rebuildableDirectories.contains(name)
            || rebuildableDirectorySuffixes.contains(where: name.hasSuffix)
    }

    /// True when `url` is a symbolic link, or a folder whose every entry below is a link or a folder. Nil when the
    /// walk couldn't finish by `deadline`. Never follows links, so their targets are never at stake.
    static func onlyLinks(_ url: URL, deadline: Date) -> Bool? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        switch st.st_mode & S_IFMT {
        case S_IFLNK: return true
        case S_IFDIR: break
        default: return false
        }
        let paths = [strdup(url.path), nil]
        defer { free(paths[0]) }
        guard
            let stream = fts_open(
                paths.map { UnsafeMutablePointer($0) }, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil)
        else {
            return nil
        }
        defer { fts_close(stream) }
        var count = 0
        while let entry = fts_read(stream) {
            count += 1
            if count & 1023 == 0, Date() > deadline { return nil }
            switch Int32(entry.pointee.fts_info) {
            case FTS_D, FTS_DP, FTS_SL, FTS_SLNONE: continue
            case FTS_DNR, FTS_ERR, FTS_NS, FTS_DC: return nil
            default: return false
            }
        }
        return true
    }

    /// True when a `.git` entry exists anywhere below `url`, nil when the walk couldn't finish.
    static func holdsCheckout(_ url: URL, deadline: Date) -> Bool? {
        let paths = [strdup(url.path), nil]
        defer { free(paths[0]) }
        guard
            let stream = fts_open(
                paths.map { UnsafeMutablePointer($0) }, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR | FTS_NOSTAT, nil)
        else {
            return nil
        }
        defer { fts_close(stream) }
        var count = 0
        while let entry = fts_read(stream) {
            count += 1
            if count & 1023 == 0, Date() > deadline { return nil }
            let info = Int32(entry.pointee.fts_info)
            if info == FTS_DNR || info == FTS_ERR { return nil }
            let path = String(cString: entry.pointee.fts_path)
            if path.hasSuffix("/.git") { return true }
            if info == FTS_D, path.hasSuffix("/.build/checkouts") || path.hasSuffix("/.build/repositories") {
                fts_set(stream, entry, FTS_SKIP)
            }
        }
        return false
    }
}

extension Array where Element == String {
    fileprivate var pair: (String, String?) { (first ?? "", count > 1 ? self[1] : nil) }
}
