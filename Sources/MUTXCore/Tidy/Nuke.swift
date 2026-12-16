import Foundation

/// A one-time cleanup never changes a rule's standing mode, idle period, or schedule.
package enum NukeLevel: Int, CaseIterable, Sendable {
    case sweep = 1, deep, moab

    /// Everyday clutter. Setup asks once to clear these on a schedule.
    private static let scratch: Set<String> = [
        "temporary-tool-folders", "node-compile-cache", "claude-session-temp",
        "agent-logs", "agent-app-logs", "codex-empty-worktrees", "dev-tool-logs",
        "xcode-caches", "tool-build-caches", "diagnostic-reports", "ide-caches",
    ]
    /// Sweep: everything that rebuilds itself or stays in Git, including agent worktrees nobody removed.
    private static let sweepRules: Set<String> = scratch.union([
        "app-caches", "build-caches", "pytest-basetemps", "automation-captures", "agent-scratch-workspaces",
        "git-temp-objects", "developer-outputs", "developer-caches", "landed-agent-worktrees",
        "abandoned-agent-worktrees", "dot-worktrees", "developer-worktrees",
        "npx-cache", "codex-runtime-releases", "xcode-derived-data", "homebrew-cache", "homebrew-old-versions",
        "playwright-browsers", "puppeteer-browsers", "tool-download-caches", "download-caches",
        "electron-app-caches", "browser-caches", "xcode-device-support", "android-system-images",
    ])
    /// Deep: tools and data you can download or recreate, after a review.
    private static let deepRules: Set<String> = [
        "idle-dependencies", "idle-build-outputs", "orphan-worktree-folders", "prunable-worktrees",
        "package-manager-caches", "docker-build-cache", "docker-dangling-images", "docker-stopped-containers",
        "unavailable-simulators", "simulators", "simulator-runtimes", "old-xcode-apps", "xcode-archives",
        "installed-toolchains", "codex-archived-sessions", "codex-old-sessions", "claude-orphan-transcripts",
        "screenshots", "system-installers", "system-simulator-caches", "system-simulator-runtimes",
        "system-xcode-copies", "system-library-caches",
    ]
    /// MOAB: everything else you would clear by hand, such as media, large files, apps, copies, models and backups.
    private static let moabRules: Set<String> = [
        "docker-volumes", "local-models", "ios-backups", "personal-media", MacAppRule.ruleID,
        CopyReviewRule.ruleID,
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
    /// The Storage reviews' rules. Only MOAB's reviewed plan or the personal review can act on their findings.
    static var personalRules: [any TidyRule] { [PersonalMediaRule(), MacAppRule(), CopyReviewRule()] }
    static var planRules: [String: any TidyRule] {
        Dictionary(uniqueKeysWithValues: (TidyEngine.rules + extraRules + personalRules).map { ($0.id, $0) })
    }

    /// Setup's everyday clutter, cleared on a schedule once the user agrees.
    package static func everyday(_ id: String) -> Bool { scratch.contains(id) }

    package func includes(_ id: String) -> Bool {
        Self.sweepRules.contains(id) || (self != .sweep && Self.deepRules.contains(id))
            || (self == .moab && Self.moabRules.contains(id))
    }

    func context(_ original: TidyContext, folders: [URL] = [], keeping: [URL] = []) -> TidyContext {
        var policy = original.policy.fresh()
        // A one-time cleanup doesn't wait out idle periods: Deep waits an hour, MOAB doesn't wait. In-use files,
        // secrets and unpushed work are still kept by each rule's own checks.
        switch self {
        case .sweep: for id in Self.accelerated where policy.hours[id] == nil { policy.hours[id] = 1 }
        case .deep:
            for rule in Self.planRules.values {
                policy.hours[rule.id] = min(policy.hours[rule.id] ?? rule.defaultHours, 1)
            }
        case .moab: for rule in Self.planRules.values { policy.hours[rule.id] = 0 }
        }
        for url in keeping { policy.protect(url) }
        var context = TidyContext(
            home: original.home, temporary: original.temporary, now: original.now,
            liveness: original.liveness, policy: policy, projectFolders: original.projectFolders + folders)
        context.caches = original.caches
        return context
    }

    /// One local scan for a single preview. The ordinary survey and the schedule keep their own roots, defaults and results.
    package func survey(
        _ original: TidyContext, folders: [URL] = [], keeping: [URL] = [],
        progress: SurveyProgress.Observer? = nil
    ) async -> DeveloperInventory {
        let scoped = context(original, folders: folders, keeping: keeping)
        let sweep = await DeveloperSweep.scan(scoped)
        let additional =
            folders
            + sweep.repositories.filter { repo in
                !scoped.projectFolders.contains { $0.path == repo.path }
            }
        let context = context(original, folders: additional, keeping: keeping)
        let rules =
            TidyEngine.rules.filter { includes($0.id) } + [
                DeveloperWorktreeRule(), IdleCacheRule.developer, BrowserCacheRule(),
            ]
        async let personal = self == .moab ? Self.personal(context) : []
        let result = await TidyEngine.survey(
            context, rules: rules, seconds: TidyEngine.ruleSeconds, saveSnapshot: false, progress: progress)
        let outputs = TidySurvey.Outcome(
            rule: "developer-outputs", findings: sweep.findings, problem: nil, seconds: 0)
        let survey = TidySurvey(
            date: result.date, outcomes: [outputs] + result.outcomes + (await personal),
            liveness: result.liveness)
        return DeveloperInventory(
            survey: survey, repositories: sweep.repositories, folders: additional, keeping: keeping,
            problems: sweep.problems)
    }

    /// Media, large files, apps and possible copies, from the same scans the Storage reviews use.
    private static func personal(_ context: TidyContext) async -> [TidySurvey.Outcome] {
        async let media = SpaceReview.scan(context)
        async let apps = SpaceReview.apps(context)
        async let copies = SpaceReview.copies(context)
        let reviews = await [
            ("personal-media", media), (MacAppRule.ruleID, apps), (CopyReviewRule.ruleID, copies),
        ]
        return reviews.map { rule, review in
            TidySurvey.Outcome(
                rule: rule, findings: review.findings.filter { $0.rule == rule },
                problem: review.problems.first, seconds: 0)
        }
    }

    /// Sweep only moves things to the Trash. Deep and MOAB also run the reviewed commands that delete simulators,
    /// Docker data and system caches.
    package func accepts(_ item: TidyFinding, rule: any TidyRule, policy: TidyPolicy) -> Bool {
        let kinds: Set<TidyAction.Kind> =
            self == .sweep
            ? [.trash, .removeWorktree] : [.trash, .removeWorktree, .command, .system, .pruneWorktrees]
        return rule.id == item.rule && includes(item.rule) && policy.mode(for: rule) != .off
            && item.path != nil && kinds.contains(item.action.kind)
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
        self.folders = inventory?.folders ?? []
        self.keeping = inventory?.keeping ?? keeping
        self.level = level
        self.created = survey.date
        self.verified = verified
        var scoped = policy
        for pinned in self.keeping { scoped.protect(pinned) }
        let rules = NukeLevel.planRules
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
        var executor = TidyExecutor(rules: Array(NukeLevel.planRules.values) + [rule])
        executor.progress = progress
        return await apply(selection, measured: measured, in: context, executor: executor)
    }

    func apply(
        _ selection: Set<String>, measured: [TidyFinding] = [], in context: TidyContext, executor: TidyExecutor
    ) async -> TidyRun {
        var chosen = findings.filter { selection.contains($0.id) }
        let rules = NukeLevel.planRules
        let allowed = chosen.allSatisfy { item in
            if item.rule == VerifiedCheckout.ruleID {
                return verified.contains { $0.finding == item }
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
