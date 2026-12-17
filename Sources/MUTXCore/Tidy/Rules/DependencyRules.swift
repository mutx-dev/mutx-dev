import Darwin
import Foundation

/// A folder a package manager or build tool fills from a manifest in the same checkout.
struct DependencyKind: Sendable {
    let name: String
    let owner: String
    /// fnmatch patterns. One must sit beside the folder and be tracked by Git.
    let manifests: [String]
    /// Lockfile name to the command that restores from it. When not empty, one must sit beside the folder or at the checkout's top level.
    let locks: [String: String]
    let rebuild: String
    /// Build output: its own file times are build times, so the newest one inside counts as activity.
    var builds = false
    /// Entries a package manager or dev server rewrites inside the folder when someone uses it.
    /// Installed package files keep their publish dates, so their times say nothing about use.
    var markers: [String] = []
    var note = ""

    static let all: [Self] = {
        let python = ["pyproject.toml", "requirements*.txt", "Pipfile"]
        let pythonLocks = [
            "uv.lock": "uv sync", "poetry.lock": "poetry install", "pdm.lock": "pdm sync",
            "Pipfile.lock": "pipenv sync", "requirements.txt": "pip install -r requirements.txt",
        ]
        let venv = ["pyvenv.cfg", "bin", ".lock"]
        let byHand = " Packages installed by hand, outside the lockfile, don’t come back."
        let node = ["package.json"]
        return [
            Self(
                name: "node_modules", owner: "npm", manifests: node,
                locks: [
                    "package-lock.json": "npm ci", "npm-shrinkwrap.json": "npm ci",
                    "yarn.lock": "yarn install --frozen-lockfile",
                    "pnpm-lock.yaml": "pnpm install --frozen-lockfile",
                    "bun.lock": "bun install --frozen-lockfile", "bun.lockb": "bun install --frozen-lockfile",
                ], rebuild: "npm ci",
                markers: [
                    ".package-lock.json", ".modules.yaml", ".yarn-state.yml", ".yarn-integrity", ".vite",
                    ".vite/deps", ".vite-temp", ".cache",
                ]),
            Self(
                name: ".venv", owner: "Python", manifests: python, locks: pythonLocks, rebuild: "uv sync",
                markers: venv, note: byHand),
            Self(
                name: "venv", owner: "Python", manifests: python, locks: pythonLocks, rebuild: "uv sync",
                markers: venv, note: byHand),
            Self(
                name: ".build", owner: "SwiftPM", manifests: ["Package.swift"], locks: [:],
                rebuild: "swift build", builds: true),
            Self(
                name: "target", owner: "Cargo", manifests: ["Cargo.toml"], locks: [:], rebuild: "cargo build",
                builds: true),
            Self(
                name: "DerivedData", owner: "Xcode",
                manifests: ["*.xcodeproj", "*.xcworkspace", "Package.swift"],
                locks: [:], rebuild: "a build in Xcode", builds: true),
            Self(
                name: ".next", owner: "Next.js", manifests: node, locks: [:], rebuild: "next build",
                builds: true),
            Self(
                name: ".turbo", owner: "Turborepo", manifests: node, locks: [:], rebuild: "turbo run build",
                builds: true),
            Self(
                name: ".nuxt", owner: "Nuxt", manifests: node, locks: [:], rebuild: "nuxt build", builds: true),
            Self(
                name: ".svelte-kit", owner: "SvelteKit", manifests: node, locks: [:],
                rebuild: "svelte-kit sync",
                builds: true),
            Self(
                name: ".parcel-cache", owner: "Parcel", manifests: node, locks: [:], rebuild: "parcel build",
                builds: true),
            Self(
                name: ".gradle", owner: "Gradle",
                manifests: ["build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"],
                locks: [:], rebuild: "./gradlew build", builds: true),
            Self(
                name: "Pods", owner: "CocoaPods", manifests: ["Podfile.lock"], locks: [:],
                rebuild: "pod install", markers: ["Manifest.lock"]),
            Self(
                name: ".mypy_cache", owner: "mypy", manifests: python + ["mypy.ini", "setup.cfg"], locks: [:],
                rebuild: "mypy", builds: true),
            Self(
                name: ".pytest_cache", owner: "pytest",
                manifests: python + ["pytest.ini", "tox.ini", "setup.cfg"],
                locks: [:], rebuild: "pytest", builds: true),
            Self(
                name: ".ruff_cache", owner: "Ruff", manifests: python + ["ruff.toml", ".ruff.toml"], locks: [:],
                rebuild: "ruff check", builds: true),
            Self(
                name: ".tox", owner: "tox", manifests: ["tox.ini"] + python, locks: [:], rebuild: "tox",
                builds: true),
            Self(
                name: ".nox", owner: "nox", manifests: ["noxfile.py"], locks: [:], rebuild: "nox", builds: true),
            Self(
                name: ".dart_tool", owner: "Dart", manifests: ["pubspec.yaml"],
                locks: ["pubspec.lock": "dart pub get"], rebuild: "dart pub get", builds: true),
            Self(
                name: ".angular", owner: "Angular", manifests: ["angular.json"], locks: [:],
                rebuild: "ng build",
                builds: true),
            Self(
                name: ".terraform", owner: "Terraform", manifests: ["*.tf"],
                locks: [".terraform.lock.hcl": "terraform init"], rebuild: "terraform init"),
            Self(
                name: ".zig-cache", owner: "Zig", manifests: ["build.zig"], locks: [:], rebuild: "zig build",
                builds: true),
            Self(
                name: "zig-cache", owner: "Zig", manifests: ["build.zig"], locks: [:], rebuild: "zig build",
                builds: true),
            Self(
                name: ".stack-work", owner: "Stack", manifests: ["stack.yaml"], locks: [:],
                rebuild: "stack build",
                builds: true),
            Self(
                name: "dist-newstyle", owner: "Cabal", manifests: ["cabal.project", "*.cabal"], locks: [:],
                rebuild: "cabal build", builds: true),
            Self(
                name: ".pixi", owner: "Pixi", manifests: ["pixi.toml", "pyproject.toml"],
                locks: ["pixi.lock": "pixi install"], rebuild: "pixi install", markers: ["envs"]),
        ]
    }()

    static func named(_ name: String) -> Self? { all.first { $0.name == name } }

    func isManifest(_ name: String) -> Bool {
        manifests.contains { fnmatch($0, name, 0) == 0 }
    }
}

/// Dependency folders found in checkouts, and the links other checkouts make to them.
struct DependencyDiscovery: Sendable {
    var folders = [URL]()
    /// Symbolic links named like a dependency folder, keyed by the physical path they resolve to.
    var links = [String: [URL]]()
    /// Where the walk ran out of budget. Folders after it, and later roots, went unchecked.
    var stopped: URL?

    /// Links that resolve to `folder` or into it.
    func links(to folder: URL) -> [URL] {
        links.filter { $0.key == folder.path || $0.key.hasPrefix(folder.path + "/") }.flatMap(\.value)
    }
}

/// Finds dependency folders in checkouts. Directory entries only, at most `depth` levels down, one device.
enum DependencyScan {
    static let depth = 6
    static let budget = 250_000
    static let memo = SurveyMemo<DependencyDiscovery>()

    /// The chosen project folders. Harness worktrees elsewhere (`~/.codex/worktrees`, `/private/tmp`, …) are found
    /// as linked worktrees of the checkouts inside them.
    static func defaultRoots(_ context: TidyContext) -> [URL] { context.projectFolders }

    /// One walk per survey: every rule of the same survey shares it.
    static func discover(_ roots: [URL], context: TidyContext) async throws -> DependencyDiscovery {
        try await memo.value(Toolchain.key(roots, context)) { walk(roots) }
    }

    /// For `territory`, which can't wait: the survey's finished walk, or a new one.
    static func discovered(_ roots: [URL], context: TidyContext) -> DependencyDiscovery {
        memo.finished(Toolchain.key(roots, context)) ?? walk(roots)
    }

    /// Keep differently cased virtual environments out of discovery even on case-sensitive volumes.
    static func isBoundary(_ name: String) -> Bool {
        name == ".git" || DependencyKind.named(name) != nil || PythonEnvironment.isNamed(name)
    }

    /// Never enters `.git` or a dependency folder, so a nested `node_modules` is never reported on its own.
    /// Each root is read on a few threads and comes out as `ordered` would give it.
    static func walk(_ roots: [URL], budget: Int = budget) -> DependencyDiscovery {
        let walk = DependencyWalk(budget: budget)
        var worktrees = [URL]()
        var complete = true
        func start(_ root: URL) {
            guard let real = Toolchain.physical(root),
                !real.pathComponents.contains(where: isBoundary),
                let info = Toolchain.info(real), info.st_mode & S_IFMT == S_IFDIR,
                walk.claim(info)
            else { return }
            if let found = walk.run(real) { worktrees += found } else { complete = false }
        }
        for root in roots {
            guard complete, !Task.isCancelled else { break }
            start(root)
        }
        var next = 0
        while complete, next < worktrees.count, !Task.isCancelled {
            start(worktrees[next])
            next += 1
        }
        // Synchronous territory checks must never see a partially enumerated set of linked checkouts.
        if Task.isCancelled { return DependencyDiscovery(stopped: roots.first) }
        // Where the budget runs out depends on the order folders are read in, so that walk is repeated in order.
        return complete ? walk.discovery : ordered(roots, budget: budget)
    }

    /// `walk`, one folder at a time in name order, stopping where the budget runs out.
    static func ordered(_ roots: [URL], budget: Int = budget) -> DependencyDiscovery {
        var discovery = DependencyDiscovery()
        var seen = Set<DiskKey>()
        var remaining = budget
        var worktrees = [URL]()
        func visit(_ url: URL, level: Int) {
            guard !Task.isCancelled else { return }
            let entries = Toolchain.list(url, untilCancelled: true) { name, type in
                type == DT_DIR || (type == DT_LNK && isBoundary(name))
            }
            for entry in entries {
                guard !Task.isCancelled else { return }
                guard remaining > 0 else {
                    discovery.stopped = discovery.stopped ?? url
                    return
                }
                if entry.name == ".git" {
                    if entry.isDirectory { worktrees += linkedWorktrees(of: entry.url) }
                    continue
                }
                if entry.isLink {
                    if let target = Toolchain.physical(entry.url) {
                        discovery.links[target.path, default: []].append(entry.url)
                    }
                    continue
                }
                guard entry.isDirectory, seen.insert(DiskKey(entry.info)).inserted else { continue }
                remaining -= 1
                if DependencyKind.named(entry.name) != nil {
                    discovery.folders.append(entry.url)
                } else if level < depth, !PythonEnvironment.isNamed(entry.name) {
                    visit(entry.url, level: level + 1)
                }
            }
        }
        func start(_ root: URL) {
            guard let real = Toolchain.physical(root),
                !real.pathComponents.contains(where: isBoundary),
                let info = Toolchain.info(real), info.st_mode & S_IFMT == S_IFDIR,
                seen.insert(DiskKey(info)).inserted
            else { return }
            visit(real, level: 1)
        }
        for root in roots {
            guard discovery.stopped == nil, !Task.isCancelled else { break }
            start(root)
        }
        var next = 0
        while next < worktrees.count, discovery.stopped == nil, !Task.isCancelled {
            start(worktrees[next])
            next += 1
        }
        // Synchronous territory checks must never see a partially enumerated set of linked checkouts.
        if Task.isCancelled { return DependencyDiscovery(stopped: roots.first) }
        return discovery
    }

    /// Worktree folders Git records in `<git dir>/worktrees/*/gitdir`, whether or not they still exist.
    static func linkedWorktrees(of gitDirectory: URL) -> [URL] {
        let folder = gitDirectory.appending(path: "worktrees", directoryHint: .isDirectory)
        return Toolchain.list(folder, untilCancelled: true).compactMap {
            guard !Task.isCancelled else { return nil }
            let file = $0.url.appending(path: "gitdir")
            guard $0.isDirectory, let info = Toolchain.info(file), info.st_mode & S_IFMT == S_IFREG,
                info.st_size < 4096, let data = try? Data(contentsOf: file)
            else { return nil }
            let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard path.hasPrefix("/"), path.hasSuffix("/.git"), !path.utf8.contains(0) else { return nil }
            return URL(filePath: String(path.dropLast(5)), directoryHint: .isDirectory)
        }
    }
}

/// One root of `DependencyScan.walk` on a few threads. Every folder, link and checkout it finds keeps its place in a
/// name-ordered walk, so the result reads as if one thread had listed it all.
private final class DependencyWalk: @unchecked Sendable {
    typealias Job = (url: URL, level: Int, place: [String])
    private enum Found {
        case folder(URL)
        case link(String, URL)
        case worktrees([URL])
    }

    private(set) var discovery = DependencyDiscovery()
    private let pool = WorkPool<Job>(workers: Inventory.workers)
    private let lock = NSLock()
    private var seen = Set<DiskKey>()
    private var remaining: Int
    private var exhausted = false
    private var found: [(place: [String], item: Found)] = []

    init(budget: Int) { remaining = budget }

    func claim(_ info: stat) -> Bool { lock.withLock { seen.insert(DiskKey(info)).inserted } }

    /// Walks below `root` and records what it found. Returns the linked worktrees found there, in walk order, or nil
    /// when the budget ran out.
    func run(_ root: URL) -> [URL]? {
        pool.add((root, 1, []))
        try? pool.run({ self.visit($0) }, tick: { if Task.isCancelled { throw CancellationError() } })
        _ = pool.drain()
        let items = lock.withLock {
            defer { found.removeAll() }
            return exhausted ? nil : found
        }
        guard let items else { return nil }
        var worktrees = [URL]()
        for (_, item) in items.sorted(by: { $0.place.lexicographicallyPrecedes($1.place) }) {
            switch item {
            case .folder(let url): discovery.folders.append(url)
            case .link(let target, let url): discovery.links[target, default: []].append(url)
            case .worktrees(let urls): worktrees += urls
            }
        }
        return worktrees
    }

    private func visit(_ first: Job) {
        var items = [(place: [String], item: Found)]()
        defer { lock.withLock { found += items } }
        var pending = [first]
        while let job = pending.popLast(), !pool.isStopped {
            // The shallowest folders waiting here are the biggest pieces of work, so those go to idle threads.
            while !pending.isEmpty, pool.wantsWork { pool.add(pending.removeFirst()) }
            let entries = Toolchain.list(job.url) { name, type in
                type == DT_DIR || (type == DT_LNK && DependencyScan.isBoundary(name))
            }
            var next = [Job]()
            for entry in entries {
                let name = entry.name
                let place = job.place + [name]
                if name == ".git" {
                    if entry.isDirectory {
                        items.append((place, .worktrees(DependencyScan.linkedWorktrees(of: entry.url))))
                    }
                    continue
                }
                if entry.isLink {
                    if let target = Toolchain.physical(entry.url) {
                        items.append((place, .link(target.path, entry.url)))
                    }
                    continue
                }
                guard entry.isDirectory else { continue }
                let (claimed, spent) = lock.withLock { () -> (Bool, Bool) in
                    guard seen.insert(DiskKey(entry.info)).inserted else { return (false, exhausted) }
                    remaining -= 1
                    // At the last folder of the budget the ordered walk may or may not stop, so it decides.
                    if remaining <= 0 { exhausted = true }
                    return (true, exhausted)
                }
                if spent {
                    pool.stop()
                    return
                }
                guard claimed else { continue }
                if DependencyKind.named(name) != nil {
                    items.append((place, .folder(entry.url)))
                } else if job.level < DependencyScan.depth, !PythonEnvironment.isNamed(name) {
                    next.append((entry.url, job.level + 1, place))
                }
            }
            // Popped from the end, so the first name is read first.
            pending += next.reversed()
        }
    }
}

/// The Git checkout that contains a folder, as Git itself reports it.
struct Checkout: Sendable {
    let root: URL
    let gitDirectory: URL
    var index: URL { gitDirectory.appending(path: "index") }

    init(containing folder: URL) async throws {
        let paths = try await Git(at: folder).run(
            ["rev-parse", "--absolute-git-dir", "--show-toplevel"], timeout: 5)
        let lines = String(decoding: paths.out, as: UTF8.self).split(separator: "\n").map(String.init)
        guard lines.count == 2 else { throw Failure("Git couldn’t identify the checkout.") }
        gitDirectory = URL(filePath: lines[0], directoryHint: .isDirectory)
        root = URL(filePath: lines[1], directoryHint: .isDirectory)
        guard folder.path == root.path || folder.path.hasPrefix(root.path + "/") else {
            throw Failure("It isn’t inside the checkout Git reports.")
        }
    }

    /// The newest edit to a changed tracked file or an untracked file Git doesn't ignore.
    /// Editors save files without running Git, so neither the index nor any folder time shows those edits.
    func lastEdit() async throws -> Date? {
        let result = try await Git(at: root).run(
            ["ls-files", "-z", "--modified", "--others", "--exclude-standard"], limit: 1024 * 1024, timeout: 10)
        guard !result.truncated else { throw Failure("Too many files changed in \(root.path) to tell when.") }
        return result.out.split(separator: 0).compactMap {
            Toolchain.modified(root.appending(path: String(decoding: $0, as: UTF8.self)))
        }.max()
    }

    /// The checkout's own signs of use: its folder, its index and its uncommitted edits.
    func activity(_ more: [URL] = []) async throws -> Date? {
        let stamps = ([root, index] + more).compactMap(Toolchain.modified)
        return (stamps + [try await lastEdit()].compactMap { $0 }).max()
    }
}

/// One rule may visit many packages in one checkout. Only its survey shares the Git edit list,
/// including a successful empty result. Revalidation always runs Git again.
actor CheckoutEdits {
    private var latest = [URL: Date?]()

    func date(in checkout: Checkout) async throws -> Date? {
        if let known = latest[checkout.root] { return known }
        let date = try await checkout.lastEdit()
        latest.updateValue(date, forKey: checkout.root)
        return date
    }
}

/// Installed dependencies: restoring them takes a lockfile install, so they are `recoverable`.
struct IdleDependenciesRule: DependencyFolderRule {
    var roots: @Sendable (TidyContext) -> [URL] = { DependencyScan.defaultRoots($0) }

    let id = "idle-dependencies"
    let title = "Idle dependency folders"
    let summary =
        "node_modules, virtual environments and Pods that Git ignores, in checkouts nobody touched for two weeks."
    let group = TidyGroup.dependencies
    let safety = TidySafety.recoverable
    let defaultHours = 336
    let builds = false
}

/// Keep builds through a weekend away. Once moved, the same Trash period applies to every folder.
struct IdleBuildOutputsRule: DependencyFolderRule {
    var roots: @Sendable (TidyContext) -> [URL] = { DependencyScan.defaultRoots($0) }

    let id = "idle-build-outputs"
    let title = "Idle build output"
    let summary =
        "Build folders such as .build, target, .next and DerivedData that Git ignores, in checkouts nobody touched for three days."
    let group = TidyGroup.dependencies
    let safety = TidySafety.regenerable
    let defaultHours = 72
    let builds = true
}

/// Folders found by `DependencyScan` beside a tracked manifest. Each rule takes the kinds whose `builds` matches its
/// own; the evidence is the same for both.
protocol DependencyFolderRule: TidyRule {
    var roots: @Sendable (TidyContext) -> [URL] { get }
    /// True for build output kinds, false for installed dependencies.
    var builds: Bool { get }
}

extension DependencyFolderRule {
    func territory(in context: TidyContext) -> [URL] {
        DependencyScan.discovered(roots(context), context: context).folders.filter(takes)
    }

    func takes(_ folder: URL) -> Bool { DependencyKind.named(folder.lastPathComponent)?.builds == builds }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        let discovery = try await DependencyScan.discover(roots(context), context: context)
        var findings = [TidyFinding]()
        let edits = CheckoutEdits()
        for folder in discovery.folders where takes(folder) {
            try Task.checkCancellation()
            if let finding = try? await evaluate(folder, context: context, discovery: discovery, survey: edits)
            {
                findings.append(finding)
            }
        }
        if let stopped = discovery.stopped, let fingerprint = try? Fingerprint.of(stopped) {
            findings.append(
                TidyFinding(
                    rule: id, path: stopped.path, title: "Some checkouts weren’t searched",
                    detail:
                        "MUTX stopped after \(DependencyScan.budget) folders here, so folders after it and later project folders weren’t checked.",
                    bytes: 0, lastActivity: nil, owner: nil, action: .report, fingerprint: fingerprint))
        }
        try Task.checkCancellation()
        return findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, finding.action == .trash, let url = finding.url else {
            throw Failure("There’s nothing to do for this finding.")
        }
        let discovery = try await DependencyScan.discover(roots(context), context: context)
        try Toolchain.confirm(
            try await evaluate(url, context: context, discovery: discovery), matches: finding)
    }

    /// Throws the first reason it doesn't qualify. Without a survey, re-derive every check from disk and Git.
    func evaluate(
        _ folder: URL, context: TidyContext, discovery: DependencyDiscovery, survey: CheckoutEdits? = nil
    ) async throws -> TidyFinding {
        guard let kind = DependencyKind.named(folder.lastPathComponent), kind.builds == builds else {
            throw Failure("MUTX doesn’t recognize this \(builds ? "build" : "dependency") folder.")
        }
        let parent = folder.deletingLastPathComponent()
        guard
            !parent.pathComponents.contains(where: DependencyScan.isBoundary),
            Toolchain.isDirectory(folder)
        else { throw Failure("It’s inside another dependency or Git folder.") }
        try Toolchain.check(folder, context)
        let cutoff = Toolchain.cutoff(self, context)
        let changed = Failure("The checkout changed in the last \(context.hours(for: self)) hours.")
        func recent(_ url: URL) -> Bool { Toolchain.modified(url).map { $0 > cutoff } ?? false }

        // Reject busy installs before starting any Git process or walking a package tree. Keep the
        // timestamps for a fresh check after the walk as well.
        var stamps = [folder, parent] + kind.markers.map { folder.appending(path: $0) }
        guard !stamps.contains(where: recent) else { throw changed }
        let siblings = Toolchain.list(parent) { name, _ in kind.isManifest(name) || kind.locks[name] != nil }
        guard let manifest = siblings.first(where: { kind.isManifest($0.name) })?.name,
            !manifest.contains(where: { "*?[]\\".contains($0) })
        else { throw Failure("No \(kind.manifests.joined(separator: " or ")) sits beside it.") }
        let manifestURL = parent.appending(path: manifest)
        let localLock = siblings.first { kind.locks[$0.name] != nil }?.url
        guard !recent(manifestURL), localLock.map(recent) != true else { throw changed }
        stamps.append(manifestURL)

        let checkout = try await Checkout(containing: parent)
        try Toolchain.check(checkout.root, context)
        guard !recent(checkout.root), !recent(checkout.index) else { throw changed }
        stamps += [checkout.root, checkout.index]

        var rebuild = kind.rebuild
        if !kind.locks.isEmpty {
            let lock =
                localLock ?? Toolchain.list(checkout.root) { name, _ in kind.locks[name] != nil }.first?.url
            guard let lock else { throw Failure("No lockfile pins what it would reinstall.") }
            guard !recent(lock) else { throw changed }
            rebuild = kind.locks[lock.lastPathComponent] ?? rebuild
            stamps.append(lock)
        }
        if PythonEnvironment.isNamed(kind.name), !PythonEnvironment.isStandard(folder) {
            throw Failure("MUTX couldn’t verify that this folder contains only a Python environment.")
        }

        var git = Git(at: parent)
        // check-ignore rejects literal pathspec magic. The names come from the fixed kinds and a matched manifest.
        git.extra["GIT_LITERAL_PATHSPECS"] = "0"
        let ignored = try await git.run(
            ["check-ignore", "-q", "--", kind.name], accepting: [0, 1], timeout: 5)
        guard ignored.status == 0 else { throw Failure("Git doesn’t ignore it.") }
        git.extra["GIT_ICASE_PATHSPECS"] = "1"
        let listed = try await git.run(
            ["ls-files", "-z", "--cached", "--with-tree=HEAD", "--", manifest, kind.name], limit: 1024 * 1024,
            timeout: 5)
        let tracked = listed.out.split(separator: 0).map { String(decoding: $0, as: UTF8.self).lowercased() }
        let (lowerManifest, lowerName) = (manifest.lowercased(), kind.name.lowercased())
        guard !listed.truncated,
            tracked.contains(where: { $0 == lowerManifest || $0.hasPrefix(lowerManifest + "/") }),
            !tracked.contains(where: { $0 == lowerName || $0.hasPrefix(lowerName + "/") })
        else { throw Failure("Git must track \(manifest) and nothing inside \(kind.name).") }

        // During discovery a recent edit suffices to skip a large tree. At execution, check for
        // edits after the walk so a change made during it still prevents removal.
        var edit = try await survey?.date(in: checkout)
        if let edit, edit > cutoff { throw changed }
        let stats = try TreeStats.forRemoval(folder, refusingCheckouts: true)
        var dates = stamps.compactMap(Toolchain.modified)
        if kind.builds {
            guard let newest = stats.newest else {
                throw Failure("MUTX couldn’t read everything inside it.")
            }
            dates.append(newest)
        }
        if survey == nil { edit = try await checkout.lastEdit() }
        if let edit { dates.append(edit) }
        // Worktrees often link their node_modules to the main checkout's copy, so their use counts too.
        for link in discovery.links(to: folder) {
            let user = try await Checkout(containing: link.deletingLastPathComponent())
            try Toolchain.check(user.root, context)
            dates += [try await user.activity([link, link.deletingLastPathComponent()])].compactMap { $0 }
        }
        guard let newest = dates.max(), newest <= cutoff else { throw changed }

        let fingerprint = try Fingerprint.of(folder)
        let name = checkout.root.lastPathComponent + parent.path.dropFirst(checkout.root.path.count)
        return TidyFinding(
            rule: id, path: folder.path, title: "\(kind.name) in \(name)",
            detail:
                "Git ignores it and tracks nothing inside, and the checkout hasn’t changed in \(Toolchain.days(since: newest, context)) days. \(kind.builds ? "The next build recreates it (\(rebuild))." : "Restore it with \(rebuild).")\(kind.note)",
            bytes: stats.bytes, lastActivity: newest, owner: kind.owner, action: .trash,
            fingerprint: fingerprint)
    }
}

/// BuildReview's compiler and bundler caches, found in the same checkouts as dependency folders.
struct BuildCachesRule: TidyRule {
    var roots: @Sendable (TidyContext) -> [URL] = { DependencyScan.defaultRoots($0) }

    let id = "build-caches"
    let title = "Build caches"
    let summary =
        "Next.js, Turborepo, SwiftPM module and Rust incremental caches that Git ignores and nobody used for two weeks."
    let group = TidyGroup.caches
    let safety = TidySafety.regenerable
    let defaultHours = 336
    static let groups: Set<String> = [".next", ".turbo", ".build", "target"]

    // The executor checks the acting rule's own territory, even when a build-output rule covers the parent.
    func territory(in context: TidyContext) -> [URL] {
        DependencyScan.discovered(roots(context), context: context).folders.filter {
            Self.groups.contains($0.lastPathComponent)
        }
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        var findings = [TidyFinding]()
        for group in try await DependencyScan.discover(roots(context), context: context).folders
        where Self.groups.contains(group.lastPathComponent) {
            for cache in BuildReview.candidates(in: group) where Toolchain.isDirectory(cache) {
                try Task.checkCancellation()
                if let finding = try? await evaluate(cache, context: context) { findings.append(finding) }
            }
        }
        try Task.checkCancellation()
        return findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let url = finding.url else {
            throw Failure("This finding belongs to another rule.")
        }
        try Toolchain.confirm(try await evaluate(url, context: context), matches: finding)
    }

    func evaluate(_ cache: URL, context: TidyContext) async throws -> TidyFinding {
        try Toolchain.check(cache, context)
        guard !cache.pathComponents.contains(where: PythonEnvironment.isNamed) else {
            throw Failure("It’s inside a Python environment.")
        }
        let fingerprint = try Fingerprint.of(cache)
        // BuildReview accepts only its fixed cache paths, checks Git and requires every file to be two weeks old,
        // so a policy below 336 hours has no effect here.
        let review = try await BuildReview.evaluate(cache)
        guard review.lastModified <= Toolchain.cutoff(self, context) else {
            throw Failure("Something inside it changed in the last \(context.hours(for: self)) hours.")
        }
        let parts = cache.pathComponents
        let start = parts.lastIndex(where: Self.groups.contains) ?? parts.count - 1
        let project = start > 0 ? parts[start - 1] : ""
        return TidyFinding(
            rule: id, path: cache.path, title: parts[start...].joined(separator: "/") + " in " + project,
            detail:
                "Git ignores it and nothing inside changed for \(Toolchain.days(since: review.lastModified, context)) days. The next build recreates it.",
            bytes: review.bytes, lastActivity: review.lastModified,
            owner: DependencyKind.named(parts[start])?.owner, action: .trash, fingerprint: fingerprint)
    }
}
