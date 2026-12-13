import AppKit
import Foundation
import MUTXCore
import Observation
import UserNotifications

/// Free space at one moment, kept hourly so the overview can chart it.
struct SpaceSample: Codable, Equatable, Sendable {
    let date: Date
    let free: Int64

    /// Keeps the latest sample per clock hour for 91 days.
    static func record(_ sample: SpaceSample, in samples: [SpaceSample], calendar: Calendar = .current)
        -> [SpaceSample]
    {
        let hour = calendar.dateInterval(of: .hour, for: sample.date)?.start ?? sample.date
        let cutoff = sample.date.addingTimeInterval(-91 * 86_400)
        var kept = samples.filter {
            $0.date >= cutoff && (calendar.dateInterval(of: .hour, for: $0.date)?.start ?? $0.date) != hour
        }
        kept.append(sample)
        return kept.sorted { $0.date < $1.date }
    }
}

/// What the overview shows for one rule: its effective mode and what the last survey found.
struct RuleStatus: Identifiable {
    let rule: any TidyRule
    let mode: TidyMode
    let findings: [TidyFinding]
    let problem: String?
    var id: String { rule.id }
    var bytes: Int64 { findings.reduce(0) { $0 &+ $1.bytes } }
}

/// The overview's numbers, derived from rules, policy, the latest survey and the journal. Pure, so it is tested.
struct TidyOverview {
    let rules: [RuleStatus]
    let automatic: Int64
    let review: Int64
    /// Findings of automatic rules that the person's corrections hold for review, with why, by finding id.
    let held: [String: String]

    init(rules: [any TidyRule], policy: TidyPolicy, survey: TidySurvey?) {
        let outcomes = Dictionary(
            (survey?.outcomes ?? []).map { ($0.rule, $0) }, uniquingKeysWith: { a, _ in a })
        self.rules = rules.map { rule in
            let mode = policy.mode(for: rule)
            let outcome = mode == .off ? nil : outcomes[rule.id]
            return RuleStatus(
                rule: rule, mode: mode, findings: (outcome?.findings ?? []).sorted { $0.bytes > $1.bytes },
                problem: outcome?.problem)
        }
        let held = Dictionary(
            self.rules.filter { $0.mode == .automatic }.flatMap(\.findings).compactMap { finding in
                policy.held(finding).map { (finding.id, $0) }
            }, uniquingKeysWith: { first, _ in first })
        self.held = held
        let active = self.rules.filter { $0.mode != .off }.flatMap(\.findings)
        automatic = Self.automatic(self.rules, held).reduce(0) { $0 &+ $1.bytes }
        review = active.reduce(0) { $0 &+ $1.bytes } &- automatic
    }

    private static func automatic(_ rules: [RuleStatus], _ held: [String: String]) -> [TidyFinding] {
        rules.filter { $0.mode == .automatic }.flatMap(\.findings).filter { held[$0.id] == nil }
    }

    /// Rules that would run unattended by default but the person has never seen as automatic. Pinned to review
    /// until they choose, so a rule added in an update never runs on its own unannounced. Unattended runs already
    /// treat them as review (`TidyPolicy.unattendedMode`); pinning makes the app say so too.
    static func unannounced(_ rules: [any TidyRule], policy: TidyPolicy) -> [any TidyRule] {
        rules.filter {
            policy.modes[$0.id] == nil && policy.mode(for: $0) == .automatic
                && !policy.consented.contains($0.id)
        }
    }

    /// Splits rules an update added. With automatic tidying on, regenerable ones (tool scratch and caches) join it: the
    /// person already chose to have that class cleaned without asking. The rest suggest until the person chooses.
    static func admit(_ new: [any TidyRule], policy: TidyPolicy) -> (
        joining: [any TidyRule], held: [any TidyRule]
    ) {
        guard policy.automatic else { return ([], new) }
        return (new.filter { $0.safety == .regenerable }, new.filter { $0.safety != .regenerable })
    }

    /// What unattended runs finished after `date` reclaimed, for one notification. Nil when nothing new.
    static func announcement(_ runs: [TidyRun], after date: Date)
        -> (bytes: Int64, items: Int, latest: Date, runs: [String])?
    {
        let fresh = runs.filter { run in
            run.trigger != .manual && run.finished.map { $0 > date } == true
        }
        guard let latest = fresh.compactMap(\.finished).max() else { return nil }
        return (
            fresh.reduce(0) { $0 &+ reclaimed($1) }, fresh.reduce(0) { $0 + $1.entries.count }, latest,
            fresh.map(\.id)
        )
    }

    var total: Int64 { automatic &+ review }
    var findings: [TidyFinding] { rules.flatMap(\.findings) }
    var automaticFindings: [TidyFinding] { Self.automatic(rules, held) }
    /// What a person decides on: findings of review rules and those corrections hold back.
    var reviewFindings: [TidyFinding] {
        rules.flatMap { status in
            status.findings.filter { status.mode == .review || held[$0.id] != nil }
        }
    }

    func group(_ group: TidyGroup) -> [RuleStatus] { rules.filter { $0.rule.group == group } }

    /// Bytes each run promised to free, measured at plan time: restored entries no longer count.
    static func reclaimed(_ run: TidyRun) -> Int64 {
        run.entries.filter { $0.state != .restored }.reduce(0) { $0 &+ $1.promised }
    }

    /// Bytes reclaimed per bin, split into unattended runs and runs a person started.
    static func reclaimed(_ runs: [TidyRun], dates: [Date], range: TimeRange, calendar: Calendar = .current)
        -> (
            unattended: [Double?], manual: [Double?]
        )
    {
        var unattended = [Date: Double]()
        var manual = [Date: Double]()
        let unit: Calendar.Component = range == .hours ? .hour : .day
        for run in runs {
            guard let bin = calendar.dateInterval(of: unit, for: run.started)?.start else { continue }
            let bytes = Double(reclaimed(run))
            if run.trigger == .manual {
                manual[bin, default: 0] += bytes
            } else {
                unattended[bin, default: 0] += bytes
            }
        }
        return (dates.map { unattended[$0] ?? 0 }, dates.map { manual[$0] ?? 0 })
    }

    /// The latest free-space sample in each bin; nil where nothing was sampled.
    static func free(_ samples: [SpaceSample], dates: [Date], range: TimeRange, calendar: Calendar = .current)
        -> [Double?]
    {
        let unit: Calendar.Component = range == .hours ? .hour : .day
        var latest = [Date: SpaceSample]()
        for sample in samples {
            guard let bin = calendar.dateInterval(of: unit, for: sample.date)?.start else { continue }
            if latest[bin].map({ sample.date > $0.date }) ?? true { latest[bin] = sample }
        }
        return dates.map { latest[$0].map { Double($0.free) } }
    }
}

/// The engine calls the model makes. Tests substitute an executor that uses a stand-in Trash and journal.
struct TidyActions: Sendable {
    var context: @Sendable (_ bollard: Bool, _ folders: [URL]) async -> TidyContext
    var survey: @Sendable (TidyContext) async -> TidySurvey
    var apply: @Sendable (TidyPlan, TidyContext) async -> TidyRun
    /// Why each entry couldn't be put back, by entry id.
    var restore: @Sendable ([TidyEntry]) async -> [String: String]
    var redo: @Sendable ([TidyEntry], TidyContext) async -> TidyRun
    var reconcile: @Sendable () async -> Void
    var journal: TidyJournal
    /// The last survey the engine saved, shown at launch while a new one runs.
    var saved: @Sendable () -> TidySurvey? = { nil }

    static let live = TidyActions(
        context: { await TidyEngine.context(bollard: $0, projectFolders: $1) },
        survey: { await TidyEngine.survey($0) },
        apply: { await TidyEngine.apply($0, trigger: .manual, context: $1) },
        restore: { await TidyEngine.restore($0) },
        redo: { await TidyEngine.redo($0, context: $1) },
        reconcile: { await TidyEngine.reconcile() },
        journal: .shared, saved: { TidySurvey.saved() })
}

/// What a finished run did, for the cleanup report: moved, kept with reasons, and failed.
struct CleanupReport: Identifiable {
    let run: TidyRun
    /// Finding ids MUTX tried to act on but couldn't. Every other skip was refused before acting.
    let failed: Set<String>
    var id: String { run.id }

    var removed: [TidyEntry] { run.entries }
    var kept: [TidyRun.Skip] { run.skipped.filter { !$0.finding.isEmpty && !failed.contains($0.finding) } }
    var failures: [TidyRun.Skip] { run.skipped.filter { $0.finding.isEmpty || failed.contains($0.finding) } }
}

/// One completed move to Trash, registered with the window's undo manager. Its entries follow redo, so a later
/// undo puts back what redo moved.
@MainActor
final class UndoToken {
    var entries: [TidyEntry]
    /// True while the action sits on the redo stack.
    var undone = false
    /// True from Undo until its items are back. Redo can't be checked against items still in Trash.
    var puttingBack = false

    init(entries: [TidyEntry]) { self.entries = entries }

    var name: String { TidyModel.actionName(entries.count) }
}

/// The transient "Moved 12 items to Trash · Undo" line shown after a run.
struct UndoBanner: Identifiable {
    let id = UUID()
    let text: String
    let token: UndoToken
}

/// Owns everything the Tidy section shows. Surveys run off the main actor; unattended applying is the
/// LaunchAgent's job, so the app only acts when a person asks.
@Observable @MainActor
final class TidyModel {
    private(set) var policy: TidyPolicy
    /// Why the saved policy can't be read. While set, the defaults apply and nothing is saved until a reset.
    private(set) var policyProblem: String?
    private(set) var survey: TidySurvey?
    private(set) var coverage: CoverageReport?
    private(set) var runs: [TidyRun] = []
    private(set) var reclaimedWeek: Int64 = 0
    private(set) var space: [SpaceSample]
    private(set) var free: Int64?
    private(set) var capacity: Int64?
    private(set) var phase: String?
    private(set) var measuringCoverage = false
    private(set) var applying = false
    private(set) var banner: UndoBanner?
    var report: CleanupReport?
    var notice: String?
    var tab = TidyTab.overview

    @ObservationIgnored var projectFolders: @MainActor () -> [URL] = { [] }
    @ObservationIgnored var bollard: @MainActor () -> Bool = { false }
    @ObservationIgnored var minutes: @MainActor () -> Int = { 30 }
    @ObservationIgnored var alerts: @MainActor () -> Bool = { false }
    /// The main window's undo manager, set by the Tidy view. Completed runs register Undo here.
    @ObservationIgnored weak var undoManager: UndoManager?
    @ObservationIgnored var actions: TidyActions
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let policyFile: URL
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var watcher: (any DispatchSourceFileSystemObject)?
    @ObservationIgnored private var ticket = 0
    @ObservationIgnored private var attended = false
    /// When the last survey and the last scheduled check began.
    @ObservationIgnored private(set) var surveyed: Date?
    @ObservationIgnored private var checked: Date?
    /// Undo, redo and the banner's button run one at a time, in order.
    @ObservationIgnored private var queue: Task<Void, Never>?
    @ObservationIgnored private var tokens: [UndoToken] = []
    @ObservationIgnored private var bannerTask: Task<Void, Never>?
    @ObservationIgnored private var notifications: TidyNotifications?

    /// How long the undo banner stays.
    static let bannerSeconds = 6

    init(
        defaults: UserDefaults = .standard, policyFile: URL = TidyPolicy.file, actions: TidyActions = .live
    ) {
        self.defaults = defaults
        self.policyFile = policyFile
        self.actions = actions
        (policy, policyProblem) = TidyPolicy.read(from: policyFile)
        space =
            defaults.data(forKey: "tidy.space").flatMap {
                try? JSONDecoder().decode([SpaceSample].self, from: $0)
            }
            ?? []
        migrateConsent()
    }

    static func actionName(_ count: Int) -> String {
        "Move \(count) \(count == 1 ? "Item" : "Items") to Trash"
    }

    var overview: TidyOverview { TidyOverview(rules: TidyEngine.rules, policy: policy, survey: survey) }
    var busy: Bool { phase != nil || applying }
    var lastRun: TidyRun? { runs.first { $0.finished != nil } }
    /// The schedule runs hourly, so the next run is an hour after the last scheduled one.
    var nextScheduled: Date? {
        guard let last = runs.first(where: { $0.trigger == .scheduled }) else { return nil }
        return max(last.started.addingTimeInterval(3600), .now)
    }

    /// When the next unattended run happens, stated honestly: the app itself never tidies unattended.
    func nextRun(scheduled: Bool) -> String {
        guard policy.automatic else { return "Paused" }
        guard scheduled else { return "Not scheduled" }
        return nextScheduled.map { $0.formatted(date: .omitted, time: .shortened) } ?? "Within the hour"
    }

    func start() {
        guard timer == nil else { return }
        // The last survey's figures right away, marked by its date; a fresh survey replaces them shortly.
        if survey == nil { survey = actions.saved() }
        installNotificationActions()
        timer = Task(priority: .background) { [weak self] in
            await self?.actions.reconcile()
            // Show history right away; the first survey can take a while on a large home folder.
            await self?.reloadJournal()
            while !Task.isCancelled {
                guard let self else { return }
                self.watchPolicy()
                self.sampleSpace()
                await self.tick()
                do { try await Task.sleep(for: .seconds(60), tolerance: .seconds(10)) } catch { return }
            }
        }
    }

    /// Whether someone can see MUTX: the app is in front. Set by the app delegate.
    func attend(_ present: Bool) {
        attended = present
        if present { surveyIfDue() }
    }

    /// Also called by the menu bar panel, which can open without bringing the app forward.
    func surveyIfDue(now: Date = .now) {
        if !busy, Schedule.due(since: surveyed, minutes: minutes(), now: now) { refresh() }
    }

    /// A survey is a minute of full CPU and a few hundred megabytes on a large home folder, so the schedule only
    /// surveys while someone is looking. Unattended, it reads the journal instead, which is all notices need; the
    /// LaunchAgent keeps `status.json` current for Bollard.
    func tick(now: Date = .now) async {
        if attended {
            surveyIfDue(now: now)
        } else if Schedule.due(since: checked, minutes: minutes(), now: now) {
            checked = now
            await reloadJournal()
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        watcher?.cancel()
        watcher = nil
        task?.cancel()
        bannerTask?.cancel()
        ticket += 1
        phase = nil
    }

    /// Survey every enabled rule and reload the journal. A newer request replaces an older one. Onboarding passes
    /// the folders it suggests so the first survey can include them before anything is saved.
    func refresh(projectFolders override: [URL]? = nil) {
        guard !applying else { return }
        ticket += 1
        let id = ticket
        task?.cancel()
        surveyed = .now
        checked = surveyed
        phase = "Checking rules"
        let folders = override ?? projectFolders()
        let bollard = bollard()
        task = Task(priority: .utility) {
            let context = await actions.context(bollard, folders)
            let result = await actions.survey(context)
            guard !Task.isCancelled, id == ticket else { return }
            survey = result
            (policy, policyProblem) = TidyPolicy.read(from: policyFile)
            holdNewRules()
            await reloadJournal()
            if id == ticket { phase = nil }
            relieveMemory()
        }
    }

    func measureCoverage() {
        guard !measuringCoverage else { return }
        measuringCoverage = true
        let folders = projectFolders()
        let bollard = bollard()
        Task(priority: .utility) {
            defer { measuringCoverage = false }
            // A resident indexer answers from its live index and warm territories in well under a second.
            if ResidentClient.running(in: DiskIndex.directory(default: TidyJournal.directory)),
                let warm = await ResidentClient.coverage()
            {
                coverage = warm
                return
            }
            let context = await actions.context(bollard, folders)
            do {
                coverage = try await CoverageReport.measure(context, rules: TidyEngine.rules)
            } catch {
                notice = "Couldn’t measure coverage. \(error.localizedDescription)"
            }
        }
    }

    func sampleSpace() {
        let home = URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory)
        let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey])
        let total = values?.volumeTotalCapacity.map(Int64.init)
        if capacity != total { capacity = total }
        guard let available = values?.volumeAvailableCapacity.map(Int64.init) else { return }
        // Free space moves by a few bytes every minute. Publishing only what the readouts can show keeps the
        // menu bar label and an open window from redrawing for nothing.
        if free.map(Readout.size) != Readout.size(available) { free = available }
        // The chart keeps one sample an hour. Rewriting three months of samples every minute only moved its last
        // point, so a new sample is taken, and saved, once each hour.
        let now = Date.now
        if let last = space.last, Calendar.current.isDate(last.date, equalTo: now, toGranularity: .hour) {
            return
        }
        space = SpaceSample.record(SpaceSample(date: now, free: available), in: space)
        defaults.set(try? JSONEncoder().encode(space), forKey: "tidy.space")
    }

    // MARK: Policy

    /// Applies `change` to the policy on disk, never to the copy in memory, so edits made by the CLI or MCP since
    /// the last read survive. Returns true when the change is on disk.
    @discardableResult
    func update(_ change: (inout TidyPolicy) -> Void) -> Bool {
        do {
            let next = try TidyPolicy.update(at: policyFile, change)
            policyProblem = nil
            guard next != policy else { return true }
            policy = next
            refresh()
            return true
        } catch {
            (policy, policyProblem) = TidyPolicy.read(from: policyFile)
            notice = "Couldn’t save tidy settings. \(error.localizedDescription)"
            return false
        }
    }

    /// Sets an unreadable policy file aside and starts from the defaults. The old file stays beside it.
    func resetPolicy() {
        do {
            let kept = try TidyPolicy.reset(at: policyFile)
            reloadPolicy()
            if let kept { notice = "MUTX kept the unreadable policy as \(kept.lastPathComponent)." }
        } catch {
            notice = "Couldn’t reset tidy settings. \(error.localizedDescription)"
        }
    }

    /// Picks up edits made outside the app. Atomic saves replace the file, so the folder is watched, not the file.
    private func watchPolicy() {
        guard watcher == nil else { return }
        let fd = open(policyFile.deletingLastPathComponent().path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in Task { @MainActor in self?.reloadPolicy() } }
        source.setCancelHandler { close(fd) }
        source.resume()
        watcher = source
    }

    func reloadPolicy() {
        let (next, problem) = TidyPolicy.read(from: policyFile)
        policyProblem = problem
        guard next != policy else { return }
        policy = next
        if !busy { refresh() }
    }

    /// Records in the policy that the person has seen these rules as automatic, so unattended runs may use them.
    func acknowledge(_ rules: [any TidyRule]) {
        let ids = rules.map(\.id)
        guard !Set(ids).isSubset(of: policy.consented) else { return }
        update { $0.consented = Array(Set($0.consented).union(ids)).sorted() }
    }

    /// Earlier versions kept consent in the app's defaults, where the LaunchAgent couldn't see it. Moved into the
    /// policy once; the old key goes only after the policy has it.
    private func migrateConsent() {
        guard let ids = defaults.stringArray(forKey: "tidy.consented"), policyProblem == nil else { return }
        do {
            policy = try TidyPolicy.update(at: policyFile) {
                $0.consented = Array(Set($0.consented).union(ids)).sorted()
            }
            defaults.removeObject(forKey: "tidy.consented")
        } catch {
            // Kept for the next launch.
        }
    }

    /// Rules an update adds join automatic tidying or suggest, as `TidyOverview.admit` decides, and the person is told.
    private func holdNewRules() {
        guard defaults.bool(forKey: "tidy.onboarded"), policyProblem == nil else { return }
        let new = TidyOverview.unannounced(TidyEngine.rules, policy: policy)
        guard !new.isEmpty else { return }
        let (joining, held) = TidyOverview.admit(new, policy: policy)
        // The survey that called this already reflects the new modes, so there is nothing to re-check.
        do {
            policy = try TidyPolicy.update(at: policyFile) { policy in
                for rule in held { policy.modes[rule.id] = .review }
                policy.consented = Array(Set(policy.consented).union(new.map(\.id))).sorted()
            }
        } catch {
            notice = "Couldn’t save tidy settings. \(error.localizedDescription)"
            return
        }
        var parts = [String]()
        if !joining.isEmpty {
            parts.append("Now tidying automatically: \(joining.map(\.title).formatted(.list(type: .and))).")
        }
        if !held.isEmpty {
            let names = held.map(\.title).formatted(.list(type: .and))
            parts.append(
                "New: \(names). \(held.count == 1 ? "It suggests" : "They suggest") until you set Automatic.")
        }
        notice = parts.joined(separator: " ")
    }

    func setMode(_ mode: TidyMode, for rule: any TidyRule) {
        update { policy in
            policy.modes[rule.id] = mode == rule.defaultMode ? nil : mode
            if mode == .automatic { policy.consented = Array(Set(policy.consented + [rule.id])).sorted() }
        }
    }

    func setHours(_ hours: Int, for rule: any TidyRule) {
        update { $0.hours[rule.id] = hours == rule.defaultHours ? nil : hours }
    }

    /// Protecting what a rule found corrects that rule.
    func protect(_ path: String) {
        let before = policy
        let findings = survey?.findings ?? []
        let saved = update { policy in
            guard !policy.protects(URL(filePath: path)) else { return }
            policy.protected.append(path)
            policy.correct(protecting: path, findings: findings, date: .now)
        }
        if saved {
            notice =
                "MUTX will leave \((path as NSString).abbreviatingWithTildeInPath) alone."
                + demotions(since: before)
        }
    }

    /// Forgets what the person corrected, for one rule or every rule.
    func forgetCorrections(of rule: String? = nil) {
        update { $0.forgetCorrections(of: rule) }
    }

    /// Where a rule asks first since `before` because of the person's corrections, as sentences. Empty when nowhere.
    private func demotions(since before: TidyPolicy) -> String {
        let known = Set(before.demotions.map { [$0.rule, $0.scope.lowercased()] })
        return policy.demotions.filter { !known.contains([$0.rule, $0.scope.lowercased()]) }.map { demotion in
            " \(TidyEngine.rule(demotion.rule)?.title ?? demotion.rule) now asks before acting in "
                + "\(TidyPolicy.place(demotion.scope)): you corrected it \(demotion.corrections) times there."
        }.joined()
    }

    func unprotect(_ path: String) {
        update { $0.protected.removeAll { $0 == path } }
    }

    // MARK: Acting

    /// Apply exactly these findings, which a person chose. The engine re-checks each one first. With `report`, the
    /// cleanup report opens afterwards. Moves to Trash can be undone with ⌘Z and from the banner.
    @discardableResult
    func apply(_ findings: [TidyFinding], report: Bool = true) async -> TidyRun? {
        guard !applying, !findings.isEmpty else { return nil }
        applying = true
        ticket += 1
        task?.cancel()
        phase = nil
        let context = await actions.context(bollard(), projectFolders())
        let run = await actions.apply(TidyPlan(findings: findings, created: context.now), context)
        applying = false
        forget(run)
        await reloadJournal()
        registerUndo(run.entries)
        if report { await show(run) }
        if run.entries.isEmpty, let skip = run.skipped.first {
            notice = "Nothing was changed. \(skip.reason)"
        }
        refresh()
        return run
    }

    /// Drops what `run` moved from the survey on screen, so the totals change now rather than after the next check.
    private func forget(_ run: TidyRun) {
        let gone = Set(run.entries.map(\.original))
        guard let current = survey, !gone.isEmpty else { return }
        survey = TidySurvey(
            date: current.date,
            outcomes: current.outcomes.map { outcome in
                .init(
                    rule: outcome.rule,
                    findings: outcome.findings.filter { $0.path.map(gone.contains) != true },
                    problem: outcome.problem, seconds: outcome.seconds)
            }, liveness: current.liveness)
    }

    /// "Tidy now": apply every automatic finding from the latest survey.
    func tidyNow(report: Bool = true) async {
        await apply(overview.automaticFindings, report: report)
    }

    /// Opens the cleanup report for `run`.
    func show(_ run: TidyRun) async {
        report = CleanupReport(run: run, failed: await actions.journal.failures(of: run.id))
    }

    func undo(_ run: TidyRun) async {
        await restore(run.entries.filter { $0.state == .trashed })
    }

    /// Put entries back. Whatever was put back can be moved to Trash again with Redo.
    func restore(_ entries: [TidyEntry]) async {
        guard !applying, !entries.isEmpty else { return }
        applying = true
        let before = policy
        let failures = await actions.restore(entries)
        applying = false
        // Putting items back records corrections in the policy.
        (policy, policyProblem) = TidyPolicy.read(from: policyFile)
        notice =
            (failures.isEmpty
                ? "Put back \(entries.count) \(entries.count == 1 ? "item" : "items")."
                : "\(failures.count) couldn’t be put back. \(failures.values.sorted()[0])")
            + demotions(since: before)
        await reloadJournal()
        refresh()
    }

    // MARK: Undo

    /// Registers a run's moves to Trash as one undoable action and shows the banner.
    private func registerUndo(_ entries: [TidyEntry]) {
        let trashed = entries.filter { $0.state == .trashed }
        guard !trashed.isEmpty else { return }
        let token = UndoToken(entries: trashed)
        tokens.append(token)
        if let undoManager { registerUndo(token, on: undoManager) }
        showBanner(token)
    }

    private func registerUndo(_ token: UndoToken, on manager: UndoManager) {
        token.undone = false
        manager.registerUndo(withTarget: token) { [weak self, weak manager] token in
            MainActor.assumeIsolated {
                guard let self, let manager else { return }
                // Undo runs inside the manager's undo group, so the redo must be registered right now.
                self.registerRedo(token, on: manager)
                token.puttingBack = true
                self.enqueue { model in await model.putBack(token) }
            }
        }
        manager.setActionName(token.name)
    }

    private func registerRedo(_ token: UndoToken, on manager: UndoManager) {
        token.undone = true
        manager.registerUndo(withTarget: token) { [weak self, weak manager] token in
            MainActor.assumeIsolated {
                guard let self, let manager else { return }
                self.registerUndo(token, on: manager)
                self.enqueue { model in await model.moveAgain(token) }
            }
        }
        manager.setActionName(token.name)
    }

    private func enqueue(_ work: @escaping @MainActor (TidyModel) async -> Void) {
        let previous = queue
        queue = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await work(self)
        }
    }

    /// The Undo half of a registered action.
    private func putBack(_ token: UndoToken) async {
        banner = nil
        await restore(token.entries.filter { $0.state == .trashed })
        token.puttingBack = false
        await pruneRedo()
    }

    /// The Redo half: moves the same items to Trash again, only while each is still the item that was put back.
    private func moveAgain(_ token: UndoToken) async {
        guard !applying else { return }
        guard await actions.journal.redoable(token.entries.map(\.id)) else {
            notice = "Couldn’t redo. Something changed after it was put back."
            return
        }
        applying = true
        let context = await actions.context(bollard(), projectFolders())
        let run = await actions.redo(token.entries, context)
        applying = false
        token.entries = run.entries.filter { $0.state == .trashed }
        if let skip = run.skipped.first {
            notice = "\(run.skipped.count) couldn’t be moved again. \(skip.reason)"
        }
        await reloadJournal()
        refresh()
    }

    /// Redo stays available only while every put-back item is unchanged; otherwise it is removed from the menu.
    private func pruneRedo() async {
        // A survey finishing between Undo and the put-back would otherwise drop the Redo it just registered.
        for token in tokens where token.undone && !token.puttingBack {
            guard !(await actions.journal.redoable(token.entries.map(\.id))) else { continue }
            undoManager?.removeAllActions(withTarget: token)
            tokens.removeAll { $0 === token }
        }
    }

    private func showBanner(_ token: UndoToken) {
        let count = token.entries.count
        banner = UndoBanner(text: "Moved \(count) \(count == 1 ? "item" : "items") to Trash", token: token)
        bannerTask?.cancel()
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.bannerSeconds))
            guard !Task.isCancelled else { return }
            self?.banner = nil
        }
    }

    /// The banner's Undo. Goes through the undo manager when the action is on top, so Redo follows.
    func undoBanner() {
        guard let banner else { return }
        self.banner = nil
        if let manager = undoManager, manager.canUndo, !banner.token.undone,
            manager.undoActionName == banner.token.name
        {
            manager.undo()
        } else {
            undoManager?.removeAllActions(withTarget: banner.token)
            enqueue { model in await model.putBack(banner.token) }
        }
    }

    func dismissBanner() { banner = nil }

    /// Waits for queued undo and redo work to finish.
    func settled() async { await queue?.value }

    func reloadJournal() async {
        let journal = actions.journal
        runs = await journal.runs().sorted { $0.started > $1.started }
        reclaimedWeek = await journal.reclaimed(since: .now.addingTimeInterval(-7 * 86_400))
        if let open = report, let run = runs.first(where: { $0.id == open.id }) {
            report = CleanupReport(run: run, failed: open.failed)
        }
        await pruneRedo()
        await announce()
    }

    // MARK: Notifications

    nonisolated static let cleanupCategory = "CLEANUP"
    nonisolated static let undoAction = "undo"

    private func installNotificationActions() {
        let delegate = TidyNotifications { [weak self] runs in
            guard let self else { return }
            let entries = self.runs.filter { runs.contains($0.id) }.flatMap(\.entries).filter {
                $0.state == .trashed
            }
            if entries.isEmpty {
                self.notice = "Nothing from that tidy is still in Trash."
            } else {
                self.enqueue { model in await model.restore(entries) }
            }
        }
        notifications = delegate
        let center = UNUserNotificationCenter.current()
        center.delegate = delegate
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: Self.cleanupCategory,
                actions: [UNNotificationAction(identifier: Self.undoAction, title: "Undo")],
                intentIdentifiers: [])
        ])
    }

    /// One notification for unattended runs that finished since the last one, so a scheduled tidy isn't silent.
    /// Its Undo action puts back what those runs moved to Trash.
    private func announce() async {
        guard let seen = defaults.object(forKey: "tidy.announced") as? Date else {
            defaults.set(Date.now, forKey: "tidy.announced")
            return
        }
        guard let news = TidyOverview.announcement(runs, after: seen) else { return }
        defaults.set(news.latest, forKey: "tidy.announced")
        guard news.bytes > 0, alerts() else { return }
        let content = UNMutableNotificationContent()
        content.title = "Tidy reclaimed \(Readout.size(news.bytes))"
        content.body = "Scheduled tidying moved \(news.items) \(news.items == 1 ? "item" : "items") to Trash."
        content.categoryIdentifier = Self.cleanupCategory
        content.userInfo = ["runs": news.runs]
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "tidy-reclaimed", content: content, trigger: nil))
    }
}

/// Routes the notification's Undo button to the model. Other notifications keep the system's default handling.
final class TidyNotifications: NSObject, UNUserNotificationCenterDelegate, Sendable {
    private let undo: @MainActor @Sendable ([String]) -> Void

    init(undo: @escaping @MainActor @Sendable ([String]) -> Void) {
        self.undo = undo
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse)
        async
    {
        guard response.actionIdentifier == TidyModel.undoAction,
            response.notification.request.content.categoryIdentifier == TidyModel.cleanupCategory
        else { return }
        let runs = response.notification.request.content.userInfo["runs"] as? [String] ?? []
        await undo(runs)
    }
}
