import Foundation

/// A one-time cleanup never changes a rule's standing mode, idle period, or schedule.
package enum NukeLevel: Int, CaseIterable, Sendable {
    case sweep = 1, deep, moab

    private static let scratch: Set<String> = [
        "temporary-tool-folders", "node-compile-cache", "claude-session-temp",
        "agent-logs", "agent-app-logs", "codex-empty-worktrees", "dev-tool-logs",
        "xcode-caches", "tool-build-caches", "diagnostic-reports", "ide-caches",
    ]
    private static let deepRules: Set<String> = [
        "app-caches", "build-caches", "pytest-basetemps",
        "developer-outputs", "landed-agent-worktrees", "dot-worktrees",
        "npx-cache", "codex-runtime-releases", "xcode-derived-data", "homebrew-cache",
        "playwright-browsers", "puppeteer-browsers", "tool-download-caches", "download-caches",
        "electron-app-caches", "browser-caches",
        "xcode-device-support", "android-system-images",
    ]
    /// Only known tool output and verified Git worktrees get shorter default waits. Keep custom waits.
    private static let accelerated: Set<String> = [
        "idle-build-outputs", "idle-dependencies", "build-caches", "landed-agent-worktrees",
        "abandoned-agent-worktrees", "dot-worktrees", "pytest-basetemps", "node-compile-cache",
        "codex-empty-worktrees", "npx-cache", "xcode-derived-data", "claude-session-temp",
        "app-caches", "tool-build-caches", "tool-download-caches", "download-caches", "xcode-caches",
        "homebrew-cache", "electron-app-caches", "playwright-browsers", "puppeteer-browsers",
    ]

    static var extraRules: [any TidyRule] {
        [DeveloperWorktreeRule(), DeveloperOutputRule(), IdleCacheRule.developer, BrowserCacheRule()]
    }

    package func includes(_ id: String) -> Bool {
        Self.scratch.contains(id) || (self != .sweep && Self.deepRules.contains(id))
            || (self == .moab
                && ["abandoned-agent-worktrees", "developer-caches", "developer-worktrees"].contains(id))
    }

    func context(_ original: TidyContext, folders: [URL] = [], keeping: [URL] = []) -> TidyContext {
        guard self == .moab || !keeping.isEmpty else { return original }
        var policy = original.policy.fresh()
        if self == .moab {
            for id in Self.accelerated where policy.hours[id] == nil { policy.hours[id] = 1 }
        }
        for url in keeping { policy.protect(url) }
        var context = TidyContext(
            home: original.home, temporary: original.temporary, now: original.now,
            liveness: original.liveness, policy: policy, projectFolders: original.projectFolders + folders)
        context.caches = original.caches
        return context
    }

    /// Re-prove legacy build and dependency candidates with the same nested-data checks as MOAB.
    package static func deepSurvey(_ survey: TidySurvey, in original: TidyContext, keeping: [URL]) async
        -> DeveloperInventory
    {
        let scoped = Self.deep.context(original, keeping: keeping)
        // Browser evidence comes from the live cache tree. Avoid reopening the whole disk index for it.
        var local = scoped
        local.caches = nil
        async let browsers = TidyEngine.survey(
            local, rules: [BrowserCacheRule()], seconds: TidyEngine.ruleSeconds, saveSnapshot: false)
        let sweep = await DeveloperSweep.review(survey, in: scoped)
        let browserReview = await browsers
        let outputs = TidySurvey.Outcome(
            rule: "developer-outputs", findings: sweep.findings, problem: nil, seconds: 0)
        let strict = TidySurvey(
            date: survey.date, outcomes: [outputs] + browserReview.outcomes + survey.outcomes,
            liveness: scoped.liveness.summary)
        return DeveloperInventory(
            survey: strict, repositories: [], folders: [], keeping: keeping, problems: sweep.problems)
    }

    /// One local scan for a single MOAB preview. The ordinary survey and the schedule keep their own roots, defaults and results.
    package static func moabSurvey(
        _ original: TidyContext, folders: [URL] = [], keeping: [URL] = [],
        progress: SurveyProgress.Observer? = nil
    ) async -> DeveloperInventory {
        let scoped = Self.moab.context(original, folders: folders, keeping: keeping)
        let sweep = await DeveloperSweep.scan(scoped)
        let additional =
            folders
            + sweep.repositories.filter { repo in
                !scoped.projectFolders.contains { $0.path == repo.path }
            }
        let context = Self.moab.context(original, folders: additional, keeping: keeping)
        let rules =
            TidyEngine.rules.filter { Self.moab.includes($0.id) } + [
                DeveloperWorktreeRule(), IdleCacheRule.developer, BrowserCacheRule(),
            ]
        let result = await TidyEngine.survey(
            context, rules: rules, seconds: TidyEngine.ruleSeconds, saveSnapshot: false, progress: progress)
        let outputs = TidySurvey.Outcome(
            rule: "developer-outputs", findings: sweep.findings, problem: nil, seconds: 0)
        let survey = TidySurvey(
            date: result.date, outcomes: [outputs] + result.outcomes, liveness: result.liveness)
        return DeveloperInventory(
            survey: survey, repositories: sweep.repositories, folders: additional, keeping: keeping,
            problems: sweep.problems)
    }

    /// Even a manually approved Nuke uses only reversible moves. Other actions stay in individual rules.
    package func accepts(_ item: TidyFinding, rule: any TidyRule, policy: TidyPolicy) -> Bool {
        guard rule.id == item.rule, includes(item.rule), policy.mode(for: rule) != .off,
            item.path != nil, item.action.kind == .trash || item.action.kind == .removeWorktree,
            rule.safety != .irreplaceable
                || (["dot-worktrees", "developer-worktrees"].contains(item.rule)
                    && item.action.kind == .removeWorktree)
                || (item.rule == "developer-outputs" && item.action.kind == .trash)
        else { return false }
        if self == .sweep {
            return item.action.kind == .trash && rule.safety == .regenerable
                && policy.unattendedMode(for: rule) == .automatic && policy.held(item) == nil
        }
        return true
    }
}

/// Whole repositories never participate in a normal survey. Only an explicit selection on this Mac
/// authorizes checking the named GitHub repositories, once now and again immediately before moving.
package struct VerifiedCheckout: Sendable, Identifiable {
    package static let ruleID = "verified-github-checkouts"
    package let finding: TidyFinding
    package var id: String { finding.id }
    private init(finding: TidyFinding) { self.finding = finding }

    package static func inspect(_ root: URL, in context: TidyContext) async throws -> Self {
        try await inspect(root, in: context, remote: GitHub.checkRemote)
    }

    static func inspect(_ root: URL, in context: TidyContext, remote: @escaping GitHub.RemoteCheck) async throws
        -> Self
    {
        let rule = CheckoutRule(allowed: [root], remote: remote)
        return try await Self(finding: rule.verify(root, in: context))
    }
}

/// Only this one-shot executor knows the checkout rule. It can't be scheduled, selected by an
/// unattended plan, or enabled by editing the policy file.
struct CheckoutRule: TidyRule {
    let allowed: [URL]
    let remote: GitHub.RemoteCheck
    let id = VerifiedCheckout.ruleID
    let title = "Verified GitHub checkouts"
    let summary = "Move a clean, idle checkout to Trash only when GitHub holds every required Git reference."
    let group = TidyGroup.worktrees
    let safety = TidySafety.irreplaceable
    let defaultHours = 1

    func territory(in context: TidyContext) -> [URL] {
        allowed.filter { url in
            context.projectFolders.contains { root in
                let base = StorageLocation.physical(root.standardizedFileURL).path
                return base != "/" && (url.path == base || url.path.hasPrefix(base + "/"))
            }
        }
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] { [] }

    func verify(_ url: URL, in context: TidyContext, expected: TidyFinding? = nil) async throws -> TidyFinding {
        guard url.isFileURL, territory(in: context).contains(where: { $0.path == url.path }),
            context.policy.mode(for: self) != .off
        else {
            throw Failure("Choose a checkout in one of your project folders.")
        }
        if let reason = context.blocker(for: url) { throw Failure(reason) }
        let fingerprint = try Fingerprint.of(url)
        if let expected { try Fingerprint.verify(url, expected.fingerprint) }
        let walk = TreeWalk.of(url, deadline: Date().addingTimeInterval(30))
        guard walk.complete, !walk.dataless, !walk.kept, let latest = walk.stats.newest else {
            throw Failure("Some files are protected, offline or unreadable.")
        }
        guard latest <= context.now.addingTimeInterval(-3600 * Double(context.hours(for: self))) else {
            throw Failure("This checkout was used recently. Give it at least an hour.")
        }
        let audit = try await RepositoryAudit.inspect(url)
        let identity = [audit.owner, audit.name, audit.branch, audit.head]
        if let expected {
            guard expected.action == TidyAction(.trash, identity), let then = expected.lastActivity,
                latest <= then
            else {
                throw Failure("The checkout changed since you verified it.")
            }
        }
        try Task.checkCancellation()
        try await remote(audit)
        try Task.checkCancellation()
        try Fingerprint.verify(url, fingerprint)
        // The network round trip can outlast an edit to a file deep inside the checkout.
        if expected != nil {
            let again = try await RepositoryAudit.inspect(url)
            guard again.requiredRefs == audit.requiredRefs,
                [again.owner, again.name, again.branch, again.head] == identity
            else { throw Failure("The checkout changed during GitHub verification.") }
        }
        return TidyFinding(
            rule: id, path: url.path, title: "\(audit.owner)/\(audit.name)",
            detail:
                "GitHub matches \(audit.branch) at \(audit.head.shortHash). No local edits, ignored files or extra worktrees.",
            bytes: walk.bytes, lastActivity: latest, owner: "GitHub",
            action: TidyAction(.trash, identity), fingerprint: fingerprint)
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let url = finding.url else { throw Failure("Missing checkout.") }
        _ = try await verify(url, in: context, expected: finding)
    }
}

/// Holds exactly the choices the app previewed. Reducing the scope can never add a nested action.
package struct NukePlan: Sendable {
    package let level: NukeLevel
    package let findings: [TidyFinding]
    package let created: Date
    package var bytes: Int64 { findings.reduce(0) { $0 &+ $1.bytes } }
    private let verified: [VerifiedCheckout]
    private let folders: [URL]
    private let keeping: [URL]
    private let roots: [URL]?
    package func expired(at date: Date = .now) -> Bool {
        TidyExecutor.planProblem(created: created, at: date) != nil
    }

    package init(
        level: NukeLevel, survey: TidySurvey, policy: TidyPolicy, verified: [VerifiedCheckout] = [],
        inventory: DeveloperInventory? = nil, roots: [URL]? = nil, keeping: [URL] = []
    ) {
        self.roots = roots
        self.folders = level == .moab ? inventory?.folders ?? [] : []
        self.keeping = inventory?.keeping ?? keeping
        self.level = level
        self.created = survey.date
        self.verified = level == .moab ? verified : []
        var scoped = policy
        for pinned in self.keeping { scoped.protect(pinned) }
        let rules = Dictionary(
            uniqueKeysWithValues: (TidyEngine.rules + NukeLevel.extraRules).map { ($0.id, $0) })
        guard survey.liveness.complete else {
            findings = []
            return
        }
        let eligible = survey.candidates.filter { item in
            guard let rule = rules[item.rule], let url = item.url,
                !scoped.protects(url, checkingMarkers: false)
            else { return false }
            return level.accepts(item, rule: rule, policy: scoped)
        }
        findings = TidyEngine.distinct(self.verified.map(\.finding) + eligible).sorted {
            if ($0.rule == VerifiedCheckout.ruleID) != ($1.rule == VerifiedCheckout.ruleID) {
                return $0.rule == VerifiedCheckout.ruleID
            }
            return $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes
        }
    }

    package func apply(
        _ selection: Set<String>, measured: [TidyFinding] = [], in context: TidyContext,
        progress: MoveProgress? = nil
    ) async -> TidyRun {
        let rule = CheckoutRule(allowed: verified.compactMap { $0.finding.url }, remote: GitHub.checkRemote)
        var executor = TidyExecutor(rules: TidyEngine.rules + NukeLevel.extraRules + [rule])
        executor.progress = progress
        return await apply(selection, measured: measured, in: context, executor: executor)
    }

    func apply(
        _ selection: Set<String>, measured: [TidyFinding] = [], in context: TidyContext, executor: TidyExecutor
    ) async -> TidyRun {
        var chosen = findings.filter { selection.contains($0.id) }
        let rules = Dictionary(
            uniqueKeysWithValues: (TidyEngine.rules + NukeLevel.extraRules).map { ($0.id, $0) })
        let allowed = chosen.allSatisfy { item in
            if item.rule == VerifiedCheckout.ruleID {
                return level == .moab && verified.contains { $0.finding == item }
            }
            guard let rule = rules[item.rule] else { return false }
            return level.accepts(item, rule: rule, policy: context.policy)
        }
        guard allowed, !chosen.isEmpty, selection.count == chosen.count,
            roots == nil || roots == context.projectFolders
        else {
            var run = TidyRun(id: UUID().uuidString, trigger: .manual, started: context.now)
            run.skipped = [
                .init(finding: "", reason: "Your selection or rules changed. Review the current list.")
            ]
            run.finished = context.now
            return run
        }
        // Only carry the review's measurement across. An ID alone can refer to a replacement at the same path.
        var estimates = [TidyFinding: Freeable]()
        for var item in measured {
            guard let size = item.freeable, size.measured, size.bytes >= 0, size.bytes <= size.apparent else {
                continue
            }
            item.freeable = nil
            estimates[item] = size
        }
        if !estimates.isEmpty {
            for index in chosen.indices where chosen[index].freeable == nil {
                chosen[index].freeable = estimates[chosen[index]]
            }
        }
        return await executor.apply(
            TidyPlan(findings: chosen, created: created), trigger: .manual,
            context: level.context(context, folders: folders, keeping: keeping))
    }
}

package struct DeveloperInventory: Sendable {
    package let survey: TidySurvey
    package let repositories: [URL]
    let folders: [URL]
    let keeping: [URL]
    package let problems: [String]

    package struct Verification: Sendable {
        package var verified: [VerifiedCheckout] = []
        package var kept: [URL: String] = [:]
        package init() {}
    }

    /// Keep network access explicit even on a Mac with GitHub discovery already enabled.
    package func verify(
        _ selected: [URL], in original: TidyContext,
        progress: @escaping @Sendable (Int) async -> Void
    ) async -> Verification {
        await verify(selected, in: original, remote: GitHub.checkRemote, progress: progress)
    }

    func verify(
        _ selected: [URL], in original: TidyContext, remote: @escaping GitHub.RemoteCheck,
        progress: @escaping @Sendable (Int) async -> Void
    ) async -> Verification {
        let context = NukeLevel.moab.context(original, folders: folders, keeping: keeping)
        let requested = Set(selected.map(\.path))
        let targets = repositories.filter { requested.contains($0.path) }
        var result = Verification()
        typealias Check = (URL, VerifiedCheckout?, String?)
        await withTaskGroup(of: Check.self) { group in
            var next = 0
            func start() {
                guard next < targets.count, !Task.isCancelled else { return }
                let folder = targets[next]
                next += 1
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        let checkout = try await VerifiedCheckout.inspect(folder, in: context, remote: remote)
                        return (folder, checkout, nil)
                    } catch let failure as Failure {
                        return (folder, nil, failure.localizedDescription)
                    } catch {
                        return (folder, nil, "MUTX couldn’t verify every file in this checkout.")
                    }
                }
            }
            // Only two concurrent checkouts. Each proof hashes tracked files and invokes local Git.
            start()
            start()
            while let (folder, verified, reason) = await group.next() {
                guard !Task.isCancelled else { group.cancelAll(); return }
                if let verified { result.verified.append(verified) }
                if let reason { result.kept[folder] = reason }
                await progress(result.verified.count + result.kept.count)
                start()
            }
        }
        return Task.isCancelled ? Verification() : result
    }
}
