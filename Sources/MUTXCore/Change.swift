import Foundation

package struct Change: Sendable, Hashable, Identifiable {
    package let path: String
    package let kind: String
    package let added: Int
    package let removed: Int
    package let binary: Bool
    package let submodule: Bool
    package let revision: String
    package var id: String { path }
    package var name: String { (path as NSString).lastPathComponent }
    package var directory: String { (path as NSString).deletingLastPathComponent }
}

extension Git {
    func changes(from: String, to: String) async throws -> [Change] {
        let fields = try await fields([
            "--attr-source=\(to)", "diff", "--ignore-submodules=none", "--no-ext-diff", "--no-textconv",
            "--no-renames",
            "--raw", "--no-abbrev", "--numstat", "-z", from, to, "--",
        ])
        var result = [Change]()
        // With --no-renames each raw record has two NUL fields, followed by
        // one numstat record per file. Newlines and tabs in paths are literal.
        guard fields.count.isMultiple(of: 3) else { throw Failure("Git returned an incomplete file list.") }
        let count = fields.count / 3
        for index in 0..<count {
            let header = fields[index * 2].split(separator: " ")
            let path = fields[index * 2 + 1]
            let stats = fields[count * 2 + index].split(
                separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard header.count == 5, stats.count == 3, stats[2] == path else {
                throw Failure("Git could not match the changes to their files.")
            }
            result.append(
                Change(
                    path: path, kind: String(header[4]), added: Int(stats[0]) ?? 0, removed: Int(stats[1]) ?? 0,
                    binary: stats[0] == "-", submodule: header[0] == ":160000" || header[1] == "160000",
                    revision: fields[index * 2]
                ))
        }
        return result
    }
}

package struct FileReview: Sendable, Identifiable {
    package let path: String
    package let change: Change?
    package let contributors: [Int]
    package let conflict: Bool
    package var id: String { path }
    package var name: String { (path as NSString).lastPathComponent }
    package var directory: String { (path as NSString).deletingLastPathComponent }
}

package struct Patch: Sendable {
    package let text: String
    package let truncated: Bool
    package let binary: Bool
    package let lines: [DiffLine]

    init(text: String, truncated: Bool, binary: Bool, incoming: String? = nil) {
        let limit = 2_500
        let rows = binary ? [] : Self.parse(text, limit: limit + 1, incoming: incoming)
        self.text = text
        self.truncated = truncated || rows.count > limit
        self.binary = binary
        self.lines = Array(rows.prefix(limit))
    }
}

extension Git {
    func patch(from: String, to: String, path: String, binary: Bool, context: Int, incoming: String? = nil)
        async throws -> Patch
    {
        let result = try await run(
            [
                "--attr-source=\(to)", "diff", "--ignore-submodules=none", "--no-color", "--no-ext-diff",
                "--no-textconv",
                "--no-renames", "--unified=\(context)", from, to, "--", path,
            ],
            limit: 256 * 1024
        )
        return Patch(
            text: String(decoding: result.out, as: UTF8.self), truncated: result.truncated, binary: binary,
            incoming: incoming)
    }
}

package struct Preview: Sendable {
    package let base: Source
    package let snapshots: [Snapshot]
    package let merge: Merge
    package let files: [FileReview]
    package let baseTree: String
    let workspace: Workspace

    package var repository: Repository { workspace.repository }
    package var shared: Int { files.filter { $0.contributors.count > 1 }.count }
    package var changes: [Change] { files.compactMap(\.change) }
    package var added: Int { changes.reduce(0) { $0 + $1.added } }
    package var removed: Int { changes.reduce(0) { $0 + $1.removed } }
    package var omitted: Int { snapshots.reduce(0) { $0 + $1.untracked.count - $1.input.newFiles.count } }

    package static func make(repository: Repository, base: Source, inputs: [Input]) async throws -> Preview {
        guard Set(inputs.map(\.id)).count == inputs.count else {
            throw Failure("A branch can appear only once in a rehearsal.")
        }
        let workspace = try await Workspace(repository)
        let baseTree = try await workspace.git.text("rev-parse", "\(base.head)^{tree}")
        // Snapshot independent indexes concurrently. Only the merge itself is ordered.
        let snapshots = try await withThrowingTaskGroup(of: (Int, Snapshot).self) { tasks in
            var captures = [(Int, Snapshot)]()
            for (index, input) in inputs.enumerated() {
                if index >= 3, let ready = try await tasks.next() { captures.append(ready) }
                tasks.addTask { (index, try await workspace.capture(input, base: base)) }
            }
            for try await ready in tasks { captures.append(ready) }
            return captures.sorted { $0.0 < $1.0 }.map(\.1)
        }
        let merge = try await workspace.combine(base: base, snapshots: snapshots)
        let changes = try await workspace.git.changes(from: base.head, to: merge.tree)
        var combined = [String: Change]()
        var authors = [String: [Int]]()
        for change in changes { combined[change.path] = change }
        for (index, snapshot) in snapshots.enumerated() {
            for change in snapshot.changes { authors[change.path, default: []].append(index) }
        }
        let conflict = Set(merge.conflicts)
        let paths = Set(combined.keys).union(authors.keys).union(conflict)
        let files = paths.map { path in
            FileReview(
                path: path, change: combined[path], contributors: authors[path] ?? [],
                conflict: conflict.contains(path))
        }.sorted { lhs, rhs in
            if lhs.conflict != rhs.conflict { return lhs.conflict }
            if (lhs.change == nil) != (rhs.change == nil) { return rhs.change == nil }
            if lhs.contributors.count != rhs.contributors.count {
                return lhs.contributors.count > rhs.contributors.count
            }
            return lhs.path < rhs.path
        }
        return Preview(
            base: base, snapshots: snapshots, merge: merge, files: files, baseTree: baseTree,
            workspace: workspace)
    }

    package func patch(for path: String, contributor: Int? = nil, context: Int = 4) async throws -> Patch {
        guard let file = files.first(where: { $0.path == path }) else {
            throw Failure("Choose a file in this preview.")
        }
        var from = base.head
        var to = merge.tree
        var binary = file.change?.binary == true
        if let index = contributor, snapshots.indices.contains(index) {
            let snapshot = snapshots[index]
            from = snapshot.ancestor
            to = snapshot.tree
            binary = snapshot.changes.first { $0.path == path }?.binary == true
        }
        let incoming =
            contributor == nil && file.conflict ? merge.stoppedAt.map { snapshots[$0].source.name } : nil
        return try await workspace.git.patch(
            from: from, to: to, path: path, binary: binary, context: context, incoming: incoming)
    }

    package func exportPatch() async throws -> Data {
        guard merge.isClean else { throw Failure("Resolve the conflicts before exporting a patch.") }
        let result = try await workspace.git.run(
            [
                "--attr-source=\(merge.tree)", "diff", "--ignore-submodules=none", "--no-ext-diff",
                "--no-textconv", "--no-color", "--binary", "--full-index",
                "--src-prefix=a/", "--dst-prefix=b/", base.head, merge.tree, "--",
            ], limit: 64 * 1024 * 1024
        )
        guard !result.truncated else { throw Failure("This patch is larger than 64 MB. Try fewer changes.") }
        return result.out
    }
}

/// Keep the two object stores alive for the lifetime of the review, even if
/// an agent writes another revision while an individual diff is loading.
package struct SinceCheck: Sendable {
    private let checked: Preview
    private let current: Preview
    private let git: Git
    package let changes: [Change]

    package init(evidence: Evidence, current: Preview) async throws {
        let checked = evidence.preview
        guard checked.repository.commonDirectory == current.repository.commonDirectory,
            checked.merge.isClean, current.merge.isClean, evidence.combined.tree == checked.merge.tree
        else {
            throw Failure("Choose a clean combination to compare it with the checked files.")
        }
        self.checked = checked
        self.current = current
        var git = current.workspace.git
        let oldObjects = checked.workspace.scratch.url.appendingPathComponent(".git/objects")
        let mirrors = [
            oldObjects.path, checked.workspace.git.extra["GIT_ALTERNATE_OBJECT_DIRECTORIES"],
            git.extra["GIT_ALTERNATE_OBJECT_DIRECTORIES"],
        ].compactMap { $0 }
        git.extra["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = Set(mirrors).sorted().joined(separator: ":")
        self.git = git
        changes = try await git.changes(from: checked.merge.tree, to: current.merge.tree)
    }

    package func patch(for change: Change, context: Int = 4) async throws -> Patch {
        try await git.patch(
            from: checked.merge.tree, to: current.merge.tree, path: change.path,
            binary: change.binary, context: context)
    }
}
