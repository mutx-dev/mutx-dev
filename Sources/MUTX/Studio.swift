import AppKit
import CoreServices
import MUTXCore
import Observation
import UniformTypeIdentifiers

enum Sheet: String, Identifiable {
    case command, report, selection, files, guide, compare, sinceCheck, alternatives, setup
    var id: String { rawValue }
}

enum AppSection: String, CaseIterable {
    case tidy = "Tidy", storage = "Storage", usage = "Usage", projects = "Projects"
}

enum Tab { case changes, checks }

@Observable @MainActor
final class Studio {
    let catalog: WorkspaceCatalog
    var section: AppSection = .tidy
    var showingWorkspace = false

    init(catalog: WorkspaceCatalog = WorkspaceCatalog()) {
        self.catalog = catalog
        recent = catalog.defaults.stringArray(forKey: "studio.recent") ?? []
        monitorEnabled = catalog.defaults.object(forKey: "studio.live") as? Bool ?? true
    }

    func showWorkspace() {
        guard !running, !opening else { return }
        section = .projects
        if catalog.configured {
            showingWorkspace = true
        } else {
            sheet = .setup
        }
    }

    var repository: Repository?
    var example: Example?
    var base: Source?
    var inputs = [Input]()
    var preview: MUTXCore.Preview?
    var evidence: Evidence?
    var interruption: String?
    var tab = Tab.changes
    var selectedPath: String?
    var selectedCheck: UUID?
    var selectedContributor: Int?
    var sharedOnly = false
    var fileQuery = ""
    var sourceQuery = ""
    var branchFilter = [Int]()
    var sheet: Sheet?
    var editID = ""
    var opening = false
    var refreshing = false
    var running = false
    var error: String?
    var previewError: String?
    var toast: String?
    var command = ""
    var compare = false
    var currentRun: [Int]?
    var liveLog: CheckLog?
    var requiresRefresh = false
    var watching = false
    var recent: [String]
    var monitorEnabled: Bool {
        didSet {
            catalog.defaults.set(monitorEnabled, forKey: "studio.live")
            observe()
            catalog.setLive(monitorEnabled)
            if monitorEnabled { refresh() }
        }
    }

    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var awake = true
    @ObservationIgnored private var resume: FSEventStreamEventId?
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var watch: Watch?
    @ObservationIgnored private var pendingRefresh: Task<Void, Never>?
    @ObservationIgnored private var refreshAgain = false

    var canCheck: Bool {
        !showingWorkspace && !running && !refreshing && !opening && !requiresRefresh && !inputs.isEmpty
            && preview?.merge.isClean == true
            && previewError == nil
    }
    var canShare: Bool {
        !showingWorkspace && preview != nil && !opening && !refreshing && !requiresRefresh
            && previewError == nil && !running
    }
    var isSample: Bool { example != nil }
    var confirming: Bool { refreshing || requiresRefresh || opening }
    var matches: Bool {
        evidence != nil && evidence?.signature == preview?.signature && !confirming && previewError == nil
    }

    var visibleFiles: [FileReview] {
        (preview?.files ?? []).filter { file in
            (!sharedOnly || file.contributors.count > 1)
                && (branchFilter.isEmpty || file.contributors.contains(where: branchFilter.contains))
                && (fileQuery.isEmpty || file.path.localizedCaseInsensitiveContains(fileQuery))
        }
    }

    var activeFile: FileReview? {
        let filtered = visibleFiles
        return filtered.first { $0.path == selectedPath } ?? filtered.first
    }

    func chooseFolder() {
        guard !running else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open Repository"
        panel.message = "Choose a local Git repository or one of its worktrees."
        panel.begin { [weak self] response in
            if response == .OK, let url = panel.url { self?.open(url) }
        }
    }

    func open(_ url: URL? = nil, selecting checkouts: [LocalCheckout] = []) {
        guard !running else { return }
        section = .projects
        loadTask?.cancel()
        watch = nil
        watching = false
        pendingRefresh?.cancel()
        pendingRefresh = nil
        opening = true
        refreshing = false
        error = nil
        refreshAgain = false
        loadTask = Task {
            do {
                let demo = url == nil ? try await Example() : nil
                guard let destination = url ?? demo?.folder else { return }
                let repo = try await Repository.open(destination)
                try Task.checkCancellation()
                let selected = try checkouts.map { checkout in
                    guard let source = repo.sources.first(where: { $0.folder?.path == checkout.id }),
                        source.head == checkout.head,
                        source.branch == checkout.branch.map({ "refs/heads/" + $0 })
                    else {
                        catalog.scan()
                        throw Failure(
                            "A selected worktree changed. Review the refreshed workspace and try again.")
                    }
                    return Input(source)
                }
                clear()
                showingWorkspace = false
                example = demo
                repository = repo
                base = repo.defaultBase
                if demo != nil {
                    inputs = Example.selection.compactMap { name in
                        repo.sources.first(where: { $0.name == name }).map { Input($0) }
                    }
                    command = Example.command
                    compare = true
                } else {
                    if !selected.isEmpty {
                        inputs = selected
                    } else if let current = repo.initialSource,
                        current.id != repo.defaultBase.id || repo.sources.count == 1
                    {
                        inputs = [Input(current)]
                    }
                    remember(repo.folder)
                }
                opening = false
                observe()
                build()
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                    opening = false
                    observe()
                    // The previous rehearsal was unwatched while opening the new selection.
                    refresh()
                }
            }
        }
    }

    func closeRepository() {
        guard !running else { return }
        loadTask?.cancel()
        pendingRefresh?.cancel()
        pendingRefresh = nil
        watch = nil
        watching = false
        opening = false
        refreshing = false
        clear()
        showingWorkspace = catalog.configured
    }

    private func clear() {
        resetFilters()
        sourceQuery = ""
        selectedPath = nil
        tab = .changes
        preview = nil
        error = nil
        previewError = nil
        sheet = nil
        evidence = nil
        interruption = nil
        selectedCheck = nil
        toast = nil
        command = ""
        compare = false
        inputs = []
        repository = nil
        example = nil
        base = nil
        requiresRefresh = false
        refreshAgain = false
    }

    func resetFilters() {
        sharedOnly = false
        branchFilter = []
        fileQuery = ""
        selectedContributor = nil
    }

    func focus(_ indices: [Int]) {
        let focused = branchFilter == indices && tab == .changes
        resetFilters()
        tab = .changes
        branchFilter = focused ? [] : indices
        selectedPath = nil
        if indices.count > 1 {
            selectedPath = visibleFiles.first { file in indices.allSatisfy(file.contributors.contains) }?.path
        }
    }

    func stepFile(by offset: Int) {
        let files = visibleFiles
        let path = activeFile?.path
        guard let current = files.firstIndex(where: { $0.path == path }),
            files.indices.contains(current + offset)
        else { return }
        selectedPath = files[current + offset].path
        selectedContributor = nil
    }

    func remember(_ url: URL) {
        recent = Array(([url.path] + recent.filter { $0 != url.path }).prefix(10))
        catalog.defaults.set(recent, forKey: "studio.recent")
    }

    func clearRecent() {
        recent = []
        catalog.defaults.removeObject(forKey: "studio.recent")
    }

    func selectBase(_ source: Source) {
        guard !running, base?.id != source.id else { return }
        base = source
        inputs.removeAll { $0.id == source.id }
        changedSelection()
    }

    func toggle(_ source: Source) {
        guard !running else { return }
        if let position = inputs.firstIndex(where: { $0.id == source.id }) {
            inputs.remove(at: position)
        } else {
            inputs.append(Input(source))
        }
        changedSelection()
    }

    func move(_ source: Source, to destination: Int) {
        guard !running, let old = inputs.firstIndex(where: { $0.id == source.id }),
            inputs.indices.contains(destination), old != destination
        else { return }
        let item = inputs.remove(at: old)
        inputs.insert(item, at: destination)
        changedSelection()
    }

    func setEdits(_ id: String, include: Bool, files: Set<String> = []) {
        guard !running, let index = inputs.firstIndex(where: { $0.id == id }) else { return }
        let input = Input(inputs[index].source, edits: include, newFiles: include ? files : [])
        guard inputs[index] != input else { return }
        inputs[index] = input
        changedSelection()
    }

    func changedSelection() {
        resetFilters()
        selectedPath = nil
        tab = .changes
        observe()
        build(reload: true)
    }

    func refresh() {
        guard !opening, repository != nil else { return }
        if running || refreshing {
            refreshAgain = true
            return
        }
        build(reload: true)
    }

    /// In the background the open repository isn't watched. Coming back replays what changed meanwhile, so the
    /// preview rebuilds once if it needs to, not on every save an agent makes while nobody is looking.
    func setAwake(_ awake: Bool) {
        guard awake != self.awake else { return }
        self.awake = awake
        catalog.setAwake(awake)
        if awake {
            if let resume { observe(since: resume) }
        } else if watch != nil {
            resume = Watch.mark
            watch = nil
        }
    }

    private func observe(since: FSEventStreamEventId = Watch.now) {
        watch = nil
        watching = false
        resume = nil
        guard monitorEnabled, let repository else { return }
        guard awake else {
            resume = Watch.mark
            watching = true
            return
        }
        let files = WatchedFiles(repository: repository, inputs: inputs)
        watch = Watch(files: files, since: since) { [weak self] in
            Task { @MainActor in self?.noticedChange() }
        }
        watching = watch != nil
    }

    private func noticedChange() {
        guard repository != nil, monitorEnabled, !opening else { return }
        requiresRefresh = true
        guard pendingRefresh == nil else { return }
        pendingRefresh = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            pendingRefresh = nil
            refresh()
        }
    }

    private func build(reload: Bool = false, adopting candidate: Check? = nil) {
        guard let repo = repository, let base else { return }
        loadTask?.cancel()
        refreshing = true
        requiresRefresh = false
        previewError = nil
        let original = inputs
        loadTask = Task {
            do {
                var current = repo
                var target = base
                var sources = original
                if reload {
                    current = try await repo.reloaded()
                    try Task.checkCancellation()
                    repository = current
                    guard let freshBase = current.sources.first(where: { $0.id == base.id }) else {
                        throw Failure("The base branch is no longer available. Choose another base.")
                    }
                    target = freshBase
                    sources = try original.map { input in
                        guard let next = current.sources.first(where: { $0.id == input.id }) else {
                            throw Failure(
                                "\(input.source.name) disappeared. Remove it from the selection to continue.")
                        }
                        if input.edits, next.folder?.path != input.source.folder?.path {
                            throw Failure("The checkout for \(next.name) moved. Remove it and select it again.")
                        }
                        return Input(next, edits: input.edits, newFiles: input.newFiles)
                    }
                    self.base = target
                    inputs = sources
                }
                let result =
                    sources.isEmpty
                    ? nil : try await MUTXCore.Preview.make(repository: current, base: target, inputs: sources)
                try Task.checkCancellation()
                if let candidate, let result {
                    if let verified = evidence?.adopting(candidate, in: result) {
                        evidence = verified
                        interruption = nil
                        selectedCheck = candidate.id
                    } else {
                        notify("Files changed. Check this combination again.")
                    }
                } else if let evidence, evidence.signature == preview?.signature,
                    evidence.signature != result?.signature, tab != .checks
                {
                    notify("Files changed since the last check.")
                }
                preview = result
                if let result { inputs = result.snapshots.map(\.input) }
                if let selectedPath, result?.files.contains(where: { $0.path == selectedPath }) != true {
                    self.selectedPath = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                previewError = error.localizedDescription
            }
            if !Task.isCancelled {
                refreshing = false
                if refreshAgain {
                    refreshAgain = false
                    refresh()
                }
            }
        }
    }

    func beginCheck() {
        guard canCheck, let preview else { return }
        let requested = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !requested.isEmpty else { return }
        sheet = nil
        running = true
        tab = .checks
        let compareFailures = compare
        checkTask = Task {
            defer { finishCheck() }
            var completed = false
            do {
                let full = try await attempt(
                    preview, command: requested, indices: Array(preview.snapshots.indices))
                try Task.checkCancellation()
                completed = true
                interruption = nil
                evidence = Evidence(preview: preview, command: requested, combined: full)
                selectedCheck = full.id
                if !full.passed, compareFailures { try await diagnose(preview, command: requested) }
            } catch is CancellationError {
                if !completed, evidence != nil { interruption = "Rerun stopped" }
                notify(completed ? "Comparison stopped" : "Check stopped")
            } catch {
                if !completed, evidence != nil { interruption = "Rerun interrupted" }
                self.error = error.localizedDescription
            }
        }
    }

    func compareAgain() {
        guard canCheck, matches, let preview, let previous = evidence, !previous.combined.passed else { return }
        sheet = nil
        running = true
        tab = .checks
        selectedCheck = previous.combined.id
        checkTask = Task {
            defer { finishCheck() }
            do {
                try await diagnose(preview, command: previous.command)
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                } else {
                    notify("Comparison stopped")
                }
            }
        }
    }

    func testAlternatives() {
        guard canCheck, matches, let preview, let previous = evidence else { return }
        let pending = previous.options.filter { $0.check == nil }
        guard !pending.isEmpty else { return }
        running = true
        tab = .checks
        checkTask = Task {
            defer { finishCheck() }
            do {
                for option in pending {
                    let result = try await attempt(preview, command: previous.command, indices: option.indices)
                    evidence?.alternatives.append(result)
                    selectedCheck = result.id
                }
            } catch is CancellationError {
                notify("Comparison stopped")
            } catch {
                sheet = nil
                self.error = error.localizedDescription
            }
        }
    }

    func chooseAlternative(_ check: Check) {
        guard canCheck, matches, check.passed,
            evidence?.options.contains(where: { $0.check?.id == check.id }) == true
        else { return }
        sheet = nil
        resetFilters()
        tab = .checks
        inputs = check.indices.map { inputs[$0] }
        observe()
        build(reload: true, adopting: check)
    }

    private func attempt(_ preview: MUTXCore.Preview, command: String, indices: [Int]) async throws -> Check {
        let output = CheckLog()
        currentRun = indices
        liveLog = output
        return try await preview.check(command: command, indices: indices, log: output)
    }

    private func diagnose(_ preview: MUTXCore.Preview, command: String) async throws {
        // Continue a stopped comparison only when the command and snapshot still match.
        let completed = evidence?.comparisons.count ?? 0
        for indices in preview.comparisonPlan.dropFirst(completed) {
            let comparison = try await attempt(preview, command: command, indices: indices)
            evidence?.comparisons.append(comparison)
            if !comparison.passed {
                selectedCheck = comparison.id
                break
            }
        }
        evidence?.complete = !preview.comparisonPlan.isEmpty
    }

    private func finishCheck() {
        running = false
        currentRun = nil
        liveLog = nil
        checkTask = nil
        refreshAgain = false
        requiresRefresh = true
        refresh()
    }

    func stop() { checkTask?.cancel() }

    func prepareForExit() -> [Task<Void, Never>] {
        watch = nil
        pendingRefresh?.cancel()
        let tasks = [running ? checkTask : nil, opening || refreshing ? loadTask : nil].compactMap { $0 }
        for task in tasks { task.cancel() }
        clear()
        return tasks + catalog.stop()
    }

    func copy(_ text: String, message: String = "Copied") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        notify(message)
    }

    func exportPatch() {
        guard canCheck, let preview else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(preview.repository.name)-\(preview.merge.tree.shortHash).patch"
        panel.title = "Export Combined Patch"
        panel.message = "The patch includes the selected edits relative to \(preview.base.name)."
        panel.begin { [weak self] response in
            guard response == .OK, let file = panel.url else { return }
            Task {
                do {
                    let patch = try await preview.exportPatch()
                    try patch.write(to: file, options: .atomic)
                    self?.notify("Patch exported")
                } catch { self?.error = error.localizedDescription }
            }
        }
    }

    func notify(_ message: String) {
        toastTask?.cancel()
        toast = message
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            if !Task.isCancelled { toast = nil }
        }
    }
}
