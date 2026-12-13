import CoreServices
import Foundation
import MUTXCore
import Observation

@MainActor @Observable
final class WorkspaceCatalog {
    private(set) var roots: [URL]
    private(set) var connected: Bool
    private(set) var pins: Set<String>
    private(set) var projects = [LocalProject]()
    private(set) var repositories = [GitHubRepo]()
    private(set) var scanning = false
    private(set) var fetching = false
    private(set) var watching = false
    private(set) var skipped = 0
    private(set) var newCheckouts = Set<String>()
    private(set) var localError: String?
    private(set) var githubError: String?
    private(set) var progress: String?
    var cloneChoices = Set<String>()
    var cloneReport: String?
    var selectedID: String?
    var onGitHub = false

    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored private var live = false
    /// False while MUTX is in the background. The watcher stops and, on return, replays what changed since `resume`.
    @ObservationIgnored private var awake = true
    @ObservationIgnored private var resume: FSEventStreamEventId?
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var watcher: Watch?
    @ObservationIgnored private var watched = Set<String>()
    @ObservationIgnored private var fullScan = false
    @ObservationIgnored private var pending = Set<String>()
    @ObservationIgnored private var missingByProject = [String: Int]()
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var local: Task<Void, Never>?
    @ObservationIgnored private var remote: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var cloneTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        roots = (defaults.stringArray(forKey: "workspace.roots") ?? []).map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        connected = defaults.bool(forKey: "workspace.github")
        pins = Set(defaults.stringArray(forKey: "workspace.pins") ?? [])
        onGitHub = connected && roots.isEmpty
    }

    var configured: Bool { connected || !roots.isEmpty }
    var cloning: Bool { progress != nil }

    func start(live: Bool) {
        stopped = false
        self.live = live
        observe()
        refresh()
    }

    func setLive(_ enabled: Bool) {
        live = enabled
        if !enabled {
            debounce?.cancel()
            debounce = nil
            pending = []
            fullScan = false
        }
        observe()
        if enabled { scan() }
    }

    /// Agents commit all day in a workspace, and each commit meant a scan nobody was looking at. In the background
    /// nothing is watched; coming back replays the missed events, so only repositories that changed are read.
    func setAwake(_ awake: Bool) {
        guard awake != self.awake else { return }
        self.awake = awake
        observe()
    }

    func configure(_ folders: [URL], github: Bool) {
        guard !cloning else { return }
        var seen = Set<String>()
        roots = folders.map { $0.standardizedFileURL.resolvingSymlinksInPath() }.filter {
            seen.insert($0.path).inserted
        }
        defaults.set(roots.map(\.path), forKey: "workspace.roots")
        defaults.set(github, forKey: "workspace.github")
        onGitHub = github && (roots.isEmpty || !connected)
        connected = github
        local?.cancel()
        remote?.cancel()
        debounce?.cancel()
        debounce = nil
        timer?.cancel()
        scanning = false
        fetching = false
        fullScan = false
        pending = []
        repositories = []
        if !github { cloneChoices = [] }
        missingByProject = [:]
        githubError = nil
        localError = nil
        skipped = 0
        projects = []
        loaded = false
        newCheckouts = []
        cloneReport = nil
        if roots.isEmpty {
            pins = []
            selectedID = nil
            defaults.removeObject(forKey: "workspace.pins")
        }
        observe()
        refresh()
    }

    func togglePin(_ project: LocalProject) {
        if !pins.insert(project.id).inserted { pins.remove(project.id) }
        defaults.set(pins.sorted(), forKey: "workspace.pins")
    }

    func refresh() {
        scan()
        fetchGitHub()
    }

    func scan() {
        guard !roots.isEmpty else { return }
        fullScan = true
        flush()
    }

    private func flush() {
        guard !stopped, !scanning, !cloning, fullScan || !pending.isEmpty else { return }
        let all = fullScan
        let changed = pending
        pending = []
        fullScan = false
        scanning = true
        localError = nil
        let folders = all ? roots : projects.filter { changed.contains($0.id) }.map(\.folder)
        local = Task {
            do {
                let found =
                    try await (all ? ProjectDiscovery.scan(roots: folders) : ProjectDiscovery.resolve(folders))
                try Task.checkCancellation()
                let next: [LocalProject]
                if all {
                    next = found.projects
                    skipped = found.skipped
                    missingByProject = found.missingByProject
                    if skipped == 0 && !pins.isEmpty {
                        pins.formIntersection(next.map(\.id))
                        defaults.set(pins.sorted(), forKey: "workspace.pins")
                    }
                } else if Set(found.projects.map(\.id)) == changed {
                    for id in changed {
                        skipped += (found.missingByProject[id] ?? 0) - (missingByProject[id] ?? 0)
                        missingByProject[id] = found.missingByProject[id]
                    }
                    let updates = Dictionary(uniqueKeysWithValues: found.projects.map { ($0.id, $0) })
                    next = projects.map { updates[$0.id] ?? $0 }
                } else {
                    fullScan = true
                    next = projects
                }
                if loaded {
                    let before = Set(projects.flatMap(\.worktrees).map(\.id))
                    let after = Set(next.flatMap(\.worktrees).map(\.id))
                    newCheckouts = newCheckouts.intersection(after).union(after.subtracting(before))
                }
                projects = next
                if !cloneChoices.isEmpty {
                    cloneChoices.subtract(next.compactMap { $0.githubName?.lowercased() })
                }
                loaded = true
                observe()
            } catch {
                guard !Task.isCancelled else { return }
                localError = error.localizedDescription
            }
            scanning = false
            flush()
        }
    }

    private func observe() {
        var next = Set(roots.map(\.path))
        for project in projects where !roots.contains(where: { project.id.hasPrefix($0.path + "/") }) {
            next.insert(project.id)
        }
        guard live, !next.isEmpty else {
            watcher = nil
            watched = []
            watching = false
            resume = nil
            return
        }
        guard awake else {
            if resume == nil { resume = Watch.mark }
            watcher = nil
            watched = next
            watching = true
            return
        }
        guard watched != next || watcher == nil else { return }
        let locations = next
        watcher = Watch(paths: locations.sorted(), since: resume ?? Watch.now) { [weak self] paths, moved in
            let change = WorkspaceEvents(paths: paths, moved: moved, roots: locations)
            guard change.rescan || !change.gitDirectories.isEmpty else { return }
            Task { @MainActor in self?.changed(change) }
        }
        resume = nil
        watched = next
        watching = watcher != nil
    }

    private func changed(_ change: WorkspaceEvents) {
        guard live, !roots.isEmpty else { return }
        let ids = Set(projects.map(\.id))
        if change.rescan || !change.gitDirectories.isSubset(of: ids) {
            fullScan = true
        } else {
            pending.formUnion(change.gitDirectories)
        }
        guard debounce == nil else { return }
        debounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled, let self else { return }
            self.debounce = nil
            self.flush()
        }
    }

    func markSeen(_ checkouts: [LocalCheckout]) {
        newCheckouts.subtract(checkouts.map(\.id))
    }

    func fetchGitHub(using request: @escaping @Sendable () async throws -> [GitHubRepo] = GitHub.repositories) {
        guard !stopped, connected, !fetching, !cloning else { return }
        timer?.cancel()
        fetching = true
        githubError = nil
        remote = Task {
            do {
                let result = try await request()
                try Task.checkCancellation()
                repositories = result
                cloneChoices.formIntersection(result.map(\.id))
            } catch {
                guard !Task.isCancelled else { return }
                repositories = []
                githubError = error.localizedDescription
            }
            fetching = false
            scheduleGitHub()
        }
    }

    private func scheduleGitHub() {
        guard connected, !stopped else { return }
        timer?.cancel()
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(900))
            if !Task.isCancelled { self?.fetchGitHub() }
        }
    }

    func clone(
        _ choices: [GitHubRepo], into destination: URL,
        using checkout: @escaping @Sendable (GitHubRepo, URL) async throws -> URL = GitHub.clone
    ) {
        guard !stopped, connected, !choices.isEmpty, !cloning else { return }
        guard !fetching, !scanning, githubError == nil, Set(choices).isSubset(of: repositories),
            Set(choices.map(\.id)).isSubset(of: cloneChoices)
        else {
            cloneReport = "The workspace changed. Review your selection and try again."
            return
        }
        let folder = destination.standardizedFileURL.resolvingSymlinksInPath()
        timer?.cancel()
        progress = "Preparing to clone…"
        cloneReport = nil
        cloneTask = Task {
            var completed = [URL]()
            var failures = [String]()
            for (index, repo) in choices.enumerated() {
                if Task.isCancelled { break }
                progress = "Cloning \(index + 1) of \(choices.count) · \(repo.fullName)"
                do {
                    completed.append(try await checkout(repo, folder))
                    cloneChoices.remove(repo.id)
                } catch {
                    if Task.isCancelled { break }
                    failures.append("\(repo.fullName) — \(error.localizedDescription)")
                }
            }
            if !completed.isEmpty {
                let extra = completed.filter { url in
                    ProjectDiscovery.isIgnoredDirectory(url.lastPathComponent)
                        || ProjectDiscovery.isIgnoredDirectory(
                            url.deletingLastPathComponent().lastPathComponent)
                }
                for url in [folder] + extra where !roots.contains(where: { $0.path == url.path }) {
                    roots.append(url)
                }
                defaults.set(roots.map(\.path), forKey: "workspace.roots")
                observe()
                if onGitHub { selectedID = completed.first?.appendingPathComponent(".git").path }
            }
            let stopped = Task.isCancelled ? "Stopped. " : ""
            cloneReport = (["\(stopped)Cloned \(completed.count) of \(choices.count)."] + failures).joined(
                separator: "\n")
            progress = nil
            if !completed.isEmpty { scan() } else { flush() }
            scheduleGitHub()
        }
    }

    func stopCloning() { cloneTask?.cancel() }

    func stop() -> [Task<Void, Never>] {
        stopped = true
        debounce?.cancel()
        timer?.cancel()
        let tasks = [scanning ? local : nil, fetching ? remote : nil, cloning ? cloneTask : nil].compactMap {
            $0
        }
        tasks.forEach { $0.cancel() }
        live = false
        watcher = nil
        watching = false
        return tasks
    }
}

struct WorkspaceEvents: Sendable {
    private(set) var rescan = false
    private(set) var gitDirectories = Set<String>()

    init(paths: [String], moved: [String], roots: Set<String>) {
        if paths.isEmpty { rescan = true; return }
        for path in paths {
            guard path.contains("/.git") else { continue }
            if path.hasSuffix("/.git") {
                gitDirectories.insert(path)
            } else if let end = path.range(of: "/.git/")?.upperBound {
                let name = path[end...]
                let registration =
                    name.hasPrefix("worktrees/")
                    && (!name.dropFirst("worktrees/".count).contains("/") || name.hasSuffix("/HEAD")
                        || name.hasSuffix("/gitdir"))
                if name == "HEAD" || name == "packed-refs" || name == "config"
                    || (name.hasPrefix("refs/heads/") && !name.hasSuffix(".lock")) || name == "worktrees"
                    || registration
                {
                    gitDirectories.insert(String(path[..<path.index(before: end)]))
                }
            }
        }
        for path in moved {
            guard let root = roots.first(where: { path.hasPrefix($0 + "/") }) else { continue }
            let names = path.dropFirst(root.count + 1).split(separator: "/")
            if !names.contains(where: { ProjectDiscovery.isIgnoredDirectory(String($0)) }) {
                rescan = true
                break
            }
        }
    }
}
