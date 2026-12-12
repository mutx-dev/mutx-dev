import Darwin
import Foundation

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
    package let dirty: Bool
    /// Commits reachable from HEAD that no remote-tracking ref contains.
    package let unpushed: Int
    /// The default branch landing is measured against, such as "origin/main". Nil when none exists.
    package let base: String?
    /// HEAD is in `base`, or merging it into `base` would change nothing (squash merges).
    package let landed: Bool
    package let upstreamGone: Bool
    /// Newest of the HEAD file, its reflog, the index and every file in the tree.
    package let lastActivity: Date?
    package let bytes: Int64
    /// False when the tree walk stopped early, so `bytes` and `lastActivity` are lower bounds.
    package let measured: Bool
    package let holder: Liveness.Holder?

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
    package var id: String { path.path }
}

package struct WorktreeSurvey: Sendable {
    package struct Prunable: Sendable, Hashable {
        package let commonDir: URL
        package let mainCheckout: URL
        /// Registered paths Git reports as prunable. Locked entries are never prunable.
        package let paths: [String]
    }
    /// Linked worktrees, most bytes first. Main checkouts, bare repositories and submodules are not listed.
    package let records: [WorktreeRecord]
    package let orphans: [WorktreeOrphan]
    package let prunable: [Prunable]
    /// Checkouts or repositories that couldn't be inspected in time or at all.
    package let skipped: Int
}

/// Finds linked worktrees across agent harnesses, temporary folders and the user's project folders.
/// Uses read-only Git commands with optional locks off, so the index and object metadata stay untouched.
package enum WorktreeCensus {
    package static let sharedTemporary = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
    private static let concurrency = 6
    private static let repositoryBudget: TimeInterval = 180
    private static let walkBudget: TimeInterval = 30
    private static let mergeLimit = 50

    /// Linked worktrees for display, most bytes first.
    package static func scan(_ context: TidyContext) async throws -> [WorktreeRecord] {
        try await survey(context).records
    }

    /// The full census. Rules evaluated for the same context share one scan.
    package static func survey(_ context: TidyContext, shared: URL = sharedTemporary) async throws
        -> WorktreeSurvey
    {
        let key =
            [context.home.path, context.temporary.path, shared.path, "\(context.now.timeIntervalSince1970)"]
            + context.projectFolders.map(\.path)
        return try await memo.value(for: key.joined(separator: "\u{1F}")) {
            try await measure(context, shared: shared)
        }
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
        let deadline = Date().addingTimeInterval(repositoryBudget)
        guard
            let record = try await inspect(
                entry, repo, context, temporaries: temporaries(context, shared), deadline: deadline)
        else { throw Failure("MUTX couldn’t inspect it.") }
        return record
    }

    /// The `.git` file of `url` when it points at a Git directory that no longer exists.
    static func deadLink(_ url: URL) -> String? {
        let marker = url.appending(path: ".git").path
        var st = stat()
        guard lstat(marker, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size < 4096,
            let text = try? String(contentsOfFile: marker, encoding: .utf8),
            text.hasPrefix("gitdir: ")
        else { return nil }
        let link = text.dropFirst(8).trimmingCharacters(in: .newlines)
        guard !link.isEmpty else { return nil }
        let target = URL(filePath: link, relativeTo: url).standardizedFileURL.path
        return lstat(target, &st) != 0 && errno == ENOENT ? target : nil
    }

    /// True for paths that iCloud Drive syncs. Folders ending in `.nosync` are excluded from sync.
    static func synced(_ url: URL, home: URL) -> Bool {
        let path = url.path
        for folder in ["Desktop", "Documents", "Library/Mobile Documents"] {
            let root = home.appending(path: folder).path
            guard path == root || path.hasPrefix(root + "/") else { continue }
            return !path.dropFirst(root.count).split(separator: "/").contains { $0.hasSuffix(".nosync") }
        }
        return false
    }

    static func harness(of url: URL, home: URL, temporaries: [URL]) -> WorktreeRecord.Harness {
        let path = url.path
        func under(_ root: String) -> Bool { path.hasPrefix(home.appending(path: root).path + "/") }
        if under(".codex/worktrees") || under("Documents/Codex.nosync") { return .codex }
        if path.contains("/.claude/worktrees/") { return .claude }
        if under(".cursor/worktrees") { return .cursor }
        if under(".t3/worktrees") { return .t3 }
        if temporaries.contains(where: { path.hasPrefix($0.path + "/") }) { return .tmp }
        return .human
    }

    /// Folders that agent harnesses fill with worktrees, and how deep their checkouts sit.
    static func harnessRoots(home: URL) -> [(URL, Int)] {
        [
            (".codex/worktrees", 2), (".claude/worktrees", 2), (".cursor/worktrees", 2), (".t3/worktrees", 2),
            ("Documents/Codex.nosync", 3),
        ].map { (home.appending(path: $0.0, directoryHint: .isDirectory), $0.1) }
    }

    // MARK: - Scan

    struct Entry: Sendable {
        let path: URL
        var head: String?
        var branch: String?
        var bare = false
        var locked = false
        var lockReason: String?
        var prunable = false
    }

    struct Repo: Sendable {
        let common: URL
        let entries: [Entry]
        /// Full ref name of the default branch and its display name.
        let base: (ref: String, name: String)?
        let gone: Set<String>
        var main: URL { entries.first?.path ?? common.deletingLastPathComponent() }
    }

    private static let memo = Memo()

    private actor Memo {
        private var key: String?
        private var task: Task<WorktreeSurvey, any Error>?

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
            }
            do {
                return try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
            } catch {
                if self.key == key { self.task = nil }
                throw error
            }
        }
    }

    private static func temporaries(_ context: TidyContext, _ shared: URL) -> [URL] {
        [StorageLocation.physical(shared), StorageLocation.physical(context.temporary)]
    }

    private static func measure(_ context: TidyContext, shared: URL) async throws -> WorktreeSurvey {
        let temporaries = temporaries(context, shared)
        let roots =
            harnessRoots(home: context.home) + temporaries.map { ($0, 3) }
            + context.projectFolders.map { ($0.resolvingSymlinksInPath(), 3) }
        let found = await offload { roots.flatMap { checkouts(under: $0.0, depth: $0.1) } }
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

        var started = [String: Date]()
        var jobs = [(Entry, Repo)]()
        for repo in repos.results {
            for entry in repo.entries.dropFirst() where !entry.bare && !entry.prunable {
                jobs.append((entry, repo))
            }
        }
        // Each repository gets a fixed budget from its first inspection; later worktrees are skipped, not guessed.
        let inspected = try await bounded(jobs) { job -> (@Sendable () async throws -> WorktreeRecord?)? in
            let (entry, repo) = job
            let start = started[repo.common.path] ?? Date()
            started[repo.common.path] = start
            let deadline = start.addingTimeInterval(repositoryBudget)
            return {
                guard Date() < deadline else { return nil }
                return try await inspect(entry, repo, context, temporaries: temporaries, deadline: deadline)
            }
        }

        let agents = orphans.filter {
            ![.human, .tmp].contains(harness(of: $0.key, home: context.home, temporaries: temporaries))
        }
        let measuredOrphans = try await bounded(agents.sorted { $0.key.path < $1.key.path }) {
            item -> (@Sendable () async throws -> WorktreeOrphan?)? in
            let (url, gitdir) = (item.key, item.value)
            return {
                let stats = await offload {
                    TreeStats.measure(url, deadline: Date().addingTimeInterval(walkBudget))
                }
                return WorktreeOrphan(
                    path: url, gitdir: gitdir,
                    harness: harness(of: url, home: context.home, temporaries: temporaries), bytes: stats.bytes,
                    lastActivity: stats.newest, measured: stats.complete)
            }
        }

        var records = [String: WorktreeRecord]()
        for record in inspected.results { records[record.path.path] = record }
        let prunable = repos.results.compactMap { repo -> WorktreeSurvey.Prunable? in
            let paths = repo.entries.filter { $0.prunable && !$0.locked }.map(\.path.path)
            return paths.isEmpty ? nil : .init(commonDir: repo.common, mainCheckout: repo.main, paths: paths)
        }
        return WorktreeSurvey(
            records: records.values.sorted { ($0.bytes, $1.path.path) > ($1.bytes, $0.path.path) },
            orphans: measuredOrphans.results.sorted { $0.bytes > $1.bytes },
            prunable: prunable,
            skipped: resolved.skipped + extra.skipped + repos.skipped + inspected.skipped
                + measuredOrphans.skipped)
    }

    /// Directories at most `depth` levels below `root` that contain a `.git` entry. Never follows symlinks,
    /// never crosses devices and never descends into a checkout.
    static func checkouts(under root: URL, depth: Int) -> [URL] {
        var top = stat()
        guard lstat(root.path, &top) == 0, (top.st_mode & S_IFMT) == S_IFDIR else { return [] }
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
            guard level < depth, let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
            else { continue }
            for name in names where !ProjectDiscovery.isIgnoredDirectory(name) {
                let child = folder.appending(path: name, directoryHint: .isDirectory)
                var st = stat()
                guard lstat(child.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_dev == top.st_dev
                else { continue }
                pending.append((child, level + 1))
            }
        }
        return found
    }

    /// The common Git directory of the checkout at `url`, without falling back to a parent repository.
    private static func commonDir(of url: URL) async throws -> URL? {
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

    static func load(_ common: URL) async throws -> Repo {
        let git = repository(common)
        let fields = try await git.fields(["worktree", "list", "--porcelain", "-z"])
        var entries = [Entry]()
        for field in fields {
            if field.hasPrefix("worktree ") {
                let path = URL(filePath: String(field.dropFirst(9)), directoryHint: .isDirectory)
                entries.append(Entry(path: StorageLocation.physical(path)))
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
        let branch =
            originHead
            ?? ["main", "master"].first {
                names.contains("refs/heads/" + $0) || names.contains("refs/remotes/origin/" + $0)
            }
        let base: (ref: String, name: String)? = branch.flatMap { branch in
            if names.contains("refs/remotes/origin/" + branch) {
                return ("refs/remotes/origin/" + branch, "origin/" + branch)
            }
            return names.contains("refs/heads/" + branch) ? ("refs/heads/" + branch, branch) : nil
        }
        return Repo(common: common, entries: entries, base: base, gone: gone)
    }

    private static func inspect(
        _ entry: Entry, _ repo: Repo, _ context: TidyContext, temporaries: [URL], deadline: Date
    ) async throws -> WorktreeRecord? {
        var st = stat()
        guard let head = entry.head, head.isObjectID, head.contains(where: { $0 != "0" }),
            lstat(entry.path.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR
        else { return nil }
        var git = Git(at: entry.path)
        git.settings = ["--git-dir=.git"]
        let status = try await git.run(
            ["status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignore-submodules=none"],
            limit: 4096, timeout: 60)
        let count = try await git.text("rev-list", "--count", head, "--not", "--remotes")
        guard let unpushed = Int(count) else { throw Failure("Git returned an unexpected commit count.") }
        var landed = false
        if let base = repo.base { landed = try await self.landed(head, in: base.ref, git) }

        var newest: Date?
        if let gitdir = gitdir(of: entry.path) {
            for name in ["HEAD", "index", "logs/HEAD"] where lstat(gitdir.appending(path: name).path, &st) == 0
            {
                let date = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
                newest = max(newest ?? date, date)
            }
        }
        let path = entry.path
        let stats = await offload {
            TreeStats.measure(path, deadline: min(deadline, Date().addingTimeInterval(walkBudget)))
        }
        if let tree = stats.newest { newest = max(newest ?? tree, tree) }
        return WorktreeRecord(
            path: entry.path, commonDir: repo.common, mainCheckout: repo.main,
            branch: entry.branch.map { String($0.dropFirst("refs/heads/".count)) }, head: head,
            harness: harness(of: entry.path, home: context.home, temporaries: temporaries),
            locked: entry.locked, lockReason: entry.lockReason, dirty: !status.out.isEmpty, unpushed: unpushed,
            base: repo.base?.name, landed: landed, upstreamGone: entry.branch.map(repo.gone.contains) ?? false,
            lastActivity: newest, bytes: stats.bytes, measured: stats.complete,
            holder: context.liveness.holder(of: entry.path))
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

    /// File-system walks block, so keep them off the cooperative pool.
    private static func offload<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: work()) }
        }
    }
}

extension Array where Element == String {
    fileprivate var pair: (String, String?) { (first ?? "", count > 1 ? self[1] : nil) }
}
