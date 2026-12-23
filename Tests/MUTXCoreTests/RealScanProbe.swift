import Foundation
import Testing

@testable import MUTXCore

/// Off unless `MUTX_REAL_SCAN` names project folders, separated by colons. Runs the cleanup panel's survey on this Mac
/// and prints what each level finds. Reads only: it never makes an executor.
@Suite(.attended) struct RealScanProbe {
    static let folders = ProcessInfo.processInfo.environment["MUTX_REAL_SCAN"]

    @Test(.enabled(if: folders != nil), .timeLimit(.minutes(10))) func levels() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        let roots = (Self.folders ?? "").split(separator: ":").map { URL(filePath: String($0)) }
        var context = await TidyEngine.context(bollard: false, projectFolders: roots)
        context.caches = FileManager.default.temporaryDirectory.appending(path: "mutx-real-scan")
        for pass in 1...2 {
            let started = Date()
            let result = await NukeLevel.moab.survey(context)
            let seconds = Date().timeIntervalSince(started)
            print(String(format: "SCAN pass=%d %.1fs", pass, seconds))
            for outcome in result.survey.outcomes.sorted(by: { $0.seconds > $1.seconds }).prefix(12) {
                print(
                    String(format: "RULE pass=%d %6.1fs %4d ", pass, outcome.seconds, outcome.findings.count)
                        + outcome.rule)
            }
            guard pass == 2 else { continue }
            for outcome in result.survey.outcomes where outcome.problem != nil {
                print("PROBLEM", outcome.rule, outcome.problem ?? "")
            }
            for level in NukeLevel.allCases {
                let plan = NukePlan(
                    level: level, survey: result.survey, policy: context.policy, inventory: result)
                let found = await TidyEngine.freeable(plan.findings, seconds: 20, budget: 60)
                let good = found.filter { TidyEngine.removesForGood($0, policy: context.policy) }
                func gb(_ items: [TidyFinding]) -> Double {
                    Double(items.reduce(0) { $0 + $1.promised }) / 1e9
                }
                print(
                    String(
                        format: "LEVEL %d items=%d apparent=%.1f frees=%.1f forGood=%.1f", level.rawValue,
                        found.count, Double(plan.bytes) / 1e9, gb(found), gb(good)))
                for (rule, items) in Dictionary(grouping: found, by: \.rule).sorted(by: {
                    gb($0.value) > gb($1.value)
                }) {
                    print(String(format: "  %6.2f %5d ", gb(items), items.count) + rule)
                }
            }
            let kept = result.survey.outcomes.flatMap(\.findings).filter { $0.rule == "worktree-report" }
            for (reasons, items) in Dictionary(
                grouping: kept, by: { $0.action.arguments.joined(separator: ",") })
            {
                print("KEPT", items.count, reasons, items.first?.detail ?? "")
            }
        }
    }

    /// Why each worktree stays, and what keeps a removable one out of the purge folder.
    @Test(.enabled(if: folders != nil), .timeLimit(.minutes(5))) func worktrees() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        let roots = (Self.folders ?? "").split(separator: ":").map { URL(filePath: String($0)) }
        let context = await TidyEngine.context(bollard: false, projectFolders: roots)
        let census = try await WorktreeCensus.survey(context)
        print(
            "CENSUS records=\(census.records.count) skipped=\(census.skipped) orphans=\(census.orphans.count)")
        var tally = [String: (Int, Int64)]()
        func count(_ key: String, _ record: WorktreeRecord) {
            tally[key, default: (0, 0)].0 += 1
            tally[key, default: (0, 0)].1 += record.bytes
        }
        for record in census.records {
            let holds = worktreeHolds(record, context, shared: WorktreeCensus.sharedTemporary)
                .filter { $0.kind != .unattributed }
            let quiet = context.now.timeIntervalSince(record.lastActivity ?? context.now)
            if let hold = holds.first {
                count("HOLD \(hold.kind)", record)
            } else if quiet < 3600 {
                count("RECENT", record)
            } else if IgnoredFiles.onlyOutputs(record.rebuildable, in: record.path) {
                count("FREE for good", record)
            } else {
                count("FREE to Trash", record)
                for item in record.rebuildable where !IgnoredFiles.onlyOutputs([item], in: record.path) {
                    let parts = item.split(separator: "/")
                    count("  not an output: \(parts.last ?? "")", record)
                }
            }
        }
        for (key, value) in tally.sorted(by: { $0.value.1 > $1.value.1 }).prefix(45) {
            print(String(format: "TREE %4d %6.2f ", value.0, Double(value.1) / 1e9) + key)
        }
    }
}
