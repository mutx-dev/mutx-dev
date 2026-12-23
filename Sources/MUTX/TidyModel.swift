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
        let hour = calendar.dateInterval(of: .hour, for: sample.date)
        let cutoff = sample.date.addingTimeInterval(-91 * 86_400)
        var kept = samples.filter { previous in
            guard previous.date >= cutoff else { return false }
            guard let hour else { return previous.date != sample.date }
            return previous.date < hour.start || previous.date >= hour.end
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
    let reports: [TidyFinding]
    let problem: String?
    var id: String { rule.id }
    var bytes: Int64 { findings.reduce(0) { $0 &+ $1.bytes } }
}

/// The overview's numbers, derived from rules, policy, the latest survey and the journal. Pure, so it is tested.
struct TidyOverview {
    let rules: [RuleStatus]
    let automaticFindings: [TidyFinding]
    let reviewFindings: [TidyFinding]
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
            let items = (outcome?.findings ?? []).sorted {
                $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes
            }
            return RuleStatus(
                rule: rule, mode: mode, findings: items.filter(\.actionable),
                reports: items.filter { !$0.actionable }, problem: outcome?.problem)
        }
        var held = [String: String]()
        var ready = [TidyFinding]()
        var review = [TidyFinding]()
        for status in self.rules {
            for item in status.findings {
                if status.mode == .automatic {
                    guard let reason = policy.held(item) else {
                        ready.append(item)
                        continue
                    }
                    held[item.id] = reason
                }
                review.append(item)
            }
        }
        self.held = held
        automaticFindings = ready
        reviewFindings = review
        automatic = ready.reduce(0) { $0 &+ $1.bytes }
        self.review = review.reduce(0) { $0 &+ $1.bytes }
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
    var reports: [TidyFinding] { rules.flatMap(\.reports) }
    var problems: [RuleStatus] { rules.filter { $0.problem != nil } }

    func group(_ group: TidyGroup) -> [RuleStatus] { rules.filter { $0.rule.group == group } }

    /// Bytes each run promised to free, measured at plan time: restored entries and ones MUTX couldn't finish
    /// deleting don't count.
    static func reclaimed(_ run: TidyRun) -> Int64 {
        run.entries.reduce(0) { $0 &+ $1.reclaimed }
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
        var interval: DateInterval?
        for sample in samples {
            // Adjacent hourly samples usually share a local day, including on DST changes.
            if interval.map({ sample.date < $0.start || sample.date >= $0.end }) ?? true {
                interval = calendar.dateInterval(of: unit, for: sample.date)
            }
            guard let bin = interval?.start else { continue }
            if latest[bin].map({ sample.date > $0.date }) ?? true { latest[bin] = sample }
        }
        return dates.map { latest[$0].map { Double($0.free) } }
    }
}

/// Only the Rules view asks for every rule. A narrower result can never drive a broader review.
enum SurveyScope: Sendable {
    case everyday, worktrees, all

    var rules: [any TidyRule] {
        switch self {
        case .everyday:
            TidyEngine.rules.filter { NukeLevel.everyday($0.id) }
        case .worktrees:
            TidyEngine.rules.filter { $0.group == .worktrees }
        case .all:
            TidyEngine.rules
        }
    }

    func covers(_ request: Self) -> Bool {
        self == .all || self == request
    }
}

/// The engine calls the model makes. Tests substitute an executor that uses a stand-in Trash and journal.
struct TidyActions: Sendable {
    var context: @Sendable (_ bollard: Bool, _ folders: [URL]) async -> TidyContext
    var survey: @Sendable (TidyContext, SurveyScope, @escaping SurveyProgress.Observer) async -> TidySurvey
    var apply: @Sendable (TidyPlan, TidyContext) async -> TidyRun
    /// Why each entry couldn't be put back, by entry id.
    var restore: @Sendable ([TidyEntry]) async -> [String: String]
    var redo: @Sendable ([TidyEntry], TidyContext) async -> TidyRun
    var reconcile: @Sendable () async -> Void
    var journal: TidyJournal
    /// The last survey the engine saved, shown at launch while a new one runs.
    var saved: @Sendable () -> TidySurvey? = { nil }
    /// Keeps the cleanup panel's saved results young enough to act on when it opens.
    var warm: @Sendable (_ bollard: Bool) async -> Void = { _ in }

    static let live = TidyActions(
        context: { await TidyEngine.context(bollard: $0, projectFolders: $1) },
        survey: { await TidyEngine.survey($0, rules: $1.rules, progress: $2) },
        apply: { await TidyEngine.apply($0, trigger: .manual, context: $1) },
        restore: { await TidyEngine.restore($0) },
        redo: { await TidyEngine.redo($0, context: $1) },
        reconcile: { await TidyEngine.reconcile() },
        journal: .shared, saved: { TidySurvey.saved() },
        warm: { bollard in
            await SavedCleanup.refresh { await TidyEngine.context(bollard: bollard, projectFolders: $0) }
        })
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
    private(set) var policy: TidyPolicy {
        didSet { if oldValue != policy { rebuildOverview() } }
    }
    /// Why the saved policy can't be read. While set, the defaults apply and nothing is saved until a reset.
    private(set) var policyProblem: String?
    private(set) var survey: TidySurvey? {
        didSet { rebuildOverview() }
    }
    private(set) var overview: TidyOverview
    private(set) var coverage: CoverageReport?
    private(set) var runs: [TidyRun] = []
    private(set) var space: [SpaceSample]
    private(set) var free: Int64?
    private(set) var capacity: Int64?
    private(set) var phase: String?
    private(set) var progress: SurveyProgress?
    private(set) var surveyScope: SurveyScope?
    @ObservationIgnored private var runningScope: SurveyScope?
    @ObservationIgnored private var surveyRoots = [URL]()
    private(set) var cleanupRefresh: UInt64 = 0
    private(set) var measuringCoverage = false
    private(set) var applying = false
    private(set) var moveCount: (completed: Int, total: Int)?
    private(set) var stopping = false
    @ObservationIgnored private var currentMove: Task<TidyRun, Never>?
    private(set) var banner: UndoBanner?
    var report: CleanupReport?
    private(set) var cleanupRun: CleanupRunState?
    var notice: String?
    var tab = TidyTab.overview
    var intensity = NukeLevel.sweep
    private(set) var revision: UInt64 = 0

    @ObservationIgnored var inCleanup: @MainActor () -> Bool = { true }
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
    @ObservationIgnored private var warming: Task<Void, Never>?
    @ObservationIgnored private var warmed: Date?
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
        let loaded = TidyPolicy.read(from: policyFile)
        (policy, policyProblem) = loaded
        overview = TidyOverview(rules: TidyEngine.rules, policy: loaded.0, survey: nil)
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

    private func rebuildOverview() {
        revision &+= 1
        overview = TidyOverview(rules: TidyEngine.rules, policy: policy, survey: survey)
    }

    var busy: Bool { phase != nil || applying }

    var requestedScope: SurveyScope? {
        guard inCleanup() else { return nil }
        switch tab {
        // Menu bar figures and the schedule. The cleanup panel scans projects itself.
        case .overview: return cleanupRun == nil ? .everyday : nil
        case .worktrees: return .worktrees
        case .rules: return .all
        case .coverage, .activity: return nil
        }
    }

    var hasCurrentScope: Bool {
        guard let requestedScope else { return false }
        return surveyScope?.covers(requestedScope) == true && surveyRoots == projectFolders()
    }

    var canReviewSurvey: Bool {
        guard hasCurrentScope, let survey, survey.liveness.complete, policyProblem == nil, !applying else {
            return false
        }
        let age = Date.now.timeIntervalSince(survey.date)
        return age >= -60 && age <= 4 * 3600
    }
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
        if survey == nil, let saved = actions.saved() {
            surveyRoots = projectFolders()
            surveyScope = .all
            survey = saved
        }
        installNotificationActions()
        timer = Task(priority: .background) { [weak self] in
            await self?.actions.reconcile()
            // Show history right away; the first survey can take a while on a large home folder.
            self?.checked = .now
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
        if present {
            // The panel scans for itself, and one scan at a time can use the cache.
            warming?.cancel()
            surveyIfDue()
        }
    }

    /// The menu can open without bringing the main window forward.
    func surveyIfDue(now: Date = .now) {
        guard !applying, let scope = requestedScope else { return }
        guard runningScope != scope || surveyRoots != projectFolders() else { return }
        if runningScope != nil { pauseStandardSurvey() }
        if !hasCurrentScope {
            refresh()
        } else if Schedule.due(since: surveyed, minutes: minutes(), now: now) {
            // The figures on screen stay while they are checked again, so nobody waits for this one.
            refresh(priority: .unattended)
        }
    }

    func scopeChanged() {
        guard requestedScope != nil else { pauseStandardSurvey(); return }
        if attended { surveyIfDue() }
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
        if !attended { warm(now: now) }
    }

    /// Keeps the cleanup panel's results current while nobody is looking. Looks at most every half hour; `SavedCleanup` decides whether they are old enough to scan again.
    private func warm(now: Date) {
        guard !applying, Schedule.due(since: warmed, minutes: 30, now: now),
            !ProcessInfo.processInfo.isLowPowerModeEnabled
        else { return }
        warmed = now
        let bollard = bollard()
        warming?.cancel()
        warming = Task(priority: .unattended) {
            await actions.warm(bollard)
            relieveMemory()
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        watcher?.cancel()
        watcher = nil
        task?.cancel()
        warming?.cancel()
        bannerTask?.cancel()
        ticket += 1
        phase = nil
        progress = nil
        runningScope = nil
    }

    /// Changing the foreground view cancels its predecessor. Only completed surveys can drive actions. Someone is
    /// waiting unless the caller says otherwise.
    func refresh(projectFolders override: [URL]? = nil, priority: TaskPriority = .attended) {
        guard !applying else { return }
        guard let scope = requestedScope else {
            pauseStandardSurvey()
            surveyed = nil
            return
        }
        let folders = override ?? projectFolders()
        ticket += 1
        let id = ticket
        task?.cancel()
        runningScope = scope
        if survey != nil, surveyScope?.covers(scope) != true || surveyRoots != folders {
            surveyScope = nil
            survey = nil
        }
        surveyRoots = folders
        surveyed = .now
        checked = surveyed
        phase = "Checking active processes"
        progress = nil
        let bollard = bollard()
        task = Task(priority: priority) {
            let context = await actions.context(bollard, folders)
            guard !Task.isCancelled, id == ticket else { return }
            phase = "Reading file metadata"
            let result = await actions.survey(context, scope) { update in
                guard !Task.isCancelled else { return }
                await self.receive(update, for: id)
            }
            guard !Task.isCancelled, id == ticket else { return }
            surveyScope = scope
            survey = result
            (policy, policyProblem) = TidyPolicy.read(from: policyFile)
            holdNewRules()
            await reloadJournal()
            if id == ticket { phase = nil; progress = nil; runningScope = nil }
            relieveMemory()
        }
    }

    private func receive(_ update: SurveyProgress, for id: Int) {
        guard id == ticket, !Task.isCancelled else { return }
        progress = update
        phase = update.checking
    }

    private func pauseStandardSurvey() {
        guard !applying, phase != nil else { return }
        ticket += 1
        task?.cancel()
        phase = nil
        progress = nil
        runningScope = nil
        surveyed = nil
    }

    func refreshTab() {
        if tab == .overview, cleanupRun?.report != nil { dismissResult() }
        if tab == .overview {
            sampleSpace()
            cleanupRefresh &+= 1
        } else if tab == .coverage {
            measureCoverage()
        } else if tab == .activity {
            sampleSpace()
            Task { await reloadJournal() }
        } else {
            sampleSpace()
            refresh()
        }
    }

    func measureCoverage() {
        guard !measuringCoverage else { return }
        measuringCoverage = true
        let folders = projectFolders()
        let bollard = bollard()
        // Someone opened Coverage or asked for it, and waits for the figures.
        Task(priority: .attended) {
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
            let previous = policy.protected
            policy.protect(URL(filePath: path))
            guard previous != policy.protected else { return }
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

    func stopMoving() {
        guard let currentMove else { return }
        stopping = true
        currentMove.cancel()
    }

    private func recordProgress(_ completed: Int, _ total: Int) {
        moveCount = (completed, total)
    }

    /// Apply exactly these findings, which a person chose. The engine re-checks each one first. With `report`, the
    /// cleanup report opens afterwards. Moves to Trash can be undone with ⌘Z and from the banner.
    @discardableResult
    func apply(
        _ findings: [TidyFinding], report: Bool = true, nuke: NukePlan? = nil, created: Date? = nil
    ) async -> TidyRun? {
        guard !applying, !findings.isEmpty, findings.allSatisfy(\.actionable) else { return nil }
        dismissResult()
        if let nuke { cleanupRun = CleanupRunState(level: nuke.level, count: findings.count) }
        applying = true
        stopCheck()
        let update: MoveProgress = { completed, total in
            await self.recordProgress(completed, total)
        }
        let operation = Task(priority: .attended) {
            let context = await actions.context(bollard(), projectFolders())
            if let nuke {
                return await nuke.apply(
                    Set(findings.map(\.id)), measured: findings, in: context, progress: update)
            } else {
                return await actions.apply(
                    TidyPlan(findings: findings, created: created ?? context.now), context)
            }
        }
        currentMove = operation
        let run = await withTaskCancellationHandler {
            await operation.value
        } onCancel: {
            operation.cancel()
        }
        currentMove = nil
        moveCount = nil
        stopping = false
        forget(run)
        await reloadJournal()
        if nuke != nil {
            let receipt = await makeReport(run)
            cleanupRun?.complete(receipt)
            if run.entries.contains(where: { $0.state == .deleted }) {
                // What was deleted for good goes in the background. Correct the result once it's gone.
                let journal = actions.journal
                Task {
                    let settled = await TidyEngine.settled(run, journal: journal)
                    cleanupRun?.settle(settled)
                    await reloadJournal()
                }
            }
        } else if report {
            await show(run)
        }
        applying = false
        registerUndo(run.entries)
        if cleanupRun != nil {
            surveyed = nil
            sampleSpace()
            return run
        }
        if run.entries.isEmpty, let skip = run.skipped.first {
            notice = "Nothing was changed. \(skip.reason)"
        }
        refresh()
        return run
    }

    /// Tidying, putting back and redoing re-check every item themselves, so a check in progress never blocks them.
    /// It is stopped instead: its figures would date from before the move, and they would land while the move runs.
    /// Each of these starts a fresh check when it ends.
    private func stopCheck() {
        ticket += 1
        task?.cancel()
        phase = nil
        progress = nil
        runningScope = nil
    }

    /// Runs work a person started at `.attended`, whichever task asked: a notification's Undo arrives on the system's
    /// task, not from a button.
    private func attended<T: Sendable>(_ work: @escaping @Sendable () async -> T) async -> T {
        await Task.detached(priority: .attended) { await work() }.value
    }

    /// Deletes what the finished nuke moved to Trash. Undo is gone for these items afterwards.
    func emptyTrash() async {
        guard let run = cleanupRun?.report?.run, cleanupRun?.freed == nil, cleanupRun?.emptying == false else {
            return
        }
        cleanupRun?.emptying = true
        let journal = actions.journal
        let result = await attended { await journal.empty(run: run.id, now: .now) }
        cleanupRun?.emptying = false
        cleanupRun?.freed = result.freed
        cleanupRun?.left = result.left
        if result.left == 0 { banner = nil }
        await reloadJournal()
    }

    func closeResult() {
        guard cleanupRun?.report != nil else { return }
        dismissResult()
        refreshTab()
    }

    private func dismissResult() {
        guard cleanupRun != nil else { return }
        cleanupRun = nil
        banner = nil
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

    /// Opens the cleanup report for `run`.
    func makeReport(_ run: TidyRun) async -> CleanupReport {
        CleanupReport(run: run, failed: await actions.journal.failures(of: run.id))
    }

    func show(_ run: TidyRun) async {
        report = await makeReport(run)
    }

    func undo(_ run: TidyRun) async {
        await restore(run.entries.filter { $0.state == .trashed })
    }

    /// Put entries back. Whatever was put back can be moved to Trash again with Redo.
    func restore(_ entries: [TidyEntry]) async {
        guard !applying, !entries.isEmpty else { return }
        dismissResult()
        applying = true
        stopCheck()
        let before = policy
        let restore = actions.restore
        let failures = await attended { await restore(entries) }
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
        queue = Task(priority: .attended) { [weak self] in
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
        stopCheck()
        let (context, redo, entries) = (actions.context, actions.redo, token.entries)
        let (bollard, folders) = (bollard(), projectFolders())
        let run = await attended { await redo(entries, await context(bollard, folders)) }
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
        guard cleanupRun == nil else { return }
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

    /// Waits for queued Undo and Redo and the resulting survey to finish.
    func settled() async { await queue?.value; await task?.value }

    func reloadJournal() async {
        let journal = actions.journal
        let latest = await journal.runs().sorted { $0.started > $1.started }
        guard !Task.isCancelled else { return }
        runs = latest
        if let open = report, let run = runs.first(where: { $0.id == open.id }) {
            report = CleanupReport(run: run, failed: open.failed)
        }
        await pruneRedo()
        guard !Task.isCancelled else { return }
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
        content.title = "Cleanup estimate · \(Readout.size(news.bytes))"
        content.body =
            "\(news.items) \(news.items == 1 ? "item" : "items") processed. Open Activity for details and Undo."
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
