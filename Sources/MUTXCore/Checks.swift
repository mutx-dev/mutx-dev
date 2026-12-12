import Foundation
import os

package struct Check: Identifiable, Sendable {
    package let id = UUID()
    package var indices: [Int]
    package let tree: String
    package let status: Int32
    package let duration: TimeInterval
    package let date: Date
    package let log: String
    package var passed: Bool { status == 0 }
}

package struct Evidence: Sendable {
    package let command: String
    package let preview: Preview
    package var signature: [String] { preview.signature }
    package let combined: Check
    package var comparisons: [Check]
    package var alternatives: [Check] = []
    package var complete: Bool

    package init(preview: Preview, command: String, combined: Check) {
        self.command = command
        self.preview = preview
        self.combined = combined
        self.comparisons = []
        self.complete = false
    }

    package struct Option: Identifiable {
        package let id: Int
        package let indices: [Int]
        package let check: Check?
    }

    package var options: [Option] {
        guard case .pair(let i, let j) = diagnosis else { return [] }
        return [i, j].map { excluded in
            let keep = preview.snapshots.indices.filter { $0 != excluded }
            let check = (comparisons + alternatives).first { $0.indices == keep }
            return Option(id: excluded, indices: keep, check: check)
        }
    }

    /// The new selection must still be the exact subset that ran. A watcher
    /// might have observed a new revision between choosing and loading it.
    package func adopting(_ check: Check, in current: Preview) -> Evidence? {
        guard check.passed, options.contains(where: { $0.check?.id == check.id }),
            preview.base == current.base, current.merge.isClean, current.merge.tree == check.tree
        else { return nil }
        let tested = check.indices.map { preview.snapshots[$0] }
        guard tested.map(\.input) == current.snapshots.map(\.input),
            tested.map(\.tree) == current.snapshots.map(\.tree)
        else { return nil }
        var result = check
        result.indices = Array(current.snapshots.indices)
        return Evidence(preview: current, command: command, combined: result)
    }

    package enum Diagnosis: Equatable, Sendable {
        case passed
        case failed
        case base
        case individual(Int)
        case pair(Int, Int)
        case group
    }

    package var diagnosis: Diagnosis {
        if combined.passed { return .passed }
        if let failed = comparisons.first(where: { !$0.passed }) {
            switch failed.indices.count {
            case 0: return .base
            case 1: return .individual(failed.indices[0])
            default: return .pair(failed.indices[0], failed.indices[1])
            }
        }
        guard complete else { return .failed }
        let all = combined.indices
        if all.count == 2 { return .pair(all[0], all[1]) }
        if all.count == 1 { return .individual(all[0]) }
        return .group
    }
}

package final class CheckLog: Sendable {
    private struct Storage {
        var data = Data()
        var truncated = false
    }
    private let storage = OSAllocatedUnfairLock(initialState: Storage())
    private let limit = 128 * 1024

    package init() {}

    func append(_ chunk: Data) {
        storage.withLock { state in
            if state.data.count + chunk.count > limit {
                state.truncated = true
                state.data = Data(state.data.suffix(max(0, limit / 2 - chunk.count)))
            }
            state.data.append(chunk.suffix(limit))
        }
    }

    package var text: String {
        let copy = storage.withLock { $0 }
        let value = String(decoding: copy.data, as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{1B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        return (copy.truncated ? "… Earlier output omitted …\n" : "") + value
    }
}

extension Preview {
    package var signature: [String] {
        [base.id, base.head, merge.tree]
            + snapshots.flatMap {
                [$0.id, $0.source.head, $0.tree, $0.input.edits ? "edits" : "commit"]
            }
    }

    /// The full combination is already known. Avoid running it twice.
    package var comparisonPlan: [[Int]] {
        let indices = Array(snapshots.indices)
        guard (1...6).contains(indices.count) else { return [] }
        var plan: [[Int]] = [[]]
        if indices.count > 1 { plan += indices.map { [$0] } }
        if indices.count > 2 {
            for i in indices {
                for j in indices where j > i { plan.append([i, j]) }
            }
        }
        return plan
    }

    package func check(
        command: String, indices: [Int]? = nil, log: CheckLog = CheckLog(), timeout: TimeInterval = 600
    ) async throws -> Check {
        guard merge.isClean else { throw Failure("Choose a combination without Git conflicts before testing.") }
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure("Enter a command to run in the temporary copy.")
        }
        let selected = indices ?? Array(snapshots.indices)
        guard selected.allSatisfy(snapshots.indices.contains), Set(selected).count == selected.count else {
            throw Failure("This selection is no longer available.")
        }
        let candidate: Merge
        if selected == Array(snapshots.indices) {
            candidate = merge
        } else {
            candidate = try await workspace.combine(base: base, snapshots: selected.map { snapshots[$0] })
        }
        guard candidate.isClean else {
            throw Failure("Those branches conflict without the other changes. Comparison stopped.")
        }

        // Each run gets a new directory. No .git, remote, user index, previous
        // build products or implicit environment from the original checkout.
        let scratch = try Scratch()
        defer { withExtendedLifetime(scratch) {} }
        let directory = scratch.url
        var checkout = workspace.git
        let index = workspace.scratch.url.appendingPathComponent("check-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: index) }
        checkout.extra["GIT_INDEX_FILE"] = index.path
        try await checkout.text("read-tree", candidate.tree)
        try await checkout.text("checkout-index", "--all", "--prefix=\(directory.path)/")
        try Task.checkCancellation()
        let start = ProcessInfo.processInfo.systemUptime
        let environment = [
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory(), "USER": NSUserName(), "TMPDIR": NSTemporaryDirectory(),
            "LANG": "en_US.UTF-8", "TERM": "dumb", "NO_COLOR": "1",
            "GIT_CEILING_DIRECTORIES": directory.deletingLastPathComponent().path,
        ]
        let result = try await Command.run(
            "/bin/zsh", ["-f", "-o", "pipefail", "-c", command], in: directory, environment: environment,
            timeout: timeout, limit: 0, onOutput: { log.append($0) }
        )
        return Check(
            indices: selected, tree: candidate.tree, status: result.status,
            duration: ProcessInfo.processInfo.systemUptime - start, date: Date(), log: log.text
        )
    }

    package func report(evidence: Evidence? = nil, includeCommand: Bool = false) -> String {
        func label(_ name: String) -> String {
            name.unicodeScalars.map { scalar in
                CharacterSet.controlCharacters.contains(scalar) || scalar == "\u{60}" ? "�" : String(scalar)
            }.joined()
        }
        let tick = "\u{60}"
        func code(_ name: String) -> String { tick + label(name) + tick }
        var lines = [
            "# MUTX · \(code(repository.name))", "", "Base \(code(base.name)) at \(code(base.head))", "",
            "## Inputs in merge order", "",
        ]
        for (i, snapshot) in snapshots.enumerated() {
            let count = snapshot.localCount
            let local =
                snapshot.input.edits
                ? "\(count) local " + (count == 1 ? "change" : "changes") : "committed files only"
            let omitted = snapshot.untracked.count - snapshot.input.newFiles.count
            let excluded = "\(omitted) new " + (omitted == 1 ? "file" : "files") + " excluded"
            let scope = omitted > 0 ? "\(local), \(excluded)" : local
            lines.append("\(i + 1). \(code(snapshot.source.name)) at \(code(snapshot.source.head)) · \(scope)")
            lines.append("   - Tree \(code(snapshot.tree))")
            for path in snapshot.input.newFiles.sorted() {
                lines.append("   - Included new file \(code(path))")
            }
        }
        if let index = merge.stoppedAt {
            lines += [
                "", "Git stopped at \(code(snapshots[index].source.name)). Later inputs were not merged.",
            ]
            lines += merge.conflicts.map { "- Conflict in \(code($0))" }
        } else {
            let count = changes.count
            let amount = "\(count) changed " + (count == 1 ? "file" : "files")
            lines += [
                "", "Git merged cleanly · \(amount) · +\(added) −\(removed)",
                "Combined tree \(code(merge.tree))",
            ]
        }
        if shared > 0 {
            lines += ["", "## Shared paths", ""]
            for file in files.filter({ $0.contributors.count > 1 }).prefix(50) {
                lines.append(
                    "- \(code(file.path)) · "
                        + file.contributors.map { code(snapshots[$0].source.name) }.joined(separator: ", "))
            }
            if shared > 50 { lines.append("- Plus \(shared - 50) other shared paths") }
        }
        lines += ["", "## Local checks", ""]
        if let evidence, evidence.signature == signature {
            switch evidence.diagnosis {
            case .pair(let i, let j):
                let branches = [i, j].map { code(snapshots[$0].source.name) }.joined(separator: " and ")
                lines += ["\(branches) passed separately and failed together.", ""]
            case .individual(let i):
                lines += [
                    "The base passed. Adding \(code(snapshots[i].source.name)) was enough for the check to fail.",
                    "",
                ]
            case .base:
                lines += ["The check also failed on the base commit.", ""]
            case .group:
                lines += [
                    "The check passed on the base, individual inputs and pairs. The full combination failed.",
                    "",
                ]
            default: break
            }
            if includeCommand { lines += ["Command \(code(evidence.command))", ""] }
            for check in [evidence.combined] + evidence.comparisons + evidence.alternatives {
                let names = check.indices.map { code(snapshots[$0].source.name) }.joined(separator: " + ")
                let name =
                    check.id == evidence.combined.id
                    ? "Combined" : (check.indices.isEmpty ? "Base only" : names)
                let result = check.passed ? "PASS" : "FAIL (exit \(check.status))"
                lines.append("- \(name) · \(result) · \(code(check.tree)) · \(check.date.ISO8601Format())")
            }
            lines.append("")
            lines.append(
                "Checks ran in fresh copies without Git metadata, installed dependencies or ignored files.")
        } else {
            lines.append("No check recorded for this combination.")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
