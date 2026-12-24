import Darwin
import Foundation
import MUTXCore

/// Everything headless runs depend on, so tests can substitute disposable stand-ins for the machine.
struct HeadlessEnvironment: Sendable {
    var support: URL
    var policyFile: URL
    var now: @Sendable () -> Date
    var rules: @Sendable () -> [any TidyRule]
    var context: @Sendable () async -> TidyContext
    var survey: @Sendable (TidyContext, [any TidyRule]) async -> TidySurvey
    /// Rewrites `status.json` from an unfiltered survey.
    var publish: @Sendable (TidySurvey, TidyContext) async -> Void
    /// The engine's `status.json`, if any.
    var status: @Sendable () -> TidyStatus?
    var apply: @Sendable (TidyPlan, TidyTrigger, TidyContext) async -> TidyRun
    var tidy: @Sendable (TidyTrigger, TidyContext) async -> (TidySurvey, TidyRun)
    var runs: @Sendable () async -> [TidyRun]
    /// Entry ids whose identity and original location still check out in ordinary Trash.
    var undoable: @Sendable ([TidyEntry]) async -> Set<String> = { _ in [] }
    /// Puts entries back under the tidy lock. Returns why each failure happened, by entry id.
    var restore: @Sendable ([TidyEntry]) async -> [String: String]
    /// Records that a person approved exactly this plan, so the engine applies its review findings once.
    var approve: @Sendable (TidyPlan) throws -> Void
    var reclaimed: @Sendable (Date) async -> Int64
    var free: @Sendable () -> Int64?
    var schedule: @Sendable () -> String
    /// True when a person is at a terminal, so the command line may ask them to approve review findings.
    var attended: @Sendable () -> Bool
    /// Shows what needs approval and returns whether the person approved it.
    var confirm: @Sendable (String) -> Bool
    /// Measures what the rules' territories explain. Reads metadata only.
    var coverage: @Sendable (TidyContext, [any TidyRule]) async throws -> CoverageReport = {
        try await CoverageReport.measure($0, rules: $1)
    }
    /// The last full survey, saved by the engine, for `--plan --cached`.
    var saved: @Sendable () -> TidySurvey? = { TidySurvey.saved() }
    /// `findings` with what each frees attached, for plans. Reads metadata only.
    var freeable: @Sendable ([TidyFinding]) async -> [TidyFinding] = { await TidyEngine.freeable($0) }
    /// Local usage totals, or nil while usage reading is off.
    var usage: @Sendable () async throws -> HeadlessUsage? = { try await HeadlessEnvironment.readUsage() }
    /// A context with the resident indexer's process census, for commands that only read. Nil without one.
    var warmContext: @Sendable () async -> TidyContext? = { nil }
    /// Coverage from the resident indexer's warm index and territories. Nil without one.
    var residentCoverage: @Sendable () async -> CoverageReport? = { nil }
    /// The resident indexer's shared snapshot. Nil without one.
    var sharedIndex: @Sendable () -> SharedIndex? = { nil }
    /// Where the disk index and the shared snapshot live.
    var indexFolder: URL = DiskIndex.directory(default: TidyJournal.directory)
    /// The disk index's survey scope: home and the temporary folders. Indexing needs no process census, which
    /// takes a third of a second with many agents running.
    var indexScope: @Sendable () -> DiskIndexScope = {
        let home = URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory)
        return DiskIndexScope(
            home: home, temporary: StorageLocation.physical(FileManager.default.temporaryDirectory),
            shared: URL(filePath: "/private/tmp"), fullDiskAccess: CoverageReport.hasFullDiskAccess(home: home))
    }

    /// Whether Bollard is on and which folders the person chose. The CLI and both LaunchAgents share the app's
    /// defaults domain, so they see the same folders.
    static func settings(defaults: UserDefaults = .standard) -> (bollard: Bool, folders: [URL]) {
        let options = defaults.data(forKey: "monitor.options").flatMap {
            try? JSONDecoder().decode(MonitorOptions.self, from: $0)
        }
        return (options?.bollard ?? false, Discovery.savedFolders(in: defaults))
    }

    /// The context `TidyEngine.context` builds, around a census taken elsewhere.
    static func context(liveness: Liveness) -> TidyContext {
        var context = TidyContext(
            home: URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory),
            temporary: StorageLocation.physical(FileManager.default.temporaryDirectory), now: .now,
            liveness: liveness, policy: TidyPolicy.load(), projectFolders: settings().folders)
        context.caches = TidyJournal.directory
        return context
    }

    static var live: Self {
        let folder = DiskIndex.directory(default: TidyJournal.directory)
        var environment = Self(
            support: TidyJournal.directory, policyFile: TidyPolicy.file, now: { Date() },
            rules: { TidyEngine.rules },
            context: {
                let settings = settings()
                return await TidyEngine.context(bollard: settings.bollard, projectFolders: settings.folders)
            },
            survey: { await TidyEngine.survey($0, rules: $1) },
            publish: { await TidyEngine.publish($0, context: $1) },
            status: { TidyStatus.read() },
            // Reports wait for what was deleted for good, so they never count space that didn't come back.
            apply: { await TidyEngine.settled(await TidyEngine.apply($0, trigger: $1, context: $2)) },
            tidy: {
                let (survey, run) = await TidyEngine.tidy(trigger: $0, context: $1)
                return (survey, await TidyEngine.settled(run))
            },
            runs: { await TidyJournal.shared.runs(limit: .max) },
            undoable: { await TidyJournal.shared.undoable($0) },
            restore: { await TidyEngine.restore($0) },
            approve: { try TidyEngine.approve($0, for: 600) },
            reclaimed: { await TidyJournal.shared.reclaimed(since: $0) },
            free: {
                let home = URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory)
                return (try? home.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?
                    .volumeAvailableCapacity.map(Int64.init)
            },
            schedule: { TidySchedule.describe(TidySchedule.status) },
            attended: { Attendance.attended() }, confirm: { Attendance.confirm($0) })
        environment.indexFolder = folder
        environment.sharedIndex = { SharedIndex.open(in: folder) }
        environment.warmContext = {
            guard ResidentClient.running(in: folder), let liveness = await ResidentClient.census() else {
                return nil
            }
            return context(liveness: liveness)
        }
        environment.residentCoverage = {
            ResidentClient.running(in: folder) ? await ResidentClient.coverage() : nil
        }
        return environment
    }
}

/// The outcome of one headless operation, rendered for people, scripts and MCP alike.
struct HeadlessReport {
    static let done: Int32 = 0
    static let error: Int32 = 1
    static let refused: Int32 = 2
    static let nothing: Int32 = 3

    var code: Int32
    /// JSON-compatible object with stable keys; optional values are `NSNull`.
    var object: Any
    var text: String

    static func failure(_ message: String, code: Int32 = error) -> Self {
        Self(code: code, object: ["error": message], text: message)
    }

    var json: String {
        let data =
            (try? JSONSerialization.data(
                withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]))
            ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

/// The operations behind every CLI command and MCP tool. Rules find, the engine acts; this only selects and reports.
struct Tidier: Sendable {
    let environment: HeadlessEnvironment

    // MARK: Reading

    func status(fresh: Bool) async -> HeadlessReport {
        let now = environment.now()
        var notes: [String] = []
        if fresh {
            let context = await readingContext()
            let survey = await environment.survey(context, active(context.policy))
            await environment.publish(survey, context)
            if !survey.liveness.complete { notes.append(Self.censusNote) }
        }
        let pending = environment.status()?.pending
        let policy = TidyPolicy.load(from: environment.policyFile)
        let last = await environment.runs().max { $0.started < $1.started }
        let today = await environment.reclaimed(Calendar.current.startOfDay(for: now))
        let free = environment.free()
        let schedule = environment.schedule()
        let demoted = policy.demotions.count
        let indexer = environment.sharedIndex()?.stats
        let object: [String: Any] = [
            "indexer": indexer.map(Self.describe) ?? NSNull(),
            "free": free.map { $0 as Any } ?? NSNull(),
            "demotedScopes": demoted,
            "reclaimedToday": today,
            "automatic": policy.automatic,
            "schedule": schedule,
            "lastRun": last.map(Self.describe) ?? NSNull(),
            "pending": pending.flatMap { pending -> Any? in
                guard let surveyed = pending.surveyed else { return nil }
                return [
                    "updated": Self.stamp(surveyed), "automatic": pending.automaticBytes,
                    "review": pending.reviewBytes, "findings": pending.items,
                    "census": pending.census ?? true,
                ]
            } ?? NSNull(),
        ]
        var lines = [
            "Free\t\(free.map(Self.size) ?? "unknown")",
            "Reclaimed today\t\(Self.size(today))",
            "Automatic tidying\t\(policy.automatic ? "on" : "off") · schedule \(schedule)",
        ]
        if let last {
            lines.append(
                "Last run\t\(Self.stamp(last.started)) · \(last.trigger.rawValue) · \(last.entries.count) items · "
                    + "\(Self.size(last.bytes))"
                    + (last.skipped.isEmpty ? "" : " · \(last.skipped.count) skipped"))
            if let space = Self.space(last) { lines.append("Space\t" + space) }
        } else {
            lines.append("Last run\tnone")
        }
        if let pending, let surveyed = pending.surveyed {
            lines.append(
                "Pending\t\(Self.size(pending.automaticBytes)) automatic · \(Self.size(pending.reviewBytes)) to review · "
                    + "as of \(Self.stamp(surveyed))")
        } else {
            lines.append("Pending\tunknown, run mutx --status --fresh")
        }
        if let indexer {
            lines.append(
                "Disk index\tlive · \(indexer.directories.formatted()) folders · generation \(indexer.generation)"
                    + (indexer.uncertain ? " · walking again after lost events" : ""))
        }
        if demoted > 0 {
            lines.append(
                "Asks first\t\(demoted) \(demoted == 1 ? "place" : "places") where you corrected a rule · "
                    + "see mutx --explain <path>")
        }
        return HeadlessReport(
            code: HeadlessReport.done, object: object, text: (lines + notes).joined(separator: "\n"))
    }

    func rules() -> HeadlessReport {
        let policy = TidyPolicy.load(from: environment.policyFile)
        let rows = environment.rules().map { rule -> [String: Any] in
            [
                "id": rule.id, "title": rule.title, "summary": rule.summary, "group": rule.group.rawValue,
                "safety": rule.safety.rawValue, "mode": policy.mode(for: rule).rawValue,
                "hours": policy.hours[rule.id] ?? rule.defaultHours,
            ]
        }
        let text = environment.rules().map { rule in
            [
                rule.id, rule.title, rule.safety.rawValue, policy.mode(for: rule).rawValue,
                "\(policy.hours[rule.id] ?? rule.defaultHours) h",
            ].joined(separator: "\t")
        }
        return HeadlessReport(
            code: rows.isEmpty ? HeadlessReport.nothing : HeadlessReport.done, object: rows,
            text: text.isEmpty ? "No rules." : text.joined(separator: "\n"))
    }

    /// The gates run on the path as given, as the engine would see it; rules and findings use the physical
    /// path they are recorded under, reported separately when a symbolic link leads there.
    func explain(_ argument: String) async -> HeadlessReport {
        guard let given = Self.absolute(argument), let path = Self.physical(argument) else {
            return .failure("Give an absolute or relative path.")
        }
        let url = URL(filePath: given)
        let context = await readingContext()
        let rules = environment.rules().filter { rule in
            rule.territory(in: context).contains { Self.within(path, StorageLocation.physical($0).path) }
        }
        let survey = await environment.survey(context, rules)
        let findings = survey.findings.filter { finding in
            finding.path.map { Self.within($0, path) || Self.within(path, $0) } ?? false
        }
        let holder = context.liveness.holder(of: url)
        let blocker = context.blocker(for: url)
        let corrections = context.policy.corrections(near: path)
        let demotions = context.policy.demotions.filter { Self.within(path, $0.scope) }
        let object: [String: Any] = [
            "path": given,
            "physical": path,
            "protected": context.policy.protects(url) || context.policy.protects(URL(filePath: path)),
            "blocker": blocker ?? NSNull(),
            "holder": holder.map { ["pid": $0.pid, "name": $0.name, "path": $0.path] as Any } ?? NSNull(),
            "rules": rules.map(\.id),
            "findings": findings.map { describe($0, context.policy) },
            "corrections": corrections.map { rule, correction in
                [
                    "rule": rule, "kind": correction.kind.rawValue, "path": correction.path,
                    "scope": correction.scope, "date": Self.stamp(correction.date),
                ]
            },
            "demoted": demotions.map { ["rule": $0.rule, "scope": $0.scope, "corrections": $0.corrections] },
        ]
        var lines = [given]
        if path != given { lines.append("Resolves to \(path)") }
        lines.append(rules.isEmpty ? "No rule covers it." : "Rules: " + rules.map(\.id).joined(separator: ", "))
        lines.append(blocker.map { "Untouchable: \($0)" } ?? "Nothing protects or holds it.")
        lines += findings.map { finding in
            "\(finding.rule)\t\(Self.size(finding.bytes))\t\(finding.path ?? "")\t\(finding.detail)"
                + (context.policy.held(finding).map { "\tAsks first: \($0)" } ?? "")
        }
        if findings.isEmpty { lines.append("No finding.") }
        lines += corrections.map { rule, correction in
            "\(rule)\tYou \(correction.kind.rawValue) \(correction.path) on "
                + correction.date.formatted(date: .abbreviated, time: .omitted)
        }
        lines += demotions.map { "\($0.rule)\tAsks first in \(TidyPolicy.place($0.scope)): \($0.reason)" }
        return HeadlessReport(code: HeadlessReport.done, object: object, text: lines.joined(separator: "\n"))
    }

    func worktrees() async -> HeadlessReport {
        let context = await readingContext()
        let rules = active(context.policy).filter { $0.group == .worktrees }
        let survey = await environment.survey(context, rules)
        // A cancelled survey may return no outcomes at all. Never report that as a completed empty scan.
        let completed = Set(survey.outcomes.map(\.rule))
        let missing = rules.filter { !completed.contains($0.id) }.map {
            TidySurvey.Outcome(rule: $0.id, findings: [], problem: "Inspection didn’t finish.", seconds: 0)
        }
        let result = TidySurvey(
            date: survey.date, outcomes: survey.outcomes + missing, liveness: survey.liveness)
        return listing(result, policy: context.policy, empty: "No worktree findings.", worktrees: true)
    }

    /// Brings the disk index up to date, walking from scratch if it must, and reports its size, age and how long
    /// loading, replaying and saving took. With `verify`, also walks the disk from scratch right after and lists the
    /// folders whose numbers differ, which only changes made in between should explain. Reads metadata only.
    /// `scope` indexes one folder under its own file instead of the whole volume, for timing against other tools.
    func index(verify: Bool = false, bench: Bool = false, scope root: String? = nil, homeOnly: Bool = false)
        async -> HeadlessReport
    {
        if bench { return await benchmark() }
        if !verify, root == nil, !homeOnly, let shared = environment.sharedIndex() { return resident(shared) }
        let folder = environment.indexFolder
        let home = environment.indexScope()
        let access = home.fullDiskAccess
        let scope =
            root.map {
                DiskIndexScope(root: URL(filePath: $0, directoryHint: .isDirectory), fullDiskAccess: access)
            } ?? (homeOnly ? DiskIndexScope.storage(fullDiskAccess: access) : home)
        let opened: (DiskIndex, DiskIndexStatus)
        do {
            guard let result = try await DiskIndex.open(scope, in: folder) else {
                return .failure("The disk index couldn’t be opened.")
            }
            opened = result
        } catch {
            return .failure("Couldn’t open the disk index. \(error.localizedDescription)")
        }
        let (index, status) = opened
        let milliseconds = { (seconds: Double) in (seconds * 1000).rounded() }
        let bytes = index.bytes
        var differences = [DiskIndex.Difference]()
        var fresh: Int64?
        if verify, let cold = try? await DiskIndex.open(scope, in: nil)?.0 {
            differences = index.differences(from: cold)
            fresh = cold.bytes
        }
        var object: [String: Any] = [
            "file": DiskIndex.directory(default: folder).appending(path: DiskIndex.fileName(for: scope)).path,
            "fileBytes": status.fileBytes,
            "directories": status.directories, "hardLinks": status.links, "bytes": bytes,
            "created": Self.stamp(status.created),
            "ageSeconds": Int(environment.now().timeIntervalSince(status.created)),
            "eventID": status.cursor, "volume": index.volume, "fullDiskAccess": access,
            "rebuilt": status.rebuilt ?? NSNull(), "reread": status.applied.reread,
            "rescanned": status.applied.rescanned, "walked": status.applied.walked,
            "loadMilliseconds": milliseconds(status.loadSeconds),
            "historyMilliseconds": milliseconds(status.historySeconds),
            "replayMilliseconds": milliseconds(status.replaySeconds),
            "buildMilliseconds": milliseconds(status.buildSeconds),
            "saveMilliseconds": milliseconds(status.saveSeconds),
        ]
        var lines = [
            "Directories\t\(status.directories.formatted()) · \(Self.size(bytes)) · \(status.links.formatted()) hard links",
            "File\t\(Self.size(status.fileBytes)) · built \(Self.stamp(status.created)) · event \(status.cursor)",
        ]
        if let rebuilt = status.rebuilt {
            lines.append("Walked from scratch in \(Int(milliseconds(status.buildSeconds))) ms: \(rebuilt).")
        } else {
            lines.append(
                "Loaded in \(Int(milliseconds(status.loadSeconds))) ms, read history in "
                    + "\(Int(milliseconds(status.historySeconds))) ms, applied it in "
                    + "\(Int(milliseconds(status.replaySeconds))) ms: \(status.applied.reread) folders read again, "
                    + "\(status.applied.rescanned) rescanned, \(status.applied.walked) new")
        }
        lines.append("Saved in \(Int(milliseconds(status.saveSeconds))) ms")
        if !access { lines.append("Without Full Disk Access some folders are skipped.") }
        if let fresh {
            let shown = differences.prefix(50)
            object["verify"] = [
                "walkedBytes": fresh, "differingFolders": differences.count,
                "differences": shown.map { difference -> [String: Any] in
                    [
                        "path": difference.path, "bytes": difference.bytes ?? NSNull(),
                        "walkedBytes": difference.otherBytes ?? NSNull(), "files": difference.files ?? NSNull(),
                        "walkedFiles": difference.otherFiles ?? NSNull(),
                    ]
                },
            ]
            lines.append(
                "A fresh walk measured \(Self.size(fresh)); \(differences.count) folders differ "
                    + "(\(Self.size(bytes - fresh)) in all)")
            lines += shown.map {
                "  \($0.bytes.map { Self.size($0) } ?? "absent") → \($0.otherBytes.map { Self.size($0) } ?? "absent")\t\($0.path)"
            }
        }
        return HeadlessReport(code: HeadlessReport.done, object: object, text: lines.joined(separator: "\n"))
    }

    /// Measures the data volume: what rules explain, known project work, the person's files, apps and system data and
    /// the largest areas nothing accounts for, then how it all adds up to what macOS reports as used. Changes
    /// nothing on disk.
    func coverage() async -> HeadlessReport {
        let report: CoverageReport
        if let warm = await environment.residentCoverage() {
            report = warm
        } else {
            let context = await readingContext()
            do {
                report = try await environment.coverage(context, environment.rules())
            } catch {
                return .failure("Couldn’t measure coverage. \(error.localizedDescription)")
            }
        }
        let describe = { (area: CoverageReport.Area) -> [String: Any] in
            [
                "path": area.path, "bytes": area.bytes, "explained": area.explained, "project": area.project,
                "personal": area.personal, "system": area.system, "unexplained": area.unexplained,
                "rules": area.rules,
            ]
        }
        var object: [String: Any] = [
            "date": Self.stamp(report.date), "used": report.used, "free": report.free,
            "measured": report.measured, "explained": report.explained, "ratio": report.ratio,
            "project": report.project, "projectRatio": report.projectRatio, "personal": report.personal,
            "personalRatio": report.personalRatio, "system": report.system, "systemRatio": report.systemRatio,
            "unexplainedBytes": report.unexplainedBytes, "coverage": report.coverage,
            "fullDiskAccess": report.fullDiskAccess, "complete": report.complete,
            "areas": report.areas.map(describe), "unexplained": report.unexplained.map(describe),
            "unreadable": report.unreadable, "unreadableOmitted": report.unreadableOmitted,
            "systemProtected": report.systemProtected, "rootOnly": report.rootOnly,
            "sharedLinks": report.sharedLinks,
            "privileged": report.privileged.map { areas -> Any in
                areas.map {
                    [
                        "area": $0.area, "title": $0.title, "path": $0.path, "bytes": $0.bytes,
                        "complete": $0.complete,
                    ] as [String: Any]
                }
            } ?? NSNull(),
            "privilegedBytes": report.privilegedBytes.map { $0 as Any } ?? NSNull(),
        ]
        let percent = { (ratio: Double) in "\(Int((ratio * 1000).rounded()) / 10)%" }
        var lines = [
            "Coverage\t\(percent(report.coverage)) of \(Self.size(report.measured)) measured",
            "  Explained by rules\t\(percent(report.ratio)) · \(Self.size(report.explained))",
            "  Known project work\t\(percent(report.projectRatio)) · \(Self.size(report.project))",
            "  Your files\t\(percent(report.personalRatio)) · \(Self.size(report.personal))",
            "  Apps and system data\t\(percent(report.systemRatio)) · \(Self.size(report.system))",
            "  Unexplained\t\(percent(1 - report.coverage)) · \(Self.size(report.unexplainedBytes))",
            "Volume\t\(Self.size(report.used)) used, \(Self.size(report.free)) free",
        ]
        if let reconciliation = report.reconciliation {
            object["reconciliation"] = Self.describe(reconciliation)
            lines.append(
                "How \(Self.size(reconciliation.used)) used adds up (container \(reconciliation.container))")
            lines += reconciliation.lines.map { line in
                "  \(Self.size(line.bytes))\t\(line.title)\(line.source == .measured ? "" : " (\(line.source.label))")"
            }
            lines.append(
                "  \(Self.size(reconciliation.total))\tTotal, "
                    + (reconciliation.balanced
                        ? "within \(Self.size(reconciliation.tolerance)) of what macOS reports"
                        : "\(Self.size(abs(reconciliation.difference))) off what macOS reports, more than the "
                            + "\(Self.size(reconciliation.tolerance)) the disk changed while measuring"))
            if let purgeable = reconciliation.purgeable, purgeable > 0 {
                lines.append(
                    "  macOS can purge \(Self.size(purgeable)) of this on demand; it is already counted above.")
            }
            if report.sharedLinks > 0 {
                lines.append(
                    "  \(Self.size(report.sharedLinks)) more is reached through other hard links, counted once."
                )
            }
            if !reconciliation.others.isEmpty {
                lines.append(
                    "  Not in this total: "
                        + reconciliation.others.map { "\($0.name) \(Self.size($0.used))" }.joined(
                            separator: ", ")
                        + ". Their images are files on the data volume, counted there.")
            }
        } else {
            object["reconciliation"] = NSNull()
            lines.append("macOS’s volume figures couldn’t be read, so the totals aren’t reconciled.")
        }
        if !report.fullDiskAccess { lines.append("Without Full Disk Access some folders were skipped.") }
        if !report.complete { lines.append("Some folders were too deep to measure.") }
        lines.append("Largest unexplained areas")
        lines += report.unexplained.map { "  \(Self.size($0.unexplained))\t\($0.path)" }
        if !report.unreadable.isEmpty {
            lines.append("Unreadable")
            lines += report.unreadable.map { "  " + $0 }
            if report.unreadableOmitted > 0 { lines.append("  and \(report.unreadableOmitted) more") }
        }
        return HeadlessReport(code: HeadlessReport.done, object: object, text: lines.joined(separator: "\n"))
    }

    static func describe(_ reconciliation: Reconciliation) -> [String: Any] {
        [
            "used": reconciliation.used, "total": reconciliation.total, "difference": reconciliation.difference,
            "tolerance": reconciliation.tolerance, "balanced": reconciliation.balanced,
            "drift": reconciliation.drift, "container": reconciliation.container,
            "dataVolume": reconciliation.dataVolume,
            "purgeable": reconciliation.purgeable.map { $0 as Any } ?? NSNull(),
            "snapshots": reconciliation.snapshots,
            "lines": reconciliation.lines.map {
                [
                    "id": $0.id, "title": $0.title, "bytes": $0.bytes, "source": $0.source.rawValue,
                    "detail": $0.detail,
                ]
            },
            "others": reconciliation.others.map {
                ["name": $0.name, "device": $0.device, "roles": $0.roles, "bytes": $0.used] as [String: Any]
            },
        ]
    }

    // MARK: Planning and acting

    /// With `cached`, plans from the last full survey without surveying. The plan counts as made when that survey
    /// ran, so an old one has already expired, and applying re-checks every item as always.
    func plan(rules ids: [String], scope: String?, creator: SavedPlan.Creator, cached: Bool = false) async
        -> HeadlessReport
    {
        let all = environment.rules()
        if let unknown = ids.first(where: { id in !all.contains { $0.id == id } }) {
            return .failure("There’s no rule \(unknown). See mutx --rules.")
        }
        var bound: String?
        if let scope {
            guard let path = Self.physical(scope) else { return .failure("The scope must be a path.") }
            bound = path
        }
        let survey: TidySurvey
        let policy: TidyPolicy
        let created: Date
        if cached {
            guard let saved = environment.saved() else {
                return .failure("MUTX hasn’t saved a survey yet. Run mutx --plan without --cached.")
            }
            policy = TidyPolicy.load(from: environment.policyFile)
            let wanted = Set(active(policy).filter { ids.isEmpty || ids.contains($0.id) }.map(\.id))
            survey = TidySurvey(
                date: saved.date, outcomes: saved.outcomes.filter { wanted.contains($0.rule) },
                liveness: saved.liveness)
            created = saved.date
        } else {
            let context = await readingContext()
            let rules = overlapping(
                active(context.policy).filter { ids.isEmpty || ids.contains($0.id) }, bound, context)
            survey = await environment.survey(context, rules)
            policy = context.policy
            if ids.isEmpty && bound == nil { await environment.publish(survey, context) }
            created = environment.now()
        }
        var findings = survey.candidates.filter { Self.inside($0, bound) }
        // What each item frees, apart from its apparent size. A cached plan stays instant and shows apparent sizes.
        if !cached { findings = await environment.freeable(findings) }
        let plan = TidyPlan(findings: findings, created: created)
        var report = listing(survey, policy: policy, empty: "Nothing to tidy.", only: plan.findings)
        // One shape whether or not there is a plan, so scripts can always read `.plan`.
        report.object = [
            "plan": findings.isEmpty ? NSNull() : plan.id,
            "created": findings.isEmpty ? NSNull() : Self.stamp(plan.created),
            "expires": findings.isEmpty
                ? NSNull() : Self.stamp(plan.created.addingTimeInterval(PlanStore.lifetime)),
            "creator": creator.rawValue, "bytes": plan.findings.reduce(Int64(0)) { $0 &+ $1.bytes },
            "freeable": plan.findings.reduce(Int64(0)) { $0 &+ $1.promised },
            "census": survey.liveness.complete, "rules": report.object,
            "surveyed": Self.stamp(survey.date), "cached": cached,
            "problems": survey.outcomes.compactMap { outcome in
                outcome.problem.map { ["rule": outcome.rule, "problem": $0] }
            },
        ]
        if cached { report.text = "From the survey of \(Self.stamp(survey.date))\n" + report.text }
        guard !findings.isEmpty else { return report }
        do {
            try PlanStore.save(plan, creator: creator, in: environment.support)
        } catch {
            return .failure("Couldn’t save the plan. \(error.localizedDescription)")
        }
        let apparent = plan.findings.reduce(Int64(0)) { $0 &+ $1.bytes }
        let promised = plan.findings.reduce(Int64(0)) { $0 &+ $1.promised }
        let trashed = plan.findings.contains { [.trash, .removeWorktree].contains($0.action.kind) }
        report.text =
            "Plan \(plan.id) · \(plan.findings.count) items · \(Self.size(apparent))"
            + (promised < apparent ? ", frees \(Self.size(promised))" : "") + "\n" + report.text
            + (trashed
                ? "\nTrashed items give their space back when Trash is emptied: MUTX empties what automatic runs "
                    + "moved after the grace period; what you approve stays until you empty Trash."
                : "")
            + (environment.now().timeIntervalSince(created) < PlanStore.lifetime
                ? "\nApply within an hour with: mutx --apply \(plan.id)"
                : "\nThat survey is over an hour old, so this plan can’t be applied. Run mutx --plan for a new one.")
        return report
    }

    /// Who is applying a saved plan, which decides whether its review findings may be applied.
    enum Applier {
        /// An MCP client: only plans a person made, in the app or at a terminal.
        case agent
        /// The command line: review findings only with a person at the terminal who confirms them.
        case commandLine
    }

    /// Applies a saved plan. Findings whose rule isn't automatic unattended need a person's approval. An agent may
    /// apply only a plan a person made, and the engine still skips its review findings unless the person approved
    /// that exact plan in the app. The command line applies them after a person at the terminal confirms.
    func apply(_ id: String, by applier: Applier) async -> HeadlessReport {
        let saved: SavedPlan
        do {
            saved = try PlanStore.load(id, from: environment.support, now: environment.now())
        } catch {
            return .failure(error.localizedDescription, code: HeadlessReport.refused)
        }
        guard !saved.plan.findings.isEmpty else {
            return .failure("Plan \(id) is empty.", code: HeadlessReport.nothing)
        }
        let policy = TidyPolicy.load(from: environment.policyFile)
        let rules = environment.rules()
        let review = saved.plan.findings.filter { finding in
            guard policy.automatic else { return true }
            return rules.first { $0.id == finding.rule }.map { policy.unattendedMode(for: $0) != .automatic }
                ?? true
                || policy.held(finding) != nil
        }
        switch applier {
        case .agent:
            // Deliberately names no command: an agent with a shell must not be shown a way to approve.
            if !saved.creator.isPerson {
                return .failure(
                    "Plan \(id) wasn’t made by a person, so an agent can’t apply it. Its findings need a person’s review.",
                    code: HeadlessReport.refused)
            }
        case .commandLine:
            if !review.isEmpty {
                guard environment.attended() else {
                    return .failure(
                        "Plan \(id) has \(review.count) findings that need a person’s review, and no person is at "
                            + "this terminal to confirm them. Nothing was applied.",
                        code: HeadlessReport.refused)
                }
                let listing = review.map {
                    "  \($0.rule)\t\(Self.size($0.bytes))\t\($0.path ?? $0.action.arguments.joined(separator: " "))"
                }
                guard
                    environment.confirm(
                        "Plan \(id) includes \(review.count) findings that need your review:\n"
                            + listing.joined(separator: "\n"))
                else { return .failure("Nothing was applied.", code: HeadlessReport.refused) }
                do { try environment.approve(saved.plan) } catch {
                    return .failure("Couldn’t record your approval. \(error.localizedDescription)")
                }
            }
        }
        guard idle() else { return busy(.cli) }
        let context = await environment.context()
        let trigger = applier == .agent ? saved.creator.trigger : .cli
        let run = await environment.apply(saved.plan, trigger, context)
        return run.busy ? busy(trigger) : outcome(run)
    }

    /// Acts on automatic findings only. With a scope, only on findings at or under it (session-end hooks).
    func tidy(trigger: TidyTrigger, scope: String?) async -> HeadlessReport {
        // Unattended runs must cost nothing while the master switch is off.
        let policy = TidyPolicy.load(from: environment.policyFile)
        guard policy.automatic else {
            return HeadlessReport(
                code: HeadlessReport.nothing, object: ["run": NSNull(), "automatic": false],
                text: "Automatic tidying is off. Turn it on in MUTX → Tidy.")
        }
        var bound: String?
        if let scope {
            guard let path = Self.physical(scope) else { return .failure("The scope must be a path.") }
            bound = path
        }
        guard idle() else { return busy(trigger) }
        let context = await environment.context()
        let survey: TidySurvey
        let run: TidyRun
        if let bound {
            // A session-end hook pays only for the rules that can find something under its scope.
            survey = await environment.survey(context, overlapping(active(context.policy), bound, context))
            let automatic = survey.candidates.filter { finding in
                Self.inside(finding, bound)
                    && environment.rules().first { $0.id == finding.rule }.map {
                        context.policy.unattendedMode(for: $0) == .automatic
                    } == true && context.policy.held(finding) == nil
            }
            guard !automatic.isEmpty else {
                return HeadlessReport(
                    code: HeadlessReport.nothing, object: ["run": NSNull(), "automatic": true],
                    text: "Nothing to tidy under \(bound).")
            }
            run = await environment.apply(TidyPlan(findings: automatic, created: context.now), trigger, context)
        } else {
            // The engine publishes the survey and the run itself.
            (survey, run) = await environment.tidy(trigger, context)
        }
        return run.busy ? busy(trigger) : outcome(run)
    }

    func undo(_ id: String, entry requested: String? = nil, single: Bool = false) async -> HeadlessReport {
        let matches = await environment.runs().filter { $0.id == id }
        guard let run = matches.first else { return .failure("There’s no run \(id).") }
        guard matches.count == 1 else {
            return .failure(
                "\(matches.count) runs share the id \(id), so MUTX can’t tell which to undo. Nothing was restored.",
                code: HeadlessReport.refused)
        }
        let selected = run.entries.filter { requested == nil || $0.id == requested }
        if let requested, selected.count != 1 {
            return .failure(
                "Run \(id) has no unique entry \(requested). Nothing was restored.",
                code: HeadlessReport.refused)
        }
        let entries = selected.filter { $0.state == .trashed }
        guard !entries.isEmpty else {
            let subject = requested.map { "Entry \($0)" } ?? "Run \(id)"
            return .failure("\(subject) has nothing left in Trash to put back.", code: HeadlessReport.nothing)
        }
        guard !single || entries.count == 1 else {
            return .failure(
                "Choose one entry_id from recovery. Nothing was restored.", code: HeadlessReport.refused)
        }
        guard idle() else { return busy(.cli) }
        let before = Set(TidyPolicy.load(from: environment.policyFile).demotions)
        let failures = await environment.restore(entries)
        let restored = entries.filter { failures[$0.id] == nil }.map(\.original)
        let failed = entries.compactMap { entry in
            failures[entry.id].map { ["path": entry.original, "reason": $0] }
        }
        // Putting items back corrects their rules; say where a rule now asks first because of it.
        let demoted = TidyPolicy.load(from: environment.policyFile).demotions.filter { !before.contains($0) }
        let lines =
            restored.map { "Restored\t\($0)" }
            + failed.map { "Not restored\t\($0["path"] ?? "")\t\($0["reason"] ?? "")" }
            + demoted.map { "\($0.rule) now asks first in \(TidyPolicy.place($0.scope)). \($0.reason)" }
        return HeadlessReport(
            code: failed.isEmpty ? HeadlessReport.done : HeadlessReport.refused,
            object: [
                "run": id, "restored": restored, "failed": failed,
                "demoted": demoted.map { ["rule": $0.rule, "scope": $0.scope, "corrections": $0.corrections] },
            ], text: lines.joined(separator: "\n"))
    }

    /// Adds a path to the policy's protected list. Both the given and the physical path are kept,
    /// so `/tmp/x` also protects `/private/tmp/x`.
    func protect(_ argument: String) -> HeadlessReport {
        guard let physical = Self.physical(argument), let given = Self.absolute(argument) else {
            return .failure("Give an absolute or relative path.")
        }
        let added: [String]
        let readable: Bool
        do {
            (added, readable) = try PolicyFile.protect([given, physical], in: environment.policyFile)
        } catch {
            return .failure("Couldn’t save the policy. \(error.localizedDescription)")
        }
        // Protecting what a rule found corrects that rule, judged by the last full survey.
        var corrected: [String] = []
        if readable && !added.isEmpty, let survey = environment.saved() {
            let date = environment.now()
            _ = try? TidyPolicy.update(at: environment.policyFile) { policy in
                let before = policy.corrections
                policy.correct(protecting: physical, findings: survey.findings, date: date)
                corrected = policy.corrections.keys.filter { policy.corrections[$0] != before[$0] }.sorted()
            }
        }
        var report = HeadlessReport(
            code: added.isEmpty ? HeadlessReport.nothing : HeadlessReport.done,
            object: [
                "protected": added, "path": physical, "policyReadable": readable,
                "corrected": corrected,
            ],
            text: added.isEmpty
                ? "\(physical) is already protected."
                : "MUTX will never touch \(physical) or anything inside it.")
        if !readable {
            report.code = HeadlessReport.refused
            report.text +=
                "\nBut MUTX can’t read \(environment.policyFile.path) as a whole, so until it’s fixed every run uses "
                + "the default policy and ignores protections."
        }
        return report
    }

    /// Forgets what the person corrected, for one rule or all of them, so rules act as their modes say again.
    func forgetCorrections(rule: String?) -> HeadlessReport {
        let policy = TidyPolicy.load(from: environment.policyFile)
        if let rule, !environment.rules().contains(where: { $0.id == rule }), policy.corrections[rule] == nil {
            return .failure("There’s no rule \(rule). See mutx --rules.")
        }
        var forgotten = 0
        do {
            try TidyPolicy.update(at: environment.policyFile) { forgotten = $0.forgetCorrections(of: rule) }
        } catch {
            return .failure("Couldn’t save the policy. \(error.localizedDescription)")
        }
        let whose = rule.map { " of \($0)" } ?? ""
        return HeadlessReport(
            code: forgotten == 0 ? HeadlessReport.nothing : HeadlessReport.done,
            object: ["rule": rule.map { $0 as Any } ?? NSNull(), "forgotten": forgotten],
            text: forgotten == 0
                ? "No corrections\(whose) to forget."
                : "Forgot \(forgotten) \(forgotten == 1 ? "correction" : "corrections")\(whose).")
    }

    // MARK: Helpers

    static let censusNote = "MUTX couldn’t inspect every process, so it treats everything as in use."

    /// For commands that only read: the resident indexer's census when one runs, else a fresh one. Acting takes
    /// its own census right before every item either way.
    private func readingContext() async -> TidyContext {
        if let warm = await environment.warmContext() { return warm }
        return await environment.context()
    }

    private func active(_ policy: TidyPolicy) -> [any TidyRule] {
        environment.rules().filter { policy.mode(for: $0) != .off }
    }

    /// Rules whose territory contains the scope or lies inside it. Without a scope, every rule.
    private func overlapping(_ rules: [any TidyRule], _ bound: String?, _ context: TidyContext)
        -> [any TidyRule]
    {
        guard let bound else { return rules }
        return rules.filter { rule in
            rule.territory(in: context).contains { territory in
                let path = StorageLocation.physical(territory).path
                return Self.within(bound, path) || Self.within(path, bound)
            }
        }
    }

    /// False when another process is tidying, applying or undoing. Only a probe, released at once: the engine takes
    /// the lock itself while it acts, and `flock` would refuse a second descriptor in this same process.
    private func idle() -> Bool {
        guard let descriptor = try? FileLock.attempt(FileLock.runs(in: environment.support)) else {
            return false
        }
        FileLock.release(descriptor)
        return true
    }

    /// Unattended runs simply yield to the run in progress; people and agents are told to retry.
    private func busy(_ trigger: TidyTrigger) -> HeadlessReport {
        let unattended = trigger == .scheduled || trigger == .hook
        return HeadlessReport(
            code: unattended ? HeadlessReport.nothing : HeadlessReport.refused,
            object: ["run": NSNull(), "busy": true],
            text: "Another MUTX run is tidying. Try again when it finishes.")
    }

    /// Findings grouped by rule, in rule order.
    private func listing(
        _ survey: TidySurvey, policy: TidyPolicy, empty: String, only: [TidyFinding]? = nil,
        worktrees: Bool = false
    ) -> HeadlessReport {
        let findings = only ?? survey.findings
        var groups: [[String: Any]] = []
        var lines: [String] = []
        var partial = worktrees && !survey.liveness.complete
        for rule in environment.rules() {
            let items = findings.filter { $0.rule == rule.id }
            let problem =
                worktrees
                ? survey.outcomes.first { $0.rule == rule.id }?.problem
                    ?? items.first { $0.path == nil && $0.action.kind == .report }?.detail : nil
            let showCensus =
                worktrees && !survey.liveness.complete && rule.group == .worktrees && groups.isEmpty
            guard !items.isEmpty || problem != nil || showCensus else { continue }
            let bytes = items.reduce(Int64(0)) { $0 &+ $1.bytes }
            var group: [String: Any] = [
                "id": rule.id, "title": rule.title, "safety": rule.safety.rawValue,
                "mode": policy.mode(for: rule).rawValue, "bytes": bytes,
                "findings": items.map { describe($0, policy) },
            ]
            if let problem {
                group["problem"] = problem
                partial = true
            }
            if worktrees && !survey.liveness.complete { group["census"] = false }
            groups.append(group)
            guard !items.isEmpty else { continue }
            lines.append(
                "\(rule.id)\t\(rule.title)\t\(rule.safety.rawValue)\t\(policy.mode(for: rule).rawValue)\t"
                    + "\(items.count) items\t\(Self.size(bytes))")
            lines += items.map { item in
                let target =
                    item.path ?? (worktrees ? item.title : item.action.arguments.joined(separator: " "))
                return "  \(Self.sizes(item))\t\(target)"
                    + (worktrees ? "\t\(item.detail)" : "")
                    + (policy.held(item).map { "\tasks first: \($0)" } ?? "")
            }
        }
        if lines.isEmpty && !empty.isEmpty && !partial { lines.append(empty) }
        for outcome in survey.outcomes {
            if let problem = outcome.problem { lines.append("\(outcome.rule): \(problem)") }
        }
        if !survey.liveness.complete { lines.append(Self.censusNote) }
        return HeadlessReport(
            code: partial
                ? HeadlessReport.refused : groups.isEmpty ? HeadlessReport.nothing : HeadlessReport.done,
            object: groups,
            text: lines.joined(separator: "\n"))
    }

    private func outcome(_ run: TidyRun) -> HeadlessReport {
        let code: Int32 =
            !run.skipped.isEmpty
            ? HeadlessReport.refused : run.entries.isEmpty ? HeadlessReport.nothing : HeadlessReport.done
        var lines = run.entries.map { "\($0.state.rawValue)\t\(Self.size($0.bytes))\t\($0.original)" }
        lines += run.skipped.map {
            "skipped\t\($0.finding.replacingOccurrences(of: "\u{1F}", with: " "))\t\($0.reason)"
        }
        lines.append(
            "Run \(run.id) · \(run.entries.count) items · \(Self.size(run.bytes))"
                + (run.entries.contains { $0.state == .trashed } ? " · undo with mutx --undo \(run.id)" : ""))
        if let space = Self.space(run) { lines.append(space) }
        return HeadlessReport(code: code, object: Self.describe(run), text: lines.joined(separator: "\n"))
    }

    /// "Promised 1.1 GB · free space +12 MB during the run · 1.1 GB returns when Trash is emptied", and what an
    /// emptied Trash freed. Nil when the run recorded neither.
    static func space(_ run: TidyRun) -> String? {
        var parts = [String]()
        if !run.entries.isEmpty {
            parts.append("Promised \(size(run.promised))")
            if let freed = run.space?.freed {
                parts.append("free space \(freed >= 0 ? "+" : "−")\(size(abs(freed))) during the run")
            }
            if run.deleted > 0 { parts.append("\(size(run.deleted)) deleted for good") }
            if run.retained > 0 {
                parts.append(
                    "\(run.retained) \(run.retained == 1 ? "item" : "items") not fully deleted, retried next launch"
                )
            }
            if run.inTrash > 0 { parts.append("\(size(run.inTrash)) returns when Trash is emptied") }
        }
        if let purge = run.purge {
            parts.append(
                "emptied \(purge.items) \(purge.items == 1 ? "item" : "items") from Trash: promised "
                    + "\(size(purge.promised)), free space \(purge.freed >= 0 ? "+" : "−")\(size(abs(purge.freed)))"
            )
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// "8.2 GB" or "8.2 GB, frees 1.1 GB: the rest is shared with clones".
    static func sizes(_ finding: TidyFinding) -> String {
        guard finding.sharesSpace, let freeable = finding.freeable else { return size(finding.bytes) }
        return "\(size(finding.bytes)), frees \(size(freeable.bytes))"
            + (freeable.reason.map { ": " + $0 } ?? "")
    }

    static func describe(_ finding: TidyFinding) -> [String: Any] {
        [
            "rule": finding.rule, "path": finding.path ?? NSNull(), "title": finding.title,
            "detail": finding.detail,
            "bytes": finding.bytes, "lastActivity": finding.lastActivity.map(stamp) ?? NSNull(),
            "freeable": finding.freeable.map { $0.bytes as Any } ?? NSNull(),
            "freeableNote": (finding.sharesSpace ? finding.freeable?.reason : nil).map { $0 as Any }
                ?? NSNull(),
            "owner": finding.owner ?? NSNull(), "action": finding.action.kind.rawValue,
            "arguments": finding.action.arguments,
        ]
    }

    /// With `asksFirst` naming the correction that holds it for review, or null.
    private func describe(_ finding: TidyFinding, _ policy: TidyPolicy) -> [String: Any] {
        var object = Self.describe(finding)
        object["asksFirst"] = policy.held(finding).map { $0 as Any } ?? NSNull()
        return object
    }

    static func describe(_ run: TidyRun) -> [String: Any] {
        [
            "run": run.id, "trigger": run.trigger.rawValue, "started": stamp(run.started),
            "finished": run.finished.map(stamp) ?? NSNull(), "bytes": run.bytes, "promised": run.promised,
            "inTrash": run.inTrash, "deleted": run.deleted, "retained": run.retained,
            "space": run.space.map { space -> Any in
                [
                    "freeBefore": space.before.free,
                    "freeAfter": space.after.map { $0.free as Any } ?? NSNull(),
                    "purgeableBefore": space.before.purgeable.map { $0 as Any } ?? NSNull(),
                    "purgeableAfter": space.after?.purgeable.map { $0 as Any } ?? NSNull(),
                    "freed": space.freed.map { $0 as Any } ?? NSNull(),
                ]
            } ?? NSNull(),
            "purge": run.purge.map { ["items": $0.items, "promised": $0.promised, "freed": $0.freed] as Any }
                ?? NSNull(),
            "entries": run.entries.map { entry -> [String: Any] in
                [
                    "rule": entry.rule, "path": entry.original, "bytes": entry.bytes,
                    "promised": entry.promised,
                    "state": entry.state.rawValue,
                    "trashed": entry.trashed ?? NSNull(), "restore": entry.restore ?? NSNull(),
                ]
            },
            "skipped": run.skipped.map { ["finding": $0.finding, "reason": $0.reason] },
        ]
    }

    static func stamp(_ date: Date) -> String { date.formatted(.iso8601) }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// True when `path` is `bound` or inside it, by whole path components.
    static func within(_ path: String, _ bound: String) -> Bool {
        bound == "/" || path == bound || path.hasPrefix(bound + "/")
    }

    static func inside(_ finding: TidyFinding, _ bound: String?) -> Bool {
        guard let bound else { return true }
        return finding.path.map { within($0, bound) } ?? false
    }

    /// The argument as a standardized absolute path, relative paths taken from the working directory.
    static func absolute(_ argument: String) -> String? {
        let expanded = (argument as NSString).expandingTildeInPath
        guard !expanded.isEmpty, !expanded.utf8.contains(0) else { return nil }
        let base =
            expanded.hasPrefix("/") ? expanded : FileManager.default.currentDirectoryPath + "/" + expanded
        return URL(filePath: base).standardized.path
    }

    /// The physical path findings use: symlinks such as `/tmp` resolved when the path exists.
    static func physical(_ argument: String) -> String? {
        guard let path = absolute(argument) else { return nil }
        guard let resolved = realpath(path, nil) else {
            return StorageLocation.physical(URL(filePath: path)).path
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
