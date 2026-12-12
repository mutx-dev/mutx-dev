import Foundation
import MUTXCore
import Observation
import UserNotifications

extension TidyPolicy {
    /// Re-reads the saved policy, applies `change` and saves it while holding `policy.lock`, so edits from the app,
    /// the CLI and MCP never overwrite each other. A file that exists but can't be decoded is left alone: saving
    /// defaults over it would drop its protections.
    @discardableResult
    static func update(at file: URL = TidyPolicy.file, _ change: (inout TidyPolicy) -> Void) throws
        -> TidyPolicy
    {
        let folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(
            folder.appending(path: "policy.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var policy = TidyPolicy()
        do {
            policy = try JSONDecoder().decode(TidyPolicy.self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
        } catch is DecodingError {
            throw Failure("\(file.path) isn’t valid JSON. Fix or remove it, then try again.")
        }
        let before = policy
        change(&policy)
        if policy != before { try policy.save(to: file) }
        return policy
    }
}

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
        automatic = self.rules.filter { $0.mode == .automatic }.reduce(0) { $0 &+ $1.bytes }
        review = self.rules.filter { $0.mode == .review }.reduce(0) { $0 &+ $1.bytes }
    }

    /// Rules that would run unattended by default but the person has never seen as automatic. Pinned to review
    /// until they choose, so a rule added in an update never runs on its own unannounced.
    static func unannounced(_ rules: [any TidyRule], policy: TidyPolicy, known: Set<String>) -> [any TidyRule] {
        rules.filter {
            policy.modes[$0.id] == nil && policy.mode(for: $0) == .automatic && !known.contains($0.id)
        }
    }

    /// What unattended runs finished after `date` reclaimed, for one notification. Nil when nothing new.
    static func announcement(_ runs: [TidyRun], after date: Date) -> (bytes: Int64, items: Int, latest: Date)? {
        let fresh = runs.filter { run in
            run.trigger != .manual && run.finished.map { $0 > date } == true
        }
        guard let latest = fresh.compactMap(\.finished).max() else { return nil }
        return (
            fresh.reduce(0) { $0 &+ reclaimed($1) }, fresh.reduce(0) { $0 + $1.entries.count }, latest
        )
    }

    var total: Int64 { automatic &+ review }
    var findings: [TidyFinding] { rules.flatMap(\.findings) }
    var automaticFindings: [TidyFinding] { rules.filter { $0.mode == .automatic }.flatMap(\.findings) }

    func group(_ group: TidyGroup) -> [RuleStatus] { rules.filter { $0.rule.group == group } }

    /// Bytes still reclaimed by each run: restored entries no longer count.
    static func reclaimed(_ run: TidyRun) -> Int64 {
        run.entries.filter { $0.state != .restored }.reduce(0) { $0 &+ $1.bytes }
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

/// Owns everything the Tidy section shows. Surveys run off the main actor; unattended applying is the
/// LaunchAgent's job, so the app only acts when a person asks.
@Observable @MainActor
final class TidyModel {
    private(set) var policy: TidyPolicy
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
    var notice: String?
    var tab = TidyTab.overview

    @ObservationIgnored var projectFolders: @MainActor () -> [URL] = { [] }
    @ObservationIgnored var bollard: @MainActor () -> Bool = { false }
    @ObservationIgnored var minutes: @MainActor () -> Int = { 30 }
    @ObservationIgnored var alerts: @MainActor () -> Bool = { false }
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let policyFile: URL
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var watcher: (any DispatchSourceFileSystemObject)?
    @ObservationIgnored private var ticket = 0

    init(defaults: UserDefaults = .standard, policyFile: URL = TidyPolicy.file) {
        self.defaults = defaults
        self.policyFile = policyFile
        policy = TidyPolicy.load(from: policyFile)
        space =
            defaults.data(forKey: "tidy.space").flatMap {
                try? JSONDecoder().decode([SpaceSample].self, from: $0)
            }
            ?? []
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
        timer = Task(priority: .background) { [weak self] in
            var elapsed = 0
            var first = true
            while !Task.isCancelled {
                guard let self else { return }
                self.watchPolicy()
                self.sampleSpace()
                let minutes = self.minutes()
                if elapsed == 0 && (first || minutes > 0) && !self.busy { self.refresh() }
                first = false
                let interval = max(5, minutes) * 60
                do { try await Task.sleep(for: .seconds(60), tolerance: .seconds(10)) } catch { return }
                elapsed = (elapsed + 60) % interval
            }
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        watcher?.cancel()
        watcher = nil
        task?.cancel()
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
        phase = "Checking rules"
        let folders = override ?? projectFolders()
        let bollard = bollard()
        task = Task(priority: .utility) {
            let context = await TidyEngine.context(bollard: bollard, projectFolders: folders)
            let result = await TidyEngine.survey(context)
            guard !Task.isCancelled, id == ticket else { return }
            survey = result
            policy = context.policy
            holdNewRules()
            await reloadJournal()
            if id == ticket { phase = nil }
        }
    }

    func measureCoverage() {
        guard !measuringCoverage else { return }
        measuringCoverage = true
        let folders = projectFolders()
        let bollard = bollard()
        Task(priority: .utility) {
            defer { measuringCoverage = false }
            let context = await TidyEngine.context(bollard: bollard, projectFolders: folders)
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
        capacity = values?.volumeTotalCapacity.map(Int64.init)
        guard let available = values?.volumeAvailableCapacity else { return }
        free = Int64(available)
        space = SpaceSample.record(SpaceSample(date: .now, free: Int64(available)), in: space)
        defaults.set(try? JSONEncoder().encode(space), forKey: "tidy.space")
    }

    // MARK: Policy

    /// Applies `change` to the policy on disk, never to the copy in memory, so edits made by the CLI or MCP since
    /// the last read survive. Returns true when the change is on disk.
    @discardableResult
    func update(_ change: (inout TidyPolicy) -> Void) -> Bool {
        do {
            let next = try TidyPolicy.update(at: policyFile, change)
            guard next != policy else { return true }
            policy = next
            refresh()
            return true
        } catch {
            notice = "Couldn’t save tidy settings. \(error.localizedDescription)"
            return false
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
        let next = TidyPolicy.load(from: policyFile)
        guard next != policy else { return }
        policy = next
        if !busy { refresh() }
    }

    /// Rule ids the person has seen as automatic, in onboarding, the rule list or the master switch.
    private var known: Set<String> { Set(defaults.stringArray(forKey: "tidy.consented") ?? []) }

    func acknowledge(_ rules: [any TidyRule]) {
        let ids = known.union(rules.map(\.id))
        defaults.set(ids.sorted(), forKey: "tidy.consented")
    }

    private func holdNewRules() {
        guard defaults.bool(forKey: "tidy.onboarded") else { return }
        let new = TidyOverview.unannounced(TidyEngine.rules, policy: policy, known: known)
        guard !new.isEmpty else { return }
        // The survey that called this already reflects the new modes, so there is nothing to re-check.
        do {
            policy = try TidyPolicy.update(at: policyFile) { policy in
                for rule in new { policy.modes[rule.id] = .review }
            }
        } catch {
            notice = "Couldn’t save tidy settings. \(error.localizedDescription)"
            return
        }
        acknowledge(new)
        let names = new.map(\.title).formatted(.list(type: .and))
        notice = "New: \(names). \(new.count == 1 ? "It suggests" : "They suggest") until you set Automatic."
    }

    func setMode(_ mode: TidyMode, for rule: any TidyRule) {
        if mode == .automatic { acknowledge([rule]) }
        update { $0.modes[rule.id] = mode == rule.defaultMode ? nil : mode }
    }

    func setHours(_ hours: Int, for rule: any TidyRule) {
        update { $0.hours[rule.id] = hours == rule.defaultHours ? nil : hours }
    }

    func protect(_ path: String) {
        update { policy in
            guard !policy.protects(URL(filePath: path)) else { return }
            policy.protected.append(path)
        }
        notice = "MUTX will leave \((path as NSString).abbreviatingWithTildeInPath) alone."
    }

    func unprotect(_ path: String) {
        update { $0.protected.removeAll { $0 == path } }
    }

    // MARK: Acting

    /// Apply exactly these findings, which a person chose. The engine re-checks each one first.
    func apply(_ findings: [TidyFinding]) async {
        guard !applying, !findings.isEmpty else { return }
        applying = true
        ticket += 1
        task?.cancel()
        phase = nil
        let folders = projectFolders()
        let bollard = bollard()
        let context = await TidyEngine.context(bollard: bollard, projectFolders: folders)
        let run = await TidyEngine.apply(
            TidyPlan(findings: findings, created: context.now), trigger: .manual, context: context)
        applying = false
        let done = run.entries.count
        var text =
            done == 0
            ? "Nothing was changed."
            : "Reclaimed \(Readout.size(run.bytes)) from \(done) \(done == 1 ? "item" : "items")."
        if let skip = run.skipped.first {
            text += " \(run.skipped.count) skipped: \(skip.reason)"
        }
        notice = text
        refresh()
    }

    /// "Tidy now": apply every automatic finding from the latest survey.
    func tidyNow() async {
        await apply(overview.automaticFindings)
    }

    func undo(_ run: TidyRun) async {
        await restore(run.entries.filter { $0.state == .trashed })
    }

    func restore(_ entries: [TidyEntry]) async {
        guard !applying, !entries.isEmpty else { return }
        applying = true
        var failed = [String]()
        for entry in entries {
            do { try await TidyJournal.shared.restore(entry) } catch {
                failed.append(error.localizedDescription)
            }
        }
        applying = false
        notice =
            failed.isEmpty
            ? "Put back \(entries.count) \(entries.count == 1 ? "item" : "items")."
            : "\(failed.count) couldn’t be put back. \(failed[0])"
        await reloadJournal()
        refresh()
    }

    private func reloadJournal() async {
        let journal = TidyJournal.shared
        runs = await journal.runs().sorted { $0.started > $1.started }
        reclaimedWeek = await journal.reclaimed(since: .now.addingTimeInterval(-7 * 86_400))
        await announce()
    }

    /// One notification for unattended runs that finished since the last one, so a scheduled tidy isn't silent.
    private func announce() async {
        guard let seen = defaults.object(forKey: "tidy.announced") as? Date else {
            defaults.set(Date.now, forKey: "tidy.announced")
            return
        }
        guard let news = TidyOverview.announcement(runs, after: seen) else { return }
        defaults.set(news.latest, forKey: "tidy.announced")
        guard news.bytes > 0, alerts() else { return }
        let content = UNMutableNotificationContent()
        content.title = "MUTX reclaimed \(Readout.size(news.bytes))"
        content.body =
            "Scheduled tidying moved \(news.items) \(news.items == 1 ? "item" : "items"). Open Activity to put anything back."
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "tidy-reclaimed", content: content, trigger: nil))
    }
}
