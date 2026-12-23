import CryptoKit
import Foundation

// Shared vocabulary for deterministic cleanup. Rules find, the executor acts, the journal remembers.
// See docs/tidy.md for the safety model.

/// How costly it is to lose an item. Decides the strongest mode a rule may use.
package enum TidySafety: String, Codable, Sendable, CaseIterable, Comparable {
    /// Tool-owned scratch and caches that rebuild themselves. May run automatically once nothing holds them.
    case regenerable
    /// Rebuildable from Git, a registry or a vendor download, at a cost in time. Automatic only when the user opts in per rule.
    case recoverable
    /// History, evidence or human work. Review only; never automatic.
    case irreplaceable

    package static func < (a: Self, b: Self) -> Bool { a.rank < b.rank }
    private var rank: Int {
        switch self {
        case .regenerable: 0
        case .recoverable: 1
        case .irreplaceable: 2
        }
    }
    /// The strongest mode this safety class permits.
    package var ceiling: TidyMode { self == .irreplaceable ? .review : .automatic }
}

package enum TidyMode: String, Codable, Sendable, CaseIterable {
    case off, review, automatic
}

package enum TidyGroup: String, Codable, Sendable, CaseIterable {
    case agents, temporary, worktrees, dependencies, caches, simulators, captures, system
}

package enum TidyTrigger: String, Codable, Sendable {
    case manual, scheduled, cli, mcp, hook
}

package struct TidyAction: Codable, Sendable, Hashable {
    package enum Kind: String, Codable, Sendable {
        /// Move to Finder Trash with a receipt. Purged after the grace period when the policy allows.
        case trash
        /// A clean linked worktree: its folder, then Git's record of it, go to Trash after the state recorded at
        /// plan time is checked again. `arguments[0]` is the repository's common Git directory.
        case removeWorktree
        /// `git worktree prune --expire …` in `arguments[0]` (common Git directory). Removes admin data only.
        case pruneWorktrees
        /// A fixed allowlisted command. `arguments[0]` is the absolute executable, the rest its arguments.
        case command
        /// A root-owned item the system helper moves into its holding folder after checking it again as root.
        /// `arguments[0]` is the `SystemCleanup` it qualifies for. Undo and the grace purge also go through the helper.
        case system
        /// Nothing to do. Shown so coverage stays honest.
        case report
    }
    package let kind: Kind
    package let arguments: [String]

    package init(_ kind: Kind, _ arguments: [String] = []) {
        self.kind = kind
        self.arguments = arguments
    }
    package static let trash = Self(.trash)
    package static let report = Self(.report)
}

/// One concrete thing a rule proposes. Identified by rule and target so plans are stable across scans.
package struct TidyFinding: Identifiable, Sendable, Codable, Hashable {
    package let rule: String
    /// Absolute path of the target. Nil only for command findings with no single path (for example Docker).
    package let path: String?
    package let title: String
    /// One sentence of evidence: why the rule believes this is safe.
    package let detail: String
    /// Allocated bytes (st_blocks × 512), hard links counted once. 0 when unknown.
    package let bytes: Int64
    package let lastActivity: Date?
    /// The tool that produced it: "Codex", "Claude Code", "pytest", "Xcode", …
    package let owner: String?
    package let action: TidyAction
    /// Identity captured at discovery (for example "dev:ino:mtime_ns:ctime_ns"). The executor refuses to act if it changed.
    package let fingerprint: String
    /// What acting would give back, measured when a plan is made or right before acting. Nil until then. Not part
    /// of the plan's identity.
    package var freeable: Freeable?
    /// True for a worktree whose ignored files are all build output or installed dependencies, so Git and the
    /// project's tools can bring back everything in it.
    package var rebuilds: Bool?

    package var id: String { rule + "\u{1F}" + (path ?? action.arguments.joined(separator: " ")) }
    package var url: URL? { path.map { URL(filePath: $0) } }

    package init(
        rule: String, path: String?, title: String, detail: String, bytes: Int64, lastActivity: Date?,
        owner: String?, action: TidyAction, fingerprint: String, freeable: Freeable? = nil
    ) {
        self.rule = rule
        self.path = path
        self.title = title
        self.detail = detail
        self.bytes = bytes
        self.lastActivity = lastActivity
        self.owner = owner
        self.action = action
        self.fingerprint = fingerprint
        self.freeable = freeable
    }

    /// Reports explain disk use, including data deliberately kept. They never enter a cleanup plan.
    package var actionable: Bool { action.kind != .report }

    /// The bytes acting promises to free: the measured freeable bytes, or the apparent size without them.
    package var promised: Int64 { freeable?.bytes ?? bytes }
    /// True when it frees noticeably less than it shows, or that couldn't be measured: more than 1 % and 1 MiB.
    package var sharesSpace: Bool {
        guard let freeable else { return false }
        return !freeable.measured || freeable.bytes + max(bytes / 100, 1 << 20) < bytes
    }
}

/// Everything a rule may consult. Built once per survey.
package struct TidyContext: Sendable {
    package let home: URL
    /// The user's `$TMPDIR`, physical path (`/private/var/folders/…/T`).
    package let temporary: URL
    package let now: Date
    package let liveness: Liveness
    package let policy: TidyPolicy
    /// Folders the user chose for project discovery. Rules that look inside checkouts stay within them.
    package let projectFolders: [URL]
    /// Where surveys keep what they measured for the next survey (`SurveyCache`). Nil surveys from scratch.
    package var caches: URL?

    package init(
        home: URL, temporary: URL, now: Date, liveness: Liveness, policy: TidyPolicy, projectFolders: [URL]
    ) {
        self.home = home
        self.temporary = temporary
        self.now = now
        self.liveness = liveness
        self.policy = policy
        self.projectFolders = projectFolders
    }

    /// Hours of inactivity a rule must observe, after policy overrides.
    package func hours(for rule: some TidyRule) -> Int {
        policy.hours[rule.id] ?? rule.defaultHours
    }
}

/// A deterministic cleanup rule. Rules never act; they only find and re-check.
package protocol TidyRule: Sendable {
    /// Stable kebab-case id, for example "pytest-basetemps". Used in policy, journal and CLI.
    var id: String { get }
    var title: String { get }
    /// One plain sentence describing what qualifies.
    var summary: String { get }
    var group: TidyGroup { get }
    var safety: TidySafety { get }
    var defaultMode: TidyMode { get }
    /// Minimum idle time before something qualifies. Policy can raise or lower it.
    var defaultHours: Int { get }
    /// Hours this rule's automatically trashed items stay in Trash, when shorter than the policy's grace period.
    /// 0 empties them at the next unattended run. Nil uses the policy's.
    var graceHours: Int? { get }
    /// Folders this rule understands, whether or not it finds anything. Coverage counts bytes under these as explained.
    func territory(in context: TidyContext) -> [URL]
    /// Find candidates. Must not modify anything. Must skip protected paths (`context.policy.protects`) and live paths (`context.liveness.holder(of:)`).
    func findings(in context: TidyContext) async throws -> [TidyFinding]
    /// Re-check one finding immediately before acting. Throw `Failure` explaining why it no longer qualifies.
    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws
}

extension TidyRule {
    /// Approval to run the system helper never grants permission to choose what it removes.
    package var permitsAutomatic: Bool {
        safety.ceiling == .automatic && (self as? any TidyActionKinds)?.actions.contains(.system) != true
    }

    package var defaultMode: TidyMode { safety == .regenerable ? .automatic : .review }
    package var graceHours: Int? { nil }
}

/// The result of running every enabled rule once.
package struct TidySurvey: Sendable, Codable {
    package struct Outcome: Sendable, Codable {
        package let rule: String
        package let findings: [TidyFinding]
        /// Nil when the rule completed; otherwise why it stopped. Partial findings are discarded.
        package let problem: String?
        package let seconds: Double

        package init(rule: String, findings: [TidyFinding], problem: String?, seconds: Double) {
            self.rule = rule
            self.findings = findings
            self.problem = problem
            self.seconds = seconds
        }
    }
    package let date: Date
    package let outcomes: [Outcome]
    package let liveness: Liveness.Summary
    // Never present a saved preview made before the current file protections.
    private static let currentVersion = 2
    private let version: Int

    package init(date: Date, outcomes: [Outcome], liveness: Liveness.Summary) {
        self.date = date
        self.outcomes = outcomes
        self.liveness = liveness
        version = Self.currentVersion
    }

    package var findings: [TidyFinding] { outcomes.flatMap(\.findings) }
    package var candidates: [TidyFinding] { findings.filter(\.actionable) }
    package var bytes: Int64 { findings.reduce(0) { $0 &+ $1.bytes } }

    static let fileName = "survey.json"

    /// The last survey of every rule that the engine published, to show while a new one runs. Its findings are
    /// what was true then: acting re-checks each one.
    package static func saved(in directory: URL = TidyJournal.directory) -> TidySurvey? {
        guard let data = try? Data(contentsOf: directory.appending(path: fileName)),
            let survey = try? JSONDecoder().decode(Self.self, from: data), survey.version == currentVersion
        else { return nil }
        return survey
    }

    /// Dates keep full precision, so revalidation compares a saved finding's activity exactly.
    func save(in directory: URL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: directory.appending(path: Self.fileName), options: .atomic)
    }
}

/// An exact, ordered set of findings someone approved. The id changes if any finding or identity changes.
package struct TidyPlan: Codable, Sendable, Identifiable {
    package let id: String
    package let created: Date
    package let findings: [TidyFinding]

    package init(findings: [TidyFinding], created: Date) {
        let sorted = findings.sorted { $0.id < $1.id }
        self.findings = sorted
        self.created = created
        id = TidyPlan.digest(sorted)
    }

    static func digest(_ findings: [TidyFinding]) -> String {
        var hasher = SHA256()
        for finding in findings {
            for part in [
                finding.id, finding.fingerprint, finding.action.kind.rawValue,
                finding.action.arguments.joined(separator: "\u{1F}"),
            ] {
                hasher.update(data: Data(part.utf8) + [0])
            }
        }
        return hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// One acted-on item, persisted in the journal so Undo survives a restart.
package struct TidyEntry: Codable, Sendable, Identifiable, Hashable {
    /// The local Git state at removal. A branch can move, so keep the full commit as well.
    package struct Worktree: Codable, Sendable, Hashable {
        package let common: String
        package let head: String
        package let branch: String?

        package init(common: String, head: String, branch: String?) {
            self.common = common
            self.head = head
            self.branch = branch
        }
    }

    /// The verified GitHub identity and revision. Never store a remote URL or credentials.
    package struct Repository: Codable, Sendable, Hashable {
        package let owner: String
        package let name: String
        package let branch: String
        package let head: String

        package init(owner: String, name: String, branch: String, head: String) {
            self.owner = owner
            self.name = name
            self.branch = branch
            self.head = head
        }
    }

    package enum State: String, Codable, Sendable {
        /// In Finder Trash, restorable.
        case trashed
        /// Removed by a Git or tool command; `restore` explains how to bring it back.
        case removed
        /// Purged from Trash after the grace period.
        case purged
        /// Put back by the user.
        case restored
        /// Rebuilds itself, so MUTX deleted it for good instead of moving it to Trash. Nothing to put back.
        case deleted
        /// Approved for deleting for good, but MUTX couldn't delete all of it, for example because a locked file or a
        /// mounted volume is inside. Its space isn't back. MUTX tries again at its next launch. Nothing to put back.
        case retained
    }
    package let id: String
    package let run: String
    package let rule: String
    package let original: String
    /// Where the item went in Trash, if it was trashed. Nil for an item deleted for good.
    package let trashed: String?
    package let bytes: Int64
    package let date: Date
    package var state: State
    /// Human-readable recovery instruction for non-trash actions, for example a `git worktree add` line.
    package let restore: String?
    /// Absent on older receipts and actions other than checkout removal.
    package let worktree: Worktree?
    package let repository: Repository?
    /// Bytes acting promised to free (`TidyFinding.promised`). Absent in entries from older versions.
    package var freeable: Int64?

    package init(
        id: String, run: String, rule: String, original: String, trashed: String?, bytes: Int64, date: Date,
        state: State, restore: String?, freeable: Int64? = nil, worktree: Worktree? = nil,
        repository: Repository? = nil
    ) {
        self.id = id
        self.run = run
        self.rule = rule
        self.original = original
        self.trashed = trashed
        self.bytes = bytes
        self.date = date
        self.state = state
        self.restore = restore
        self.worktree = worktree
        self.repository = repository
        self.freeable = freeable
    }

    /// What this entry promised to free.
    package var promised: Int64 { freeable ?? bytes }
    /// What it counts toward the space cleanups gave back: nothing once put back, or while MUTX couldn't finish
    /// deleting it. Every total of reclaimed space goes through this.
    package var reclaimed: Int64 { [.restored, .retained].contains(state) ? 0 : promised }
}

package struct TidyRun: Codable, Sendable, Identifiable {
    package struct Skip: Codable, Sendable, Hashable {
        package let finding: String
        package let reason: String
        package init(finding: String, reason: String) {
            self.finding = finding
            self.reason = reason
        }
        /// The only skip of a run that found another tidy holding the lock.
        package static let busy = Self(finding: "", reason: "Another tidy is running.")
    }
    /// The data volume right before the run acted and right after.
    package struct Space: Codable, Sendable, Hashable {
        package var before: VolumeSpace
        package var after: VolumeSpace?

        package init(before: VolumeSpace, after: VolumeSpace? = nil) {
            self.before = before
            self.after = after
        }

        /// Change in free space across the run. Other programs write meanwhile, so this is what the disk did, not
        /// only what the run did.
        package var freed: Int64? { after.map { $0.free - before.free } }
    }
    /// Items an automatic run removed from Trash for good after the grace period, before acting.
    package struct Purge: Codable, Sendable, Hashable {
        package var items: Int
        /// What they promised when they were trashed.
        package var promised: Int64
        /// Change in free space across the purge.
        package var freed: Int64

        package init(items: Int, promised: Int64, freed: Int64) {
            self.items = items
            self.promised = promised
            self.freed = freed
        }
    }

    package let id: String
    package let trigger: TidyTrigger
    package let started: Date
    package var finished: Date?
    package var entries: [TidyEntry]
    package var skipped: [Skip]
    /// Absent in runs from older versions and in runs that never acted.
    package var space: Space?
    package var purge: Purge?

    package init(id: String, trigger: TidyTrigger, started: Date) {
        self.id = id
        self.trigger = trigger
        self.started = started
        entries = []
        skipped = []
    }
    package var bytes: Int64 { entries.reduce(0) { $0 &+ $1.bytes } }
    /// Bytes the run's entries promised to free.
    package var promised: Int64 { entries.reduce(0) { $0 &+ $1.promised } }
    /// The part of `promised` sitting in Trash: it comes back only when Trash is emptied.
    package var inTrash: Int64 { entries.filter { $0.state == .trashed }.reduce(0) { $0 &+ $1.promised } }
    /// The part of `promised` MUTX deleted for good right away, because it rebuilds itself.
    package var deleted: Int64 { entries.filter { $0.state == .deleted }.reduce(0) { $0 &+ $1.promised } }
    /// Entries approved for deleting for good that MUTX couldn't delete completely. Not counted in `deleted`.
    package var retained: Int { entries.count { $0.state == .retained } }
    /// True when the run did nothing because another tidy held the lock.
    package var busy: Bool { entries.isEmpty && skipped == [.busy] }
}
