import Foundation
import MUTXCore

extension Tidier {
    /// Only the journal and file identities are read. In particular, never interpret the free-form restore
    /// string on a legacy receipt or open the project to infer a command.
    func recovery(_ id: String? = nil) async -> HeadlessReport {
        let history = await environment.runs()
        let runs: [TidyRun]
        if let id {
            runs = history.filter { $0.id == id }
            guard !runs.isEmpty else { return .failure("There’s no run \(id).") }
            guard runs.count == 1 else {
                return .failure("More than one run has that id.", code: HeadlessReport.refused)
            }
        } else {
            runs = history.filter { run in
                run.entries.contains { [.trashed, .purged, .deleted, .retained].contains($0.state) }
            }
        }
        let available = await environment.undoable(runs.flatMap(\.entries).filter { $0.state == .trashed })
        var lines = [String]()
        var rows = [[String: Any]]()
        for run in runs {
            lines.append("Run \(run.id) · \(Self.stamp(run.started)) · \(run.trigger.rawValue)")
            let entries = run.entries.map { entry -> [String: Any] in
                let ready = entry.state == .trashed && available.contains(entry.id)
                let system = entry.state == .trashed && entry.held
                // Pathless vendor actions record their arguments as the original. Never return them as a path.
                let path = entry.state == .removed ? nil : entry.original
                let recreate = Self.recreation(entry)
                var guidance = Self.recoveryGuidance(entry, ready: ready)
                if !ready, let recreate { guidance += " " + recreate.steps.joined(separator: " ") }
                let undo = ready ? ["mutx", "--undo", run.id, "--entry", entry.id] : nil
                lines.append("  \(entry.id)\t\(entry.state.rawValue)\t\(entry.rule)\t\(path ?? "—")")
                if let repo = entry.repository {
                    lines.append("    GitHub \(repo.owner)/\(repo.name) · \(repo.branch) · \(repo.head)")
                } else if let tree = entry.worktree {
                    lines.append("    Git \(tree.common) · \(tree.branch ?? "detached") · \(tree.head)")
                }
                lines.append("    " + guidance)
                if let undo { lines.append("    " + undo.joined(separator: " ")) }
                return [
                    "id": entry.id, "rule": entry.rule, "path": path ?? NSNull(),
                    "state": entry.state.rawValue, "bytes": entry.bytes,
                    "undoable": system ? NSNull() : ready as Any, "undo": undo.map { $0 as Any } ?? NSNull(),
                    "guidance": guidance,
                    "recreate": recreate.map { plan -> Any in
                        ["kind": plan.kind, "steps": plan.steps] as [String: Any]
                    } ?? NSNull(),
                    "repository": entry.repository.map { repo -> Any in
                        ["owner": repo.owner, "name": repo.name, "branch": repo.branch, "head": repo.head]
                    } ?? NSNull(),
                    "worktree": entry.worktree.map { tree -> Any in
                        ["common": tree.common, "branch": tree.branch ?? NSNull(), "head": tree.head]
                            as [String: Any]
                    } ?? NSNull(),
                ]
            }
            rows.append([
                "run": run.id, "trigger": run.trigger.rawValue, "started": Self.stamp(run.started),
                "finished": run.finished.map(Self.stamp) ?? NSNull(), "entries": entries,
            ])
        }
        let empty = runs.allSatisfy(\.entries.isEmpty)
        if empty { lines.append("No cleanup receipts to recover.") }
        return HeadlessReport(
            code: empty ? HeadlessReport.nothing : HeadlessReport.done, object: ["runs": rows],
            text: lines.joined(separator: "\n"))
    }

    private static func recoveryGuidance(_ entry: TidyEntry, ready: Bool) -> String {
        if ready { return "Undo can put this item back. MUTX will check it again first." }
        switch entry.state {
        case .restored: return "Already put back."
        case .removed: return "This action has no Trash copy."
        case .deleted: return "MUTX deleted this for good because it can be recreated. It has no Trash copy."
        case .retained:
            return
                "MUTX started deleting this for good because it can be recreated, but couldn’t finish. It has no Trash copy. MUTX tries again next launch."
        case .trashed where entry.held: return "The system helper checks availability when you request Undo."
        case .trashed, .purged: break
        }
        return entry.state == .purged
            ? "MUTX emptied this item from Trash."
            : "Local Undo is unavailable. Check Trash and the original location."
    }

    /// Fixed instructions for a missing Trash copy. No action is executed and the receipt supplies no code.
    private static func recreation(_ entry: TidyEntry) -> (kind: String, steps: [String])? {
        guard [.trashed, .purged, .deleted, .retained].contains(entry.state) else { return nil }
        if entry.repository != nil {
            return (
                "github-checkout",
                [
                    "Clone the recorded GitHub repository into an empty folder.",
                    "Check that the recorded commit is available. If the branch moved, use the recorded commit.",
                ]
            )
        }
        if let tree = entry.worktree {
            let checkout =
                tree.branch == nil
                ? "Create a detached worktree at that commit in an empty location."
                : "Create a linked worktree in an empty location. Use the branch only if it still points to that commit and is free. Otherwise use the commit directly."
            return (
                "linked-worktree",
                [
                    "Verify that the local repository in the receipt still contains the recorded commit.",
                    checkout,
                ]
            )
        }
        switch entry.rule {
        case "developer-outputs":
            let step =
                DeveloperSweep.rebuild(entry.original)
                ?? "Use the project’s documented build or dependency installation process."
            return (
                "developer-output", ["Check that the original project and build inputs are available.", step]
            )
        case "developer-caches", "browser-caches":
            let step =
                DeveloperSweep.cacheRecovery(entry.original)
                ?? "The owning tool can refill this cache during normal use. Downloads may need a connection."
            return ("cache", [step])
        case "tool-build-caches", "tool-download-caches", "download-caches", "npx-cache", "homebrew-cache":
            return (
                "cache",
                ["The owning tool can refill this cache during normal use. Downloads may need a connection."]
            )
        case "idle-dependencies":
            return (
                "dependencies",
                ["Reinstall from the project’s lockfile. Manually installed packages may be missing."]
            )
        case "idle-build-outputs", "build-caches":
            return ("build-output", ["The next project build recreates this output."])
        default: return nil
        }
    }
}
