import Foundation

/// The cleanup panel's last scan, shown the moment the panel opens while a new one runs. It says what was true then:
/// a plan made from it expires as usual, and acting captures activity anew and re-checks every item.
package struct SavedCleanup: Codable, Sendable {
    static let fileName = "cleanup.json"
    private static let currentVersion = 1
    /// The panel showed these results or newer ones this recently, or keeping them current isn't worth a scan.
    static let wantedDays: Double = 7
    /// Results are made anew at this age, well before a plan made from them expires.
    static let freshSeconds: Double = 3 * 3600

    private var version = currentVersion
    package let roots: [URL]
    package let keeping: [URL]
    package let inventory: DeveloperInventory
    /// When a person last had the panel open.
    let opened: Date

    package init(roots: [URL], keeping: [URL], inventory: DeveloperInventory, opened: Date = .now) {
        self.roots = roots
        self.keeping = keeping
        self.inventory = inventory
        self.opened = opened
    }

    /// The saved scan without items that are gone since, or nil without one this version can read.
    package static func load(in directory: URL = TidyJournal.directory) -> Self? {
        guard let data = try? Data(contentsOf: directory.appending(path: fileName)),
            let saved = try? JSONDecoder().decode(Self.self, from: data), saved.version == currentVersion
        else { return nil }
        let survey = saved.inventory.survey
        let present = TidySurvey(
            date: survey.date,
            outcomes: survey.outcomes.map { outcome in
                .init(
                    rule: outcome.rule,
                    findings: outcome.findings.filter { finding in
                        guard let path = finding.path else { return true }
                        var info = stat()
                        return lstat(path, &info) == 0 || errno != ENOENT
                    }, problem: outcome.problem, seconds: outcome.seconds)
            }, liveness: survey.liveness)
        return Self(
            roots: saved.roots, keeping: saved.keeping, inventory: saved.inventory.with(present),
            opened: saved.opened)
    }

    package func save(in directory: URL = TidyJournal.directory) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        let file = directory.appending(path: Self.fileName)
        try? data.write(to: file, options: .atomic)
        // It names the person's files, like the journal beside it.
        chmod(file.path, 0o600)
    }

    /// Scans again if the saved results are getting old and someone used the panel lately, so opening it shows
    /// results that can be acted on. A scan that was cut short never replaces a complete one.
    package static func refresh(
        in directory: URL = TidyJournal.directory, now: Date = .now,
        context: (_ roots: [URL]) async -> TidyContext
    ) async {
        guard let saved = load(in: directory),
            saved.due(at: now)
        else { return }
        let context = await context(saved.roots)
        guard !Task.isCancelled else { return }
        let found = await NukeLevel.moab.survey(context, keeping: saved.keeping)
        guard !Task.isCancelled, found.survey.liveness.complete, found.survey.liveness.bollardProblem == nil,
            !found.survey.outcomes.contains(where: { $0.problem?.hasPrefix("Stopped") == true })
        else { return }
        let survey = found.survey.carrying(saved.inventory.survey)
        let measured = await TidyEngine.freeable(survey.candidates)
        guard !Task.isCancelled else { return }
        Self(
            roots: saved.roots, keeping: saved.keeping, inventory: found.with(survey.with(measured)),
            opened: saved.opened
        ).save(in: directory)
    }

    func due(at now: Date) -> Bool {
        now.timeIntervalSince(inventory.survey.date) >= Self.freshSeconds
            && now.timeIntervalSince(opened) < Self.wantedDays * 86_400
    }
}

extension TidySurvey {
    /// This survey with what `earlier` measured for items that haven't changed since, so sizes don't jump while they
    /// are measured again.
    package func carrying(_ earlier: TidySurvey) -> TidySurvey {
        let known = Dictionary(earlier.findings.map { ($0.id, $0) }) { first, _ in first }
        return with(
            findings.compactMap { finding in
                guard let old = known[finding.id], old.freeable != nil, old.fingerprint == finding.fingerprint,
                    old.bytes == finding.bytes, old.lastActivity == finding.lastActivity
                else { return nil }
                return old
            })
    }
}
