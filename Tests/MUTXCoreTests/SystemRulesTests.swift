import Darwin
import Foundation
import MUTXSystem
import Testing

@testable import MUTXCore

/// System rules and the executor's helper-backed path, against a fake helper. Nothing runs as root.
@Suite(.attended) struct SystemRulesTests {
    final class FakeHelper: SystemHelping, @unchecked Sendable {
        private let lock = NSLock()
        private var state = State()
        struct State {
            var available = true
            var candidates: [SystemCandidate] = []
            var measurements: [SystemMeasurement] = []
            var refusal: String?
            var holds: [SystemHoldRequest] = []
            var restored: [String] = []
            var purged: [(String, Int)] = []
        }

        func update(_ change: (inout State) -> Void) { lock.withLock { change(&state) } }
        var current: State { lock.withLock { state } }

        var available: Bool { current.available }
        func measure() async throws -> [SystemMeasurement] { current.measurements }
        func candidates() async throws -> [SystemCandidate] { current.candidates }
        func hold(_ request: SystemHoldRequest) async throws -> SystemHeldItem {
            if let refusal = current.refusal { throw SystemRefusal(refusal) }
            update { $0.holds.append(request) }
            return SystemHeldItem(
                id: request.id, run: request.run, cleanup: request.cleanup, original: request.path,
                held: SystemRoots.heldFolder + "/\(request.run)/\(request.id)/"
                    + (request.path as NSString).lastPathComponent,
                bytes: 4096, date: Date(), state: .held, device: 1, inode: 2, parentDevice: 3, parentInode: 4)
        }
        func restore(_ id: String) async throws { update { $0.restored.append(id) } }
        func purge(_ id: String, graceHours: Int) async throws { update { $0.purged.append((id, graceHours)) } }
        func held() async throws -> [SystemHeldItem] { [] }
        func purgePageCache() async throws {}
    }

    /// A stand-in /Applications holding one installer the helper would offer.
    final class Fixture: Sendable {
        let tidy: TidyFixture
        let helper = FakeHelper()
        let installer: URL
        let roots: SystemRoots

        init() throws {
            tidy = try TidyFixture()
            installer = try tidy.folder("Applications/Install macOS Sonoma.app")
            var roots = SystemRoots()
            roots.applications = tidy.root.appending(path: "Applications").path
            roots.owner = getuid()
            self.roots = roots
            let installer = installer
            helper.update {
                $0.candidates = [
                    SystemCandidate(
                        cleanup: .installer, path: installer.path, bytes: 4096,
                        newest: Date().addingTimeInterval(-90 * 86400),
                        fingerprint: (try? Fingerprint.of(installer)) ?? "", detail: "An old installer."),
                    SystemCandidate(
                        cleanup: .libraryCache, path: "/Library/Caches/org.example", bytes: 1,
                        newest: .distantPast,
                        fingerprint: "1:2:3:4", detail: "A cache."),
                ]
            }
        }

        var rule: SystemCleanupRule {
            var rule = SystemCleanupRule(cleanup: .installer)
            let helper = helper
            rule.helper = { helper }
            rule.roots = roots
            rule.selected = { nil }
            return rule
        }

        func context(holders: [Liveness.Holder] = [], policy: TidyPolicy? = nil) -> TidyContext {
            // A distinct moment per context, so the rules' shared survey memo never mixes fixtures.
            TidyContext(
                home: tidy.home, temporary: tidy.root,
                now: Date().addingTimeInterval(Double.random(in: 0..<1_000_000)),
                liveness: Liveness(holders: holders, programs: [], complete: true),
                policy: policy ?? tidy.policy,
                projectFolders: [])
        }

        func executor() -> TidyExecutor {
            var executor = TidyExecutor(rules: [rule], directory: tidy.support, helper: helper)
            executor.census = { _ in Liveness(holders: [], programs: [], complete: true) }
            return executor
        }
    }

    @Test func systemActionsRequireReviewEvenForOldExplicitAutomaticPolicies() {
        var policy = TidyPolicy()
        policy.automatic = true
        let rules = TidyEngine.systemRules.compactMap { $0 as? SystemCleanupRule }
        #expect(!rules.isEmpty)
        for rule in rules {
            policy.modes[rule.id] = .automatic
            policy.consented.append(rule.id)
            #expect(!rule.permitsAutomatic)
            #expect(policy.mode(for: rule) == .review)
            #expect(policy.unattendedMode(for: rule) == .review)
            policy.modes[rule.id] = .off
            #expect(policy.mode(for: rule) == .off)
        }
    }

    @Test func systemRulesFindNothingWhileTheHelperIsOff() async throws {
        let f = try Fixture()
        f.helper.update { $0.available = false }
        #expect(try await f.rule.findings(in: f.context()).isEmpty)
        var areas = SystemAreasRule()
        let helper = f.helper
        areas.helper = { helper }
        #expect(try await areas.findings(in: f.context()).isEmpty)
    }

    @Test func helperCandidatesBecomeReviewFindingsUnlessTheUserProtectsOrUsesThem() async throws {
        let f = try Fixture()
        let rule = f.rule
        #expect(rule.defaultMode == .review && rule.safety == .recoverable && rule.group == .system)
        #expect(rule.territory(in: f.context()).map(\.path) == [f.installer.path])
        let found = try await rule.findings(in: f.context())
        let finding = try #require(found.first)
        #expect(found.count == 1 && finding.path == f.installer.path && finding.rule == "system-installers")
        #expect(finding.action == TidyAction(.system, ["installer"]) && finding.title == "Install macOS Sonoma")

        var policy = f.tidy.policy
        policy.protect(f.installer)
        #expect(try await rule.findings(in: f.context(policy: policy)).isEmpty)
        let holder = Liveness.Holder(pid: 7, name: "Installer", path: f.installer.path + "/Contents")
        #expect(try await rule.findings(in: f.context(holders: [holder])).isEmpty)
        var selected = rule
        selected.selected = { f.installer.path + "/Contents/Developer" }
        #expect(try await selected.findings(in: f.context()).isEmpty)

        let cache = SystemCleanupRule(cleanup: .libraryCache)
        #expect(cache.defaultMode == .review && cache.safety == .regenerable)
    }

    @Test func areasAreReportedForCoverageOnly() async throws {
        let f = try Fixture()
        f.helper.update {
            $0.measurements = [
                SystemMeasurement(
                    area: "var-log", title: "System logs", path: "/private/var/log", bytes: 1 << 30,
                    complete: true),
                SystemMeasurement(
                    area: "other-accounts-temporary", title: "Other accounts’ temporary folders",
                    path: "/private/var/folders", bytes: 5, complete: false, count: 3),
            ]
        }
        var rule = SystemAreasRule()
        let helper = f.helper
        rule.helper = { helper }
        let found = try await rule.findings(in: f.context())
        #expect(found.map(\.action.kind) == [.report, .report])
        #expect(found.map(\.bytes) == [1 << 30, 5])
        #expect(found[1].detail.contains("couldn’t be read") && found[1].detail.contains("3 folders"))
    }

    @Test func approvingHoldsThroughTheHelperAndUndoAndPurgeGoBackThroughIt() async throws {
        let f = try Fixture()
        let finding = try #require(try await f.rule.findings(in: f.context()).first)
        let executor = f.executor()
        let run = await executor.apply(
            TidyPlan(findings: [finding], created: Date()), trigger: .manual, context: f.context())
        #expect(run.skipped.isEmpty)
        let entry = try #require(run.entries.first)
        #expect(entry.state == .trashed && entry.held && entry.original == f.installer.path)
        let request = try #require(f.helper.current.holds.first)
        #expect(request.id == entry.id && request.run == run.id && request.cleanup == .installer)
        #expect(request.fingerprint == finding.fingerprint && request.hours == 720)

        // Undo asks the helper by id and records a correction, like any other put-back item.
        #expect(await executor.restore([entry]).isEmpty)
        #expect(f.helper.current.restored == [entry.id])
        let journal = TidyJournal(directory: f.tidy.support, helper: f.helper)
        #expect(await journal.runs().first?.entries.first?.state == .restored)
        #expect(TidyPolicy.load(from: executor.policyFile).corrections["system-installers"]?.count == 1)
        #expect(await !journal.redoable([entry.id]))

        // A held item is purged after the grace period whoever approved it, even with automatic tidying off.
        let fresh = try #require(try await f.rule.findings(in: f.context()).first)
        let second = await executor.apply(
            TidyPlan(findings: [fresh], created: Date()), trigger: .manual, context: f.context())
        let held = try #require(second.entries.first)
        #expect(await journal.purge(graceHours: 72, now: Date().addingTimeInterval(3600)) == (0, 0))
        #expect(
            await journal.purge(graceHours: 72, now: Date().addingTimeInterval(73 * 3600), heldOnly: true)
                == (1, 4096))
        #expect(f.helper.current.purged.map(\.0) == [held.id] && f.helper.current.purged.first?.1 == 72)
        #expect(await journal.runs().first { $0.id == second.id }?.entries.first?.state == .purged)
    }

    @Test func aHelperRefusalChangesNothingAndIsNotAFailure() async throws {
        let f = try Fixture()
        f.helper.update { $0.refusal = "Something inside it changed in the last 30 days." }
        let finding = try #require(try await f.rule.findings(in: f.context()).first)
        let run = await f.executor().apply(
            TidyPlan(findings: [finding], created: Date()), trigger: .manual, context: f.context())
        #expect(run.entries.isEmpty)
        #expect(run.skipped.map(\.reason) == ["Something inside it changed in the last 30 days."])
        #expect(await TidyJournal(directory: f.tidy.support).failures(of: run.id).isEmpty)
    }

    @Test func systemFindingsRefuseAnotherFolderAKindOrAChange() async throws {
        let f = try Fixture()
        let finding = try #require(try await f.rule.findings(in: f.context()).first)
        let elsewhere = try f.tidy.folder("Elsewhere/Install macOS Sonoma.app")
        let moved = TidyFinding(
            rule: finding.rule, path: elsewhere.path, title: finding.title, detail: finding.detail,
            bytes: finding.bytes, lastActivity: finding.lastActivity, owner: finding.owner,
            action: finding.action,
            fingerprint: try Fingerprint.of(elsewhere))
        let trash = TidyFinding(
            rule: finding.rule, path: finding.path, title: finding.title, detail: finding.detail,
            bytes: finding.bytes, lastActivity: finding.lastActivity, owner: finding.owner, action: .trash,
            fingerprint: finding.fingerprint)
        let run = await f.executor().apply(
            TidyPlan(findings: [moved, trash], created: Date()), trigger: .manual, context: f.context())
        #expect(run.entries.isEmpty && run.skipped.count == 2)
        #expect(f.helper.current.holds.isEmpty)

        _ = try f.tidy.file("Applications/Install macOS Sonoma.app/new")
        let changed = await f.executor().apply(
            TidyPlan(findings: [finding], created: Date()), trigger: .manual, context: f.context())
        #expect(changed.skipped.map(\.reason) == ["It changed after MUTX found it."])
        #expect(f.helper.current.holds.isEmpty)
    }

    @Test func policyMarkersAreLeftToTheHelperForFoldersTheUserCantRead() throws {
        let f = try Fixture()
        _ = try f.tidy.file("Applications/Install macOS Sonoma.app/.mutx-keep")
        #expect(f.tidy.policy.protects(f.installer))
        #expect(!f.tidy.policy.protects(f.installer, checkingMarkers: false))
        #expect(f.context().systemBlocker(for: f.installer) == nil)
    }
}
