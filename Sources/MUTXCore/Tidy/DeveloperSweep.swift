import CryptoKit
import Darwin
import Foundation

/// A one-shot local inventory. Finding a repository never authorizes moving it.
package struct DeveloperSweep: Sendable {
    package let repositories: [URL]
    package let findings: [TidyFinding]
    package let problems: [String]

    package static func scan(_ context: TidyContext) async -> Self {
        await collect(context, limitedTo: nil)
    }

    /// Deep only considers the two classes the regular survey already found. A legacy parent can
    /// produce a stricter, smaller child, but it can never authorize anything outside that parent.
    package static func review(_ survey: TidySurvey, in context: TidyContext) async -> Self {
        await collect(context, limitedTo: survey)
    }

    private static func collect(_ context: TidyContext, limitedTo survey: TidySurvey?) async -> Self {
        // Detached to keep the blocking walk off the caller's actor, at the caller's priority: a Sweep the person
        // is waiting on shouldn't queue behind background work.
        let task = Task.detached(priority: Task.currentPriority) {
            let discovery = DeveloperDiscovery()
            if let survey { return discovery.review(survey, in: context) }
            return discovery.walk(context)
        }
        let inventory = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        var findings = inventory.local
        var problems = inventory.problems
        // At most two Git processes per checkout for an ordinary monorepo, not two per cache.
        await withTaskGroup(of: [TidyFinding]?.self) { group in
            var iterator = inventory.inGit.makeIterator()
            func enqueue() {
                guard !Task.isCancelled, let (root, candidates) = iterator.next() else { return }
                group.addTask { try? await DeveloperOutputRule.ignored(candidates, at: root) }
            }
            for _ in 0..<3 { enqueue() }
            for await verified in group {
                if let verified {
                    findings += verified
                } else {
                    problems.insert(
                        "Some checkouts couldn’t be checked for tracked files. Their outputs were kept.")
                }
                enqueue()
            }
        }
        if !findings.isEmpty {
            do {
                let links = try await OutputLinks.discover(
                    context, repositories: inventory.repositories, checkouts: inventory.inGit)
                var idle = [TidyFinding]()
                for item in findings {
                    try Task.checkCancellation()
                    guard let target = item.url else { continue }
                    let users = links.users(of: target)
                    if !users.isEmpty {
                        guard let recipe = DeveloperRecipe.all.first(where: { $0.matches(target, item) }),
                            (try? await recipe.checkUsers(users, of: item, in: context)) != nil
                        else { continue }
                    }
                    idle.append(item)
                }
                findings = idle
            } catch {
                findings = []
                problems.insert("MUTX couldn’t check every shared dependency. Developer outputs were kept.")
            }
        }
        if Task.isCancelled {
            return Self(repositories: [], findings: [], problems: ["Developer scan cancelled."])
        }
        return Self(
            repositories: inventory.repositories.sorted { $0.path < $1.path },
            findings: TidyEngine.distinct(findings).sorted { $0.id < $1.id },
            problems: problems.sorted())
    }
}

/// Not registered in the scheduled rule list. Only a reviewed, one-time plan can use this rule.
struct DeveloperOutputRule: TidyRule {
    let id = "developer-outputs"
    let title = "Generated developer files"
    let summary = "Tool output with its build inputs still present, including projects outside Git."
    let group = TidyGroup.dependencies
    let safety = TidySafety.irreplaceable
    let defaultHours = 1

    func territory(in context: TidyContext) -> [URL] {
        context.projectFolders
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        let result = await DeveloperSweep.scan(context)
        try Task.checkCancellation()
        return result.findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        _ = try await validateForMove(finding, in: context)
    }

    /// The content proof can be slow. Return every checkout that depends on the output
    /// so the executor can check for new readers without repeating Git discovery.
    func validateForMove(_ finding: TidyFinding, in context: TidyContext) async throws -> [URL] {
        guard finding.rule == id, finding.action.kind == .trash, let target = finding.url,
            context.policy.mode(for: self) != .off,
            let recipe = DeveloperRecipe.all.first(where: { $0.matches(target, finding) })
        else { throw Failure("This is not a reviewed developer output.") }
        let project = recipe.project(for: target)
        guard Self.contains(project, in: context),
            !context.policy.fresh().protects(target), context.blocker(for: target) == nil
        else { throw Failure("The project is outside the chosen folders.") }
        let repo = try DeveloperDiscovery.repository(above: project)
        if let repo {
            guard context.liveness.holder(of: repo) == nil,
                try await Self.ignored([finding], at: repo).count == 1
            else { throw Failure("The checkout is active or Git no longer ignores the entire output.") }
        }
        let deep = finding.action.arguments.last == recipe.origin.id
        guard !deep || repo != nil else { throw Failure("The original checkout is no longer available.") }
        let links = try await OutputLinks.discover(context, checkouts: repo.map { [$0: [finding]] } ?? [:])
        var users = try await recipe.checkUsers(links.users(of: target), of: finding, in: context)
        let fresh = try recipe.inspect(
            project, repo: repo, context: context, reader: DirectoryReader(), deep: deep)
        try Toolchain.confirm(fresh, matches: finding)
        users.insert(target)
        users.insert(project)
        if let repo { users.insert(repo) }
        return users.sorted { $0.path < $1.path }
    }

    fileprivate static func contains(_ project: URL, in context: TidyContext) -> Bool {
        guard !project.pathComponents.contains(where: DeveloperDiscovery.excluded) else { return false }
        return context.projectFolders.contains {
            let root = StorageLocation.physical($0.standardizedFileURL).path
            return $0.isFileURL && root != "/" && root != context.home.path
                && !context.home.path.hasPrefix(root + "/")
                && (project.path == root || project.path.hasPrefix(root + "/"))
        }
    }

    /// Check both the current index and HEAD, including staged additions and staged removals.
    static func ignored(_ candidates: [TidyFinding], at repo: URL) async throws -> [TidyFinding] {
        let failure = Failure("Git couldn’t establish that this output is entirely untracked and ignored.")
        var git = Git(at: repo)
        git.settings = ["--git-dir=.git", "--work-tree=."]
        git.extra["GIT_LITERAL_PATHSPECS"] = "0"
        var byName = [String: TidyFinding]()
        for candidate in candidates {
            guard let path = candidate.path, path.hasPrefix(repo.path + "/") else { throw failure }
            let relative = String(path.dropFirst(repo.path.count + 1))
            guard !relative.contains(where: { "*?[]\\".contains($0) }) else { continue }
            byName["./" + relative + "/"] = candidate
        }
        guard !byName.isEmpty else { return [] }
        let input = Data((byName.keys.joined(separator: "\0") + "\0").utf8)
        let ignored = try await git.run(
            ["check-ignore", "-z", "--stdin"], accepting: [0, 1], input: input, timeout: 10)
        guard !ignored.truncated, ignored.err.isEmpty else { throw failure }
        let names = try ignored.out.nulFields()
        git.extra["GIT_ICASE_PATHSPECS"] = "1"
        var verified = [TidyFinding]()
        for index in stride(from: 0, to: names.count, by: 128) {
            let group = names[index..<min(index + 128, names.count)]
            let tracked = try await git.run(
                ["ls-files", "-z", "--cached", "--with-tree=HEAD", "--"] + group.map { String($0.dropLast()) },
                timeout: 10)
            guard !tracked.truncated, tracked.err.isEmpty else { throw failure }
            let paths = try tracked.out.nulFields().map { "./" + $0.lowercased() + "/" }
            for name in group {
                let key = name.lowercased()
                if let item = byName[name], !paths.contains(where: { $0.hasPrefix(key) }) {
                    verified.append(item)
                }
            }
        }
        return verified
    }
}

/// A process running in a linked worktree may not hold its main checkout's shared install open.
/// Use the same physical link inventory as the ordinary dependency rules, including deep repositories.
private struct OutputLinks {
    let destinations: [String: [URL]]

    static func discover(_ context: TidyContext, repositories: Set<URL> = [], checkouts: [URL: [TidyFinding]])
        async throws -> Self
    {
        let roots = context.projectFolders.filter {
            let path = StorageLocation.physical($0.standardizedFileURL).path
            return $0.isFileURL && path != "/" && path != context.home.path
                && !context.home.path.hasPrefix(path + "/")
        }
        let known = Set(roots.map(\.path))
        let extra = repositories.filter { !known.contains($0.path) }.sorted { $0.path < $1.path }
        let search = try await DependencyScan.discover(roots + extra, context: context)
        let incomplete = Failure("MUTX couldn’t check every checkout sharing this folder.")
        guard search.stopped == nil else { throw incomplete }
        var destinations = search.links
        var additional = Set<URL>()
        for (repo, candidates) in checkouts {
            try Task.checkCancellation()
            let users = DependencyScan.linkedWorktrees(of: repo.appending(path: ".git"))
            guard !users.isEmpty else { continue }
            // A selected package may sit below its repository. When acting, also pick up fresh
            // worktrees or links that appeared since the survey or an earlier action.
            if !repositories.contains(repo) { additional.formUnion(users) }
            for item in candidates {
                guard let target = item.url,
                    let recipe = DeveloperRecipe.all.first(where: { $0.matches(target, item) })
                else { continue }
                let project = recipe.project(for: target)
                guard project.path.hasPrefix(repo.path + "/") else { continue }
                let relative = String(project.path.dropFirst(repo.path.count + 1))
                // A package deep in a monorepo can be beyond the normal link walk's depth limit.
                guard relative.split(separator: "/").count >= DependencyScan.depth else { continue }
                for user in users {
                    let mirror = user.appending(path: relative, directoryHint: .isDirectory)
                    if Toolchain.physical(mirror)?.path == mirror.path { additional.insert(mirror) }
                }
            }
        }
        if !additional.isEmpty {
            let current = DependencyScan.walk(additional.sorted { $0.path.count > $1.path.count })
            guard current.stopped == nil else { throw incomplete }
            destinations.merge(current.links, uniquingKeysWith: +)
        }
        return Self(destinations: destinations)
    }

    func users(of target: URL) -> Set<URL> {
        let path = target.path
        var users = Set<URL>()
        for (destination, links) in destinations
        where destination == path || destination.hasPrefix(path + "/") || path.hasPrefix(destination + "/") {
            users.formUnion(links)
        }
        return users
    }
}

private struct DeveloperScanResult: Sendable {
    var repositories = Set<URL>()
    var local = [TidyFinding]()
    var inGit = [URL: [TidyFinding]]()
    var problems = Set<String>()
}

struct DeveloperDiscovery {
    let reader = DirectoryReader()
    let outputReader = DirectoryReader()
    private static let skip: Set<String> = [
        ".git", ".hg", ".svn", ".jj", ".trash", ".codex", ".claude", ".cursor", ".context", ".idea",
        "sessions", "archived_sessions", "node_modules", ".venv", "venv", ".tox", ".nox", "pods",
        ".pnpm", ".yarn", ".bundle", ".gradle", ".terraform", ".dart_tool", ".next", ".nuxt",
        ".turbo", ".parcel-cache", ".mypy_cache", ".ruff_cache", ".pytest_cache", "__pycache__",
        ".build", ".swiftpm", ".zig-cache", ".vite", ".angular", ".svelte-kit", ".terraform.d", ".cache",
        ".gocache",
    ]

    private static let manifests: Set<String> = [
        "package.json", "Package.swift", "Cargo.toml", "CMakeLists.txt", "pyproject.toml", "pubspec.yaml",
        "build.gradle", "build.gradle.kts", "pom.xml", "build.zig", "mix.exs", "Gemfile",
    ]
    /// Only prune these *inside* a recognized project. A top-level Developer/Media or Scratch/build
    /// can instead be an arbitrary collection of projects. Never treat these names as removal evidence.
    private static let bulky: Set<String> = [
        "build", "dist", "deriveddata", "target", "obj", "_build", "out", "intermediates.noindex",
        "modulecache.noindex", "index.noindex", "bin", "assets", "images", "videos", "audio", "media",
        "fonts", "textures", "screenshots", "renders", "sprites", "thumbnails",
    ]

    static func excluded(_ name: String) -> Bool {
        let folded = name.lowercased()
        return skip.contains(folded) || TidyPolicy.keeps(name)
            || [
                ".app", ".framework", ".xcarchive", ".bundle", ".dsym", ".xcassets", ".xcresult",
                ".xcframework",
            ].contains {
                folded.hasSuffix($0)
            }
    }

    /// A chosen folder can be a package *inside* a checkout. A gitfile makes this a linked worktree
    /// or submodule, neither of which this rule can clean.
    static func repository(above folder: URL) throws -> URL? {
        var path = folder.path
        while path != "/" {
            var info = stat()
            if lstat(path + "/.git", &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else {
                    throw Failure("This is a linked worktree or a submodule.")
                }
                return URL(filePath: path, directoryHint: .isDirectory)
            }
            guard errno == ENOENT else { throw Failure("The Git directory couldn’t be checked.") }
            path = (path as NSString).deletingLastPathComponent
        }
        return nil
    }

    fileprivate func review(_ survey: TidySurvey, in original: TidyContext) -> DeveloperScanResult {
        var found = DeveloperScanResult()
        let rule = DeveloperOutputRule()
        guard original.policy.mode(for: rule) != .off else { return found }
        guard survey.liveness.complete, original.liveness.summary.complete else {
            found.problems.insert("Some processes couldn’t be checked. Developer outputs were kept.")
            return found
        }
        let context = TidyContext(
            home: original.home, temporary: original.temporary,
            now: min(original.now, survey.date), liveness: original.liveness, policy: original.policy.fresh(),
            projectFolders: original.projectFolders)
        let allowed: Set<String> = [IdleDependenciesRule().id, IdleBuildOutputsRule().id]
        var seen = Set<String>()
        for item in survey.candidates where allowed.contains(item.rule) {
            if Task.isCancelled { break }
            guard item.action == .trash, let folder = item.url,
                let recipes = DeveloperRecipe.byFolder[folder.lastPathComponent],
                seen.insert(folder.path).inserted
            else { continue }
            let project = folder.deletingLastPathComponent()
            guard DeveloperOutputRule.contains(project, in: context),
                context.blocker(for: folder) == nil,
                (try? Fingerprint.of(folder)) == item.fingerprint,
                let repo = try? Self.repository(above: project),
                context.liveness.holder(of: repo) == nil
            else { continue }
            for recipe in recipes where recipe.origin.id == item.rule {
                if let verified = try? recipe.inspect(
                    project, repo: repo, context: context,
                    reader: outputReader, deep: true)
                {
                    found.inGit[repo, default: []].append(verified)
                    if recipe.path == folder.lastPathComponent { break }
                }
            }
        }
        return found
    }

    fileprivate func walk(_ context: TidyContext) -> DeveloperScanResult {
        let rule = DeveloperOutputRule()
        let enabled = context.policy.mode(for: rule) != .off && context.liveness.summary.complete
        var found = DeveloperScanResult()
        if !context.liveness.summary.complete {
            found.problems.insert("Some processes couldn’t be checked. Developer outputs were kept.")
        }
        let previous = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        setiopolicy_np(
            IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer {
            if previous >= 0 {
                setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, previous)
            }
        }

        var roots = [DiscoveryWalk.Job]()
        let protected = Set(context.policy.protected.map { $0.lowercased() })
        var builtIns = context.policy.fresh()
        builtIns.protected = []
        for chosen in rule.territory(in: context) {
            let root = StorageLocation.physical(chosen.standardizedFileURL)
            guard chosen.isFileURL, !root.path.utf8.contains(0), !builtIns.protects(root),
                !root.pathComponents.contains(where: Self.excluded),
                Toolchain.physical(root)?.path == root.path,
                !protected.contains(where: { root.path.lowercased().hasPrefix($0 + "/") }),
                let info = Toolchain.info(root), info.st_flags & UInt32(SF_DATALESS) == 0
            else { continue }
            do {
                let enclosing = try Self.repository(above: root.deletingLastPathComponent())
                roots.append((root.path, info.st_dev, enclosing))
            } catch { found.problems.insert(DiscoveryWalk.incomplete) }
        }
        let walk = DiscoveryWalk(context: context, enabled: enabled, protected: protected, found: found)
        // One root at a time, the last first, so a chosen folder inside another is claimed by its own choice, as
        // a single depth-first stack would.
        for root in roots.reversed() {
            guard !Task.isCancelled else { break }
            walk.run(root)
        }
        return walk.found
    }

    fileprivate static func isManifest(_ name: String) -> Bool { manifests.contains(name) }
    fileprivate static func isBulky(_ name: String) -> Bool { bulky.contains(name.lowercased()) }
}

/// Discovery's walk, on a few threads. Folders are independent, so each thread walks a subtree depth-first and hands
/// folders it hasn't reached yet to idle threads. What it finds doesn't depend on the order, and each folder is listed
/// once.
private final class DiscoveryWalk: @unchecked Sendable {
    typealias Job = (path: String, device: dev_t, repo: URL?)
    static let incomplete = "Some developer folders couldn’t be read completely. They were kept."

    let context: TidyContext
    let enabled: Bool
    let protected: Set<String>
    private let pool = WorkPool<Job>(workers: Inventory.workers)
    private let lock = NSLock()
    private var seen = Set<DiskKey>()
    private var result: DeveloperScanResult

    init(context: TidyContext, enabled: Bool, protected: Set<String>, found: DeveloperScanResult) {
        self.context = context
        self.enabled = enabled
        self.protected = protected
        result = found
    }

    var found: DeveloperScanResult { lock.withLock { result } }

    /// Walks `root` and everything below it, stopping early when the calling task is cancelled.
    func run(_ root: Job) {
        _ = descriptorsReady
        pool.add(root)
        try? pool.run({ self.walk($0) }, tick: { if Task.isCancelled { throw CancellationError() } })
        _ = pool.drain()
    }

    /// Iterative, no depth cap. Read names and metadata in bulk, never open source or session files.
    private func walk(_ first: Job) {
        let reader = DirectoryReader()
        let outputReader = DirectoryReader()
        var found = DeveloperScanResult()
        defer {
            lock.withLock {
                result.repositories.formUnion(found.repositories)
                result.local += found.local
                result.inGit.merge(found.inGit, uniquingKeysWith: +)
                result.problems.formUnion(found.problems)
            }
        }
        var pending = [first]
        while let job = pending.popLast() {
            if pool.isStopped { break }
            // The shallowest folders waiting here are the biggest pieces of work, so those go to idle threads.
            while !pending.isEmpty, pool.wantsWork { pool.add(pending.removeFirst()) }
            guard protected.isEmpty || !protected.contains(job.path.lowercased()), !AppData.closed(job.path)
            else { continue }
            let fd = open(job.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { found.problems.insert(Self.incomplete); continue }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == job.device, info.st_uid == geteuid(),
                info.st_flags & UInt32(SF_DATALESS) == 0, lock.withLock({ seen.insert(DiskKey(info)).inserted })
            else { continue }
            var children = [String]()
            var git = false, skip = false, head = false, failed = false
            var hasManifest = job.repo != nil
            var count = 0
            let status = try? reader.read(fd) { entry in
                count += 1
                if count & 1023 == 0, pool.isStopped { throw CancellationError() }
                guard !skip, let name = entry.name, entry.error == 0 else { failed = true; return }
                if name == ".git" {
                    git =
                        entry.type == S_IFDIR && !entry.isDataless && !entry.isMountPoint
                        && entry.info.st_dev == job.device && entry.info.st_uid == geteuid()
                    if !git { skip = true }
                } else if name == ".mutx-keep" || name == ".hg" || name == ".svn" || name == ".jj" {
                    skip = true
                } else if name == "HEAD" {
                    head = true
                } else if !hasManifest && entry.type == S_IFREG && DeveloperDiscovery.isManifest(name) {
                    hasManifest = true
                } else if entry.type == S_IFDIR, !entry.isDataless, !entry.isMountPoint,
                    entry.info.st_dev == job.device, entry.info.st_uid == geteuid()
                {
                    children.append(name)
                }
            }
            guard !skip else { continue }
            if git {
                var admin = stat()
                guard fstatat(fd, ".git/HEAD", &admin, AT_SYMLINK_NOFOLLOW) == 0,
                    admin.st_mode & S_IFMT == S_IFREG,
                    fstatat(fd, ".git/objects", &admin, AT_SYMLINK_NOFOLLOW) == 0,
                    admin.st_mode & S_IFMT == S_IFDIR,
                    fstatat(fd, ".git/refs", &admin, AT_SYMLINK_NOFOLLOW) == 0,
                    admin.st_mode & S_IFMT == S_IFDIR
                else { continue }
            }
            guard status == 0, !failed else { found.problems.insert(Self.incomplete); continue }
            if head && children.contains("objects") && children.contains("refs") { continue }
            let project = URL(filePath: job.path, directoryHint: .isDirectory)
            let repo = git ? project : job.repo
            if git && !context.policy.protects(project) { found.repositories.insert(project) }
            for name in children {
                if pool.isStopped { break }
                var generated = false
                if enabled, let recipes = DeveloperRecipe.byFolder[name],
                    repo.map({ context.liveness.holder(of: $0) == nil }) ?? true
                {
                    for recipe in recipes {
                        if let item = try? recipe.inspect(
                            project, repo: repo, context: context, reader: outputReader,
                            stopped: { self.pool.isStopped })
                        {
                            if recipe.path == name { generated = true }
                            if let repo {
                                found.inGit[repo, default: []].append(item)
                            } else {
                                found.local.append(item)
                            }
                        }
                    }
                }
                guard !generated, !DeveloperDiscovery.excluded(name) else { continue }
                if (git || hasManifest) && DeveloperDiscovery.isBulky(name) {
                    var marker = stat()
                    if fstatat(fd, name + "/.git", &marker, AT_SYMLINK_NOFOLLOW) != 0 { continue }
                }
                pending.append((job.path + "/" + name, job.device, repo))
            }
        }
    }
}

extension DeveloperSweep {
    /// For an ignored worktree entry, prove the exact directory, not just its name or one
    /// descendant. The worktree caller supplies its own Git, policy, activity and idle checks.
    static func generated(_ folder: URL, deadline: Date) -> Bool {
        guard let recipes = DeveloperRecipe.byLeaf[folder.lastPathComponent],
            !Task.isCancelled, Date() <= deadline, folder.isFileURL,
            !folder.pathComponents.contains(".git"), let (fd, _) = try? openRoot(folder)
        else { return false }
        defer { close(fd) }
        let reader = DirectoryReader()
        for recipe in recipes where folder.path.hasSuffix("/" + recipe.path) {
            let project = recipe.project(for: folder)
            if (try? recipe.prove(project, reader: reader, cutoff: .distantFuture, deadline: deadline)) != nil {
                return true
            }
        }
        return false
    }

    package static func rebuild(_ originalPath: String) -> String? {
        DeveloperRecipe.all.first { originalPath.hasSuffix("/" + $0.path) }?.rebuild
    }
}

/// Each alternative group needs a real local witness. No commands or values come out of project files.
private struct DeveloperRecipe: Sendable {
    let path: String
    let owner: String
    let rebuild: String
    let format: GeneratedFormat
    let requirements: [[String]]

    init(
        _ path: String, _ owner: String, _ rebuild: String, _ format: GeneratedFormat,
        _ requirements: [String]...
    ) {
        self.path = path
        self.owner = owner
        self.rebuild = rebuild
        self.format = format
        self.requirements = requirements
    }

    static let all: [Self] = {
        let python = ["pyproject.toml", "requirements*.txt", "setup.cfg", "Pipfile", "tox.ini"]
        let node = ["package.json"]
        let gradle = ["build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"]
        let apple = ["Package.swift", "*.xcodeproj/", "*.xcworkspace/"]
        let dotnet = ["*.csproj", "*.fsproj", "*.vbproj"]
        var recipes: [Self] = [
            Self("__pycache__", "Python", "Python rebuilds bytecode on the next import.", .bytecode),
            Self(
                ".pytest_cache", "pytest", "Run the project’s pytest suite again.", .pytest,
                python + ["pytest.ini"],
                [".pytest_cache/CACHEDIR.TAG"]),
            Self(
                ".mypy_cache", "mypy", "Check the project’s types with mypy again.", .mypy,
                python + ["mypy.ini"],
                [".mypy_cache/CACHEDIR.TAG"]),
            Self(
                ".ruff_cache", "Ruff", "Lint the project with Ruff again.", .ruff,
                python + ["ruff.toml", ".ruff.toml"],
                [".ruff_cache/CACHEDIR.TAG"]),
            Self(
                "node_modules", "npm", "Reinstall dependencies from the project’s npm lockfile.", .npm, node,
                ["package-lock.json", "npm-shrinkwrap.json"], ["node_modules/.package-lock.json"]),
            Self(
                "node_modules/.vite/deps", "Vite", "Start the Vite development server.", .vite, node,
                ["node_modules/.vite/deps/_metadata.json"]),
            Self(
                ".vite/deps", "Vite", "Start the Vite development server.", .vite, node,
                [".vite/deps/_metadata.json"]),
            Self(".next/cache/webpack", "Next.js", "Run the Next.js build again.", .webpack, node),
            Self("node_modules/.cache/webpack", "webpack", "Rebuild the project with webpack.", .webpack, node),
            Self(
                ".yarn/cache", "Yarn", "Reinstall dependencies from the project’s Yarn lockfile.", .yarn,
                node, ["yarn.lock"]),
            Self(".cache/go-build", "Go", "Rebuild the Go module.", .go, ["go.mod"]),
            Self(".gocache", "Go", "Rebuild the Go module.", .go, ["go.mod"]),
            Self(
                ".angular/cache", "Angular", "Rebuild the Angular workspace.", .webpack, node, ["angular.json"]),
            Self(
                ".parcel-cache", "Parcel", "Run the Parcel build again.", .parcel, node,
                [".parcel-cache/data.mdb"]),
            Self(
                ".turbo/cache", "Turborepo", "Rebuild the workspace with Turborepo.", .turbo, node,
                ["turbo.json"]),
            Self(
                ".build", "SwiftPM", "Build the package again with Swift Package Manager.", .swift,
                ["Package.swift"],
                [".build/build.db"],
                [".build/debug.yaml", ".build/release.yaml", ".build/workspace-state.json"]),
            Self(
                ".swiftpm/xcode/DerivedData/ModuleCache.noindex", "Xcode", "Build the package in Xcode again.",
                .modules,
                ["Package.swift"]),
            Self(
                "DerivedData/ModuleCache.noindex", "Xcode", "Build the project in Xcode again.", .modules, apple
            ),
            Self(
                "DerivedData/SDKStatCaches.noindex", "Xcode", "Build the project in Xcode again.", .sdk, apple),
            Self(
                "DerivedData/Build/Intermediates.noindex", "Xcode", "Build the project in Xcode again.", .swift,
                apple, ["DerivedData/Build/Intermediates.noindex/XCBuildData/"]),
            Self(
                "target", "Cargo", "Rebuild the Rust project with Cargo.", .rust, ["Cargo.toml"],
                ["target/.rustc_info.json"],
                ["target/CACHEDIR.TAG", "target/debug/.cargo-lock", "target/release/.cargo-lock"]),
            Self("target/classes", "Maven", "Compile the project with Maven.", .jvm, ["pom.xml"]),
            Self("target/test-classes", "Maven", "Compile the tests with Maven.", .jvm, ["pom.xml"]),
            Self("build/classes", "Gradle", "Run the Gradle classes task.", .jvm, gradle),
            Self(
                ".gradle", "Gradle", "Run the Gradle build again.", .gradle, gradle,
                [".gradle/buildOutputCleanup/cache.properties"]),
            Self(
                "build", "CMake", "Configure the build folder with CMake, then rebuild the project.", .cmake,
                ["CMakeLists.txt"],
                ["build/CMakeCache.txt"], ["build/CMakeFiles/"], ["build/build.ninja", "build/Makefile"]),
            Self(
                "obj", ".NET", "Rebuild the project with the .NET SDK.", .dotnet, dotnet,
                ["obj/project.assets.json"], ["obj/project.nuget.cache"]),
            Self(
                ".dart_tool/flutter_build", "Flutter",
                "Rebuild the app for the selected platform with Flutter.", .dart,
                ["pubspec.yaml"], ["pubspec.lock"], [".dart_tool/package_config.json"]),
            Self(
                ".terraform/providers", "Terraform", "Initialize Terraform with the existing lockfile.",
                .terraform,
                ["*.tf"], [".terraform.lock.hcl"]),
            Self(
                ".zig-cache", "Zig", "Rebuild the project with Zig.", .zig, ["build.zig"], [".zig-cache/o/"]),
            Self("_build", "Mix", "Recompile the Elixir project with Mix.", .elixir, ["mix.exs"], ["mix.lock"]),
            Self(
                "tmp/cache/bootsnap", "Bootsnap", "Start the Ruby application again.", .bootsnap,
                ["Gemfile"], ["Gemfile.lock"], ["tmp/cache/bootsnap/compile-cache-iseq/"]),
        ]
        for name in [".venv", "venv"] {
            recipes.append(
                Self(
                    name, "Python", "Recreate the Python environment from the project’s lockfile.",
                    .python, ["pyproject.toml", "Pipfile"],
                    ["uv.lock", "poetry.lock", "pdm.lock", "Pipfile.lock"],
                    [name + "/pyvenv.cfg"], [name + "/bin/python"]))
        }
        // A normal SwiftPM tree also contains checkouts and convenience symlinks. When those prevent
        // a whole-folder move, the physical compiler caches themselves can still be recovered.
        for mode in ["debug", "release"] {
            for triple in ["arm64-apple-macosx", "x86_64-apple-macosx"] {
                let base = ".build/" + triple + "/" + mode
                recipes.append(
                    Self(
                        base + "/ModuleCache", "SwiftPM", "Build the package again with Swift Package Manager.",
                        .modules, ["Package.swift"], [".build/build.db"]))
                recipes.append(
                    Self(
                        base + "/index/store", "SwiftPM", "Build the package again with Swift Package Manager.",
                        .index, ["Package.swift"], [".build/build.db"]))
            }
            recipes.append(
                Self(
                    "target/" + mode + "/incremental", "Cargo", "Rebuild the Rust project with Cargo.",
                    .rust, ["Cargo.toml"], ["target/.rustc_info.json"], ["target/" + mode + "/.cargo-lock"]))
        }
        recipes.append(
            Self(
                "DerivedData/Index.noindex/DataStore", "Xcode", "Index the project in Xcode again.", .index,
                apple))
        return recipes
    }()

    static let byFolder = Dictionary(grouping: all) { String($0.path.prefix(while: { $0 != "/" })) }
    static let byLeaf = Dictionary(grouping: all) { ($0.path as NSString).lastPathComponent }

    func matches(_ url: URL, _ item: TidyFinding) -> Bool {
        item.owner == owner && url.path.hasSuffix("/" + path) && item.action.arguments.first == path
    }

    func project(for target: URL) -> URL {
        URL(filePath: String(target.path.dropLast(path.count + 1)), directoryHint: .isDirectory)
    }

    /// Nested tool caches inherit the install or build folder's policy, even when the parent
    /// itself isn't eligible. MOAB only shortens defaults, never waits the user chose.
    var origin: any TidyRule {
        if path == "node_modules" || path.hasPrefix("node_modules/") || format == .python
            || format == .yarn || format == .terraform
        {
            return IdleDependenciesRule()
        }
        return IdleBuildOutputsRule()
    }

    private func cutoff(_ context: TidyContext, deep: Bool) -> Date {
        let wait = context.policy.hours[origin.id] ?? (deep ? origin.defaultHours : 1)
        return context.now.addingTimeInterval(
            -3600 * Double(max(1, context.hours(for: DeveloperOutputRule()), wait)))
    }

    func checkUsers(_ links: Set<URL>, of item: TidyFinding, in context: TidyContext) async throws -> Set<URL> {
        var roots = Set<URL>()
        guard !links.isEmpty else { return roots }
        let idle = cutoff(context, deep: item.action.arguments.last == origin.id)
        for link in links {
            try Task.checkCancellation()
            let folder = link.deletingLastPathComponent()
            do {
                let user = try await Checkout(containing: folder)
                try Toolchain.check(user.root, context)
                roots.insert(user.root)
                guard let last = try await user.activity([link, folder]), last <= idle else {
                    throw Failure("A checkout sharing this folder was used recently.")
                }
            } catch {
                try Task.checkCancellation()
                throw Failure("A checkout sharing this folder is active, protected or couldn’t be checked.")
            }
        }
        return roots
    }

    /// `stopped` replaces task cancellation on threads that aren't running a task.
    func inspect(
        _ project: URL, repo: URL?, context: TidyContext, reader: DirectoryReader, deep: Bool = false,
        stopped: () -> Bool = { Task.isCancelled }
    ) throws -> TidyFinding {
        let target = project.appending(path: path, directoryHint: .isDirectory)
        let rule = DeveloperOutputRule()
        let source = origin
        guard context.policy.mode(for: source) != .off, context.liveness.holder(of: project) == nil,
            context.blocker(for: target) == nil
        else { throw Failure("The project is protected or active.") }
        let (fingerprint, proof) = try prove(
            project, reader: reader, cutoff: cutoff(context, deep: deep), stopped: stopped)
        var evidence = proof
        let scope = deep ? source.id : rule.id
        return TidyFinding(
            rule: rule.id, path: target.path, title: "\(path) in \(project.lastPathComponent)",
            detail: "The generated files and their build inputs are idle. " + rebuild, bytes: evidence.bytes,
            lastActivity: evidence.latest, owner: owner,
            action: TidyAction(
                .trash, [path, evidence.digest(repo, scope: scope)] + (deep ? [source.id] : [])),
            fingerprint: fingerprint)
    }

    func prove(
        _ project: URL, reader: DirectoryReader, cutoff: Date, deadline: Date? = nil,
        stopped: () -> Bool = { Task.isCancelled }
    ) throws -> (String, OutputEvidence) {
        let target = project.appending(path: path, directoryHint: .isDirectory)
        let failure = Failure("The folder changed, contains local data or lacks its original build inputs.")
        guard let info = Toolchain.info(target), info.st_mode & S_IFMT == S_IFDIR,
            info.st_uid == geteuid(), info.st_flags & UInt32(SF_DATALESS) == 0
        else { throw failure }
        // An intermediate folder may itself be a checkout, despite the project above being unversioned.
        var ancestor = project.path
        for part in path.split(separator: "/").dropLast() {
            ancestor += "/" + part
            var marker = stat()
            guard lstat(ancestor + "/.git", &marker) != 0, errno == ENOENT else { throw failure }
        }
        let fingerprint = try Fingerprint.of(target)
        var evidence = OutputEvidence(device: info.st_dev)
        evidence.record(info)
        for group in requirements {
            var matched = false
            for pattern in group {
                let directory = pattern.hasSuffix("/")
                let name = directory ? String(pattern.dropLast()) : pattern
                let witness: URL
                if name.contains("*") {
                    guard
                        let entry = Toolchain.list(
                            project, where: { candidate, _ in fnmatch(name, candidate, 0) == 0 }
                        ).first
                    else {
                        continue
                    }
                    witness = entry.url
                } else {
                    witness = project.appending(path: name)
                }
                if evidence.witness(witness, directory: directory) { matched = true; break }
            }
            guard matched else { throw failure }
        }
        guard evidence.latest <= cutoff else { throw failure }
        let installed = evidence.lastWitness
        if format == .python, !PythonEnvironment.isStandard(target) { throw failure }
        var python = PythonInstall()
        var pending = [""]
        var hasOutput = false
        while let folder = pending.popLast() {
            if stopped() { throw CancellationError() }
            if let deadline, Date() > deadline { throw failure }
            let folderPath = folder.isEmpty ? target.path : target.path + "/" + folder
            let fd = open(folderPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { throw failure }
            defer { close(fd) }
            let status = try reader.read(fd) { entry in
                guard entry.error == 0, let name = entry.name, !entry.isDataless, !entry.isMountPoint,
                    entry.info.st_dev == info.st_dev, entry.info.st_uid == geteuid(),
                    !TidyPolicy.keeps(name), !name.lowercased().hasPrefix(".env"),
                    !GeneratedFormat.privateNames.contains(name.lowercased())
                else { throw failure }
                let relative = folder.isEmpty ? name : folder + "/" + name
                let directory = entry.type == S_IFDIR
                if format == .npm {
                    // npm writes its hidden lock last. Later changes, even old or backdated ones, could be local patches.
                    guard PathIdentity(entry.info).changed <= installed else { throw failure }
                    if directory,
                        (folder.isEmpty && !name.hasPrefix("@"))
                            || (folder.hasPrefix("@") && !folder.contains("/"))
                    {
                        guard !name.hasPrefix("."),
                            evidence.witness(target.appending(path: relative + "/package.json"))
                        else { throw failure }
                    }
                }
                if directory {
                    if format == .bytecode { throw failure }
                    pending.append(relative)
                } else {
                    guard entry.type == S_IFREG, entry.info.st_nlink == 1 else { throw failure }
                    let kind =
                        format == .python
                        ? python.record(relative, changed: PathIdentity(entry.info).changed)
                        : format.accepts(name, at: relative)
                    switch kind {
                    case .output: hasOutput = true
                    case .support: break
                    case .other: throw failure
                    }
                    if format == .bytecode {
                        guard let source = GeneratedFormat.source(of: name),
                            evidence.witness(project.appending(path: source))
                        else { throw failure }
                    }
                    evidence.bytes += Int64(entry.info.st_blocks) * 512
                }
                evidence.record(entry.info)
                if evidence.count & 1023 == 0 {
                    if stopped() { throw CancellationError() }
                    if let deadline, Date() > deadline { throw failure }
                    guard evidence.latest <= cutoff else { throw failure }
                }
            }
            guard status == 0, evidence.latest <= cutoff else { throw failure }
        }
        guard hasOutput, evidence.bytes > 0, format != .python || python.complete else { throw failure }
        try Fingerprint.verify(target, fingerprint)
        if let deadline, Date() > deadline { throw failure }
        return (fingerprint, evidence)
    }
}

/// The executor verifies the root fingerprint separately. Bind the plan to nested metadata and build
/// inputs as well: editing a file in place doesn't change the enclosing directory's fingerprint.
struct OutputEvidence {
    let device: dev_t
    var bytes: Int64 = 0
    var count = 0
    var changed: Int64 = 0
    var modified: Int64 = 0
    var lastWitness: Int64 = 0
    private var hash = SHA256()
    private var batch = Data()

    init(device: dev_t) { self.device = device }

    var latest: Date { Date(timeIntervalSince1970: Double(max(changed, modified)) / 1e9) }

    mutating func witness(_ url: URL, directory: Bool = false) -> Bool {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_dev == device,
            info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
            info.st_flags & UInt32(SF_DATALESS) == 0
        else { return false }
        lastWitness = PathIdentity(info).changed
        record(info)
        return true
    }

    mutating func record(_ info: stat) {
        let identity = PathIdentity(info)
        changed = max(changed, identity.changed)
        modified = max(modified, identity.modified)
        count += 1
        var row = (identity.inode, identity.modified, identity.changed, info.st_size)
        withUnsafeBytes(of: &row) { batch.append(contentsOf: $0) }
        if batch.count >= 65536 {
            hash.update(data: batch)
            batch.removeAll(keepingCapacity: true)
        }
    }

    mutating func digest(_ repo: URL?, scope: String) -> String {
        hash.update(data: batch)
        hash.update(data: Data((scope + "\0" + (repo?.path ?? "")).utf8))
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

private enum GeneratedFormat: Sendable {
    case bytecode, pytest, mypy, ruff, npm, vite, webpack, parcel, turbo, swift, modules, sdk
    case rust, jvm, gradle, cmake, dotnet, dart, terraform, zig, elixir, bootsnap, index, yarn, go, python

    static let privateNames: Set<String> = [
        ".git", ".hg", ".svn", ".jj", ".context", ".codex", ".claude", "sessions", "archived_sessions",
        "xcuserdata", "checkouts", "repositories", "archives", "backups", "drafts", "secrets", "credentials",
    ]

    static func source(of name: String) -> String? {
        guard
            let match = name.wholeMatch(
                of: #/(.+)\.(?:cpython-[0-9]+[a-z]*|pypy[0-9]+)(?:\.opt-[0-9]+|-pytest-[0-9.]+)?\.pyc/#)
        else { return nil }
        return String(match.1) + ".py"
    }

    enum FileKind { case output, support, other }

    /// Require at least one actual compiler or tool payload. A manifest and an empty folder don't qualify.
    func accepts(_ name: String, at path: String) -> FileKind {
        let suffix = name.split(separator: ".").last ?? ""
        switch self {
        case .python: return .other  // Needs the installation's complete set of distribution records.
        case .bytecode: return .output  // The corresponding source is checked for each file.
        case .pytest:
            if ["CACHEDIR.TAG", ".gitignore", "README.md"].contains(path) { return .support }
            return ["v/cache/nodeids", "v/cache/lastfailed", "v/cache/stepwise", "v/cache/durations"].contains(
                path) ? .output : .other
        case .mypy:
            if ["CACHEDIR.TAG", ".gitignore", "cache.db", "cache.db-wal", "cache.db-shm"].contains(name) {
                return name == "cache.db" ? .output : .support
            }
            return name.hasSuffix(".data.json") || name.hasSuffix(".meta.json") ? .output : .other
        case .ruff:
            if ["CACHEDIR.TAG", ".gitignore"].contains(path) { return .support }
            return !name.isEmpty && name.utf8.allSatisfy({ (48...57).contains($0) }) ? .output : .other
        case .npm:
            if !path.contains("/") { return name == ".package-lock.json" ? .support : .other }
            if name == "package.json" { return .output }
            if [
                "LICENSE", "LICENSE.md", "LICENSE.txt", "README", "README.md", "CHANGELOG.md", "NOTICE",
                "COPYING",
            ].contains(name)
                || [
                    "js", "ts", "mjs", "cjs", "jsx", "tsx", "mts", "cts", "map", "json", "css", "scss", "less",
                    "wasm", "node", "dylib", "h", "cc", "cpp", "c", "m", "gyp", "svg", "woff", "woff2",
                ].contains(suffix)
            {
                return .support
            }
        case .yarn:
            if path == ".gitignore" { return .support }
            if path.wholeMatch(of: #/[^/]+-npm-[A-Za-z0-9._+-]+-[a-f0-9]{10}(?:-[a-f0-9]+)?\.zip/#) != nil {
                return .output
            }
        case .go:
            if ["README", "trim.txt"].contains(path) { return .support }
            if path.wholeMatch(of: #/[a-f0-9]{2}/[a-f0-9]{64}-[ad]/#) != nil { return .output }
        case .vite:
            if ["package.json", "_metadata.json"].contains(path) { return .support }
            return ["js", "mjs", "css", "map"].contains(suffix) ? .output : .other
        case .webpack:
            return [".pack", ".pack.gz", ".pack.br", ".pack.old", ".pack.gz.old", ".pack.br.old"].contains(
                where: name.hasSuffix) ? .output : .other
        case .parcel:
            return path == "data.mdb" ? .output : path == "lock.mdb" ? .support : .other
        case .turbo:
            if name.hasSuffix("-meta.json") { return .support }
            return name.hasSuffix(".tar.zst") ? .output : .other
        case .modules:
            if name == "modules.timestamp" || suffix == "lock" { return .support }
            return ["pcm", "swiftmodule", "swiftinterface", "swiftdeps"].contains(suffix) ? .output : .other
        case .sdk: return name.hasSuffix(".sdkstatcache") ? .output : .other
        case .index:
            return path.wholeMatch(of: #/v[0-9]+/(?:units|records/[A-Za-z0-9]{2})/[^/]+-[A-Z0-9]{4,}/#) == nil
                ? .other : .output
        case .swift:
            if ["o", "pcm", "swiftmodule", "swiftdeps", "dia", "swiftdoc", "swiftsourceinfo"].contains(suffix) {
                return .output
            }
            if [
                "build.db", "workspace-state.json", "debug.yaml", "release.yaml", "description.json",
                "modules.timestamp",
            ].contains(name)
                || [
                    "d", "swiftdeps~", "swiftinterface", "swiftconstvalues", "resp", "xcfilelist",
                    "xcbuilddata",
                ].contains(suffix)
                || name.hasSuffix(".output-file-map.json")
            {
                return .support
            }
        case .rust:
            if ["rlib", "rmeta", "o"].contains(suffix)
                || ["dep-graph.bin", "query-cache.bin", "work-products.bin"].contains(name)
            {
                return .output
            }
            if ["CACHEDIR.TAG", ".rustc_info.json", ".cargo-lock", "invoked.timestamp"].contains(name)
                || ["d", "lock", "bin"].contains(suffix) || path.contains("/.fingerprint/") && suffix == "json"
            {
                return .support
            }
        case .jvm:
            if suffix == "class" { return .output }
            if suffix == "kotlin_module" { return .support }
        case .gradle:
            if suffix == "bin" { return .output }
            if suffix == "lock" || ["cache.properties", "gc.properties", "last-build.bin"].contains(name) {
                return .support
            }
        case .cmake:
            if ["o", "obj"].contains(suffix) { return .output }
            if [
                "CMakeCache.txt", "Makefile", "build.ninja", ".ninja_log", ".ninja_deps",
                "compile_commands.json",
            ].contains(name)
                || ["cmake_install.cmake", "CTestTestfile.cmake", "compiler_depend.ts"].contains(name)
                || path.hasPrefix("CMakeFiles/")
                    && (["make", "cmake", "ninja", "d", "bin", "marks"].contains(suffix)
                        || [
                            "cmake.check_cache", "TargetDirectories.txt", "Makefile2", "CMakeConfigureLog.yaml",
                        ].contains(name))
            {
                return .support
            }
        case .dotnet:
            if ["dll", "pdb"].contains(suffix) { return .output }
            if ["project.assets.json", "project.nuget.cache"].contains(name)
                || [
                    ".cache", ".g.cs", ".AssemblyInfo.cs", ".nuget.g.props", ".nuget.g.targets",
                    ".nuget.dgspec.json",
                    ".FileListAbsolute.txt", ".GeneratedMSBuildEditorConfig.editorconfig",
                ].contains(where: name.hasSuffix)
            {
                return .support
            }
        case .dart:
            if ["dill", "snapshot"].contains(suffix) { return .output }
            if ["stamp", "d"].contains(suffix) || ["outputs.json", "filecache.json"].contains(name) {
                return .support
            }
        case .terraform:
            if name.hasPrefix("terraform-provider-") && name.contains("_v") { return .output }
            if name == "LICENSE.txt" { return .support }
        case .zig:
            if ["o", "a", "obj"].contains(suffix) { return .output }
            if name == "timestamp" || name.wholeMatch(of: #/[a-f0-9]{16,64}(?:\.txt)?/#) != nil {
                return .support
            }
        case .elixir:
            if suffix == "beam" { return .output }
            if suffix == "app" || path.contains("/.mix/") && name.hasPrefix("compile.") { return .support }
        case .bootsnap:
            if path.hasPrefix("compile-cache-"), name.wholeMatch(of: #/[0-9a-f]{14,64}/#) != nil {
                return .output
            }
        }
        return .other
    }
}

/// A package installer finishes with its distribution's RECORD. Match every module to its own
/// receipt. Never rely on a newer, unrelated installation to excuse an earlier local patch.
private struct PythonInstall {
    private var receipts = [String: Int64]()
    private var modules = [String: Int64]()

    var complete: Bool {
        !modules.isEmpty
            && modules.allSatisfy { name, date in
                receipts[name].map { date <= $0 } ?? false
            }
    }

    mutating func record(_ path: String, changed: Int64) -> GeneratedFormat.FileKind {
        if [
            "pyvenv.cfg", ".lock", ".gitignore", "CACHEDIR.TAG", "bin/activate", "bin/activate.csh",
            "bin/activate.fish", "bin/Activate.ps1",
        ].contains(path)
            || path.wholeMatch(of: #/bin/(?:python|pip)(?:3(?:\.[0-9]+)?)?/#) != nil
        {
            return .support
        }
        let parts = path.split(separator: "/")
        guard parts.count >= 4, parts[0] == "lib", parts[1].hasPrefix("python3."), parts[2] == "site-packages",
            let last = parts.last
        else { return .other }
        let package = parts[3]
        let prefix = parts.prefix(3).joined(separator: "/") + "/"
        if package.hasSuffix(".dist-info") {
            guard parts.count == 5, let name = package.split(separator: "-").first else { return .other }
            let key = prefix + name.lowercased()
            if last == "RECORD" {
                guard receipts.updateValue(changed, forKey: key) == nil else { return .other }
                return .support
            }
            guard
                ["METADATA", "INSTALLER", "WHEEL", "REQUESTED", "LICENSE", "entry_points.txt", "top_level.txt"]
                    .contains(last)
            else { return .other }
            return .support
        }
        guard let name = package.split(separator: ".").first,
            [".py", ".pyi", ".so", ".pyc"].contains(where: last.hasSuffix)
        else { return .other }
        let key = prefix + name.lowercased()
        modules[key] = max(modules[key] ?? 0, changed)
        return .output
    }
}
