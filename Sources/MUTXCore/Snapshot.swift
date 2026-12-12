import Foundation
import os

package struct Input: Hashable, Sendable, Identifiable {
    package let source: Source
    package var edits: Bool
    package var newFiles: Set<String>
    package var id: String { source.id }

    package init(_ source: Source, edits: Bool = true, newFiles: Set<String> = []) {
        self.source = source
        self.edits = edits && source.folder != nil
        self.newFiles = newFiles
    }
}

package struct Snapshot: Sendable, Identifiable {
    package let input: Input
    package let tree: String
    package let untracked: [String]
    package let localCount: Int
    package let changes: [Change]
    package var source: Source { input.source }
    package var id: String { source.id }
    let commit: String
    let ancestor: String
}

final class Scratch: Sendable {
    private static let active: OSAllocatedUnfairLock<Set<URL>> = {
        // Main-thread releases enqueue cleanup. A process can exit before
        // the utility queue drains, including at the end of a test run.
        atexit { Scratch.removeRemaining() }
        return OSAllocatedUnfairLock(initialState: [])
    }()
    private static let cleanup = DispatchQueue(label: "dev.mutx.cleanup", qos: .utility)
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "MUTX-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        Self.active.withLock { _ = $0.insert(url) }
    }

    deinit {
        let path = url
        let remove: @Sendable () -> Void = {
            try? FileManager.default.removeItem(at: path)
            Self.active.withLock { _ = $0.remove(path) }
        }
        if Thread.isMainThread { Self.cleanup.async(execute: remove) } else { remove() }
    }

    private static func removeRemaining() {
        cleanup.sync {
            for path in active.withLock({ $0 }) { try? FileManager.default.removeItem(at: path) }
        }
    }
}

struct Workspace: Sendable {
    let scratch: Scratch
    let git: Git
    let repository: Repository

    init(_ repository: Repository) async throws {
        self.repository = repository
        let scratch = try Scratch()
        self.scratch = scratch
        var git = Git(at: scratch.url)
        try await git.text(
            "init", "--quiet", "--template=", "-b", "preview", "--object-format=\(repository.objectFormat)")
        let objects = try await repository.mirror.prepare(repository)
        git.extra["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = objects.path
        let shallow = repository.commonDirectory.appendingPathComponent("shallow")
        if FileManager.default.fileExists(atPath: shallow.path) {
            try FileManager.default.copyItem(
                at: shallow, to: scratch.url.appendingPathComponent(".git/shallow"))
        }
        self.git = git
    }

    func capture(_ requested: Input, base: Source) async throws -> Snapshot {
        var input = requested
        let source = input.source
        let original = try await git.text("rev-parse", "\(source.head)^{tree}")
        var tree = original
        var untracked = [String]()
        var localCount = 0
        if input.edits, let folder = source.folder {
            let checkout = Git(at: folder)
            try await verifyCheckout(source, git: checkout)
            untracked = try await checkout.fields(["ls-files", "-z", "--others", "--exclude-standard"])
            let missing = input.newFiles.subtracting(untracked)
            if !missing.isEmpty {
                // A selected file may have just been staged by another editor.
                let tracked = Set(try await checkout.fields(["ls-files", "-z", "--cached"]))
                guard missing.isSubset(of: tracked) else {
                    throw Failure(
                        "A selected file in \(source.name) was moved, removed or ignored. Clear the new file selection and choose files again."
                    )
                }
                input.newFiles.subtract(missing)
            }
            tree = try await workingTree(for: input, checkout: checkout)
            try await verifyCheckout(source, git: checkout)
            if tree != original {
                localCount = try await git.fields([
                    "diff", "--ignore-submodules=none", "--name-only", "-z", "--no-renames", original, tree,
                    "--",
                ]).count
            }
        }
        let commit = tree == original ? source.head : try await makeCommit(tree, parents: [source.head])
        let common = try await git.run(["merge-base", base.head, source.head], accepting: [0, 1])
        guard common.status == 0 else {
            throw Failure(
                "\(source.name) has no common history with \(base.name). Choose another base or fetch the missing history."
            )
        }
        let ancestor = String(decoding: common.out, as: UTF8.self).trimmingCharacters(in: .newlines)
        let changes = try await git.changes(from: ancestor, to: tree)
        return Snapshot(
            input: input, tree: tree, untracked: untracked, localCount: localCount, changes: changes,
            commit: commit, ancestor: ancestor
        )
    }

    private func verifyCheckout(_ source: Source, git checkout: Git) async throws {
        let context = try await checkout.text(
            "rev-parse", "--path-format=absolute", "--git-common-dir", "HEAD", "--symbolic-full-name", "HEAD")
        let path = repository.commonDirectory.path
        let ref = source.branch ?? "HEAD"
        guard context == [path, source.head, ref].joined(separator: "\n") else {
            throw Failure("The checkout for \(source.name) changed during the preview. Refresh and try again.")
        }
    }

    private func workingTree(for input: Input, checkout: Git) async throws -> String {
        let index = scratch.url.appendingPathComponent("index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: index) }
        let sourceIndex = try await checkout.text("rev-parse", "--path-format=absolute", "--git-path", "index")
        let split = try await checkout.text("rev-parse", "--shared-index-path")
        guard split.isEmpty else {
            throw Failure("This checkout uses a split index. Turn off local edits to preview its commit.")
        }
        guard FileManager.default.fileExists(atPath: sourceIndex) else {
            throw Failure("The index for \(input.source.name) is unavailable. Try its committed version.")
        }
        try FileManager.default.copyItem(at: URL(fileURLWithPath: sourceIndex), to: index)
        var overlay = Git(at: checkout.directory)
        overlay.extra = git.extra
        overlay.settings = try await checkout.checkoutSettings()
        overlay.extra["GIT_DIR"] = scratch.url.appendingPathComponent(".git").path
        overlay.extra["GIT_WORK_TREE"] = checkout.directory.path
        overlay.extra["GIT_INDEX_FILE"] = index.path
        let conflicts = try await overlay.bytes(["ls-files", "--unmerged", "-z"])
        guard conflicts.isEmpty else {
            throw Failure(
                "Finish resolving conflicts in \(input.source.name) or turn off local edits for that checkout.")
        }
        // Refresh tracked entries in an index copy so staged additions and deletions
        // survive. The files on disk win over any partially staged version.
        try await overlay.text("add", "--sparse", "-u", "--", ".")
        if !input.newFiles.isEmpty {
            let names = input.newFiles.sorted().joined(separator: "\0") + "\0"
            _ = try await overlay.bytes(
                ["add", "--pathspec-from-file=-", "--pathspec-file-nul"], input: Data(names.utf8))
        }
        return try await overlay.text("write-tree")
    }

    func makeCommit(_ tree: String, parents: [String]) async throws -> String {
        try await git.string(
            ["commit-tree", tree] + parents.flatMap { ["-p", $0] } + ["-m", "Local merge rehearsal"])
    }

    func combine(base: Source, snapshots: [Snapshot]) async throws -> Merge {
        var current = base.head
        var tree = try await git.text("rev-parse", "\(base.head)^{tree}")
        for (index, snapshot) in snapshots.enumerated() {
            if current == snapshot.commit { continue }
            let result = try await git.run(
                [
                    "--attr-source=\(current)", "-c", "merge.conflictStyle=diff3", "merge-tree", "--write-tree",
                    "--name-only", "-z", current, snapshot.commit,
                ],
                accepting: [0, 1]
            )
            guard !result.truncated, let end = result.out.firstIndex(of: 0) else {
                throw Failure("Git could not return a complete merge result.")
            }
            tree = String(decoding: result.out[..<end], as: UTF8.self)
            guard tree.isObjectID else { throw Failure("Git returned an unexpected merge result.") }
            if result.status == 1 {
                let paths = result.out.dropFirst(end + 1).split(
                    separator: UInt8(0), omittingEmptySubsequences: false
                )
                .prefix { !$0.isEmpty }
                let conflicts = try paths.map { path in
                    guard let path = String(data: path, encoding: .utf8) else {
                        throw Failure("A conflicting file name is not valid UTF-8.")
                    }
                    return path
                }
                return Merge(tree: tree, conflicts: conflicts, stoppedAt: index)
            }
            if index < snapshots.count - 1 {
                current = try await makeCommit(tree, parents: [current, snapshot.commit])
            }
        }
        return Merge(tree: tree, conflicts: [], stoppedAt: nil)
    }
}

package struct Merge: Sendable {
    package let tree: String
    package let conflicts: [String]
    package let stoppedAt: Int?
    package var isClean: Bool { stoppedAt == nil }
}
