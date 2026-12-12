import Foundation

package struct Source: Identifiable, Hashable, Sendable {
    package let id: String
    package let name: String
    package let head: String
    package let folder: URL?
    package let remote: Bool
    let branch: String?
    package var isDetached: Bool { folder != nil && branch == nil }
    package var label: String { isDetached ? "\(name) · \(head.shortHash)" : name }
}

package struct Repository: Sendable {
    package let folder: URL
    package let commonDirectory: URL
    package let sources: [Source]
    package let defaultBase: Source
    package let initialSource: Source?
    package let missingWorktrees: Int
    package let objectFormat: String
    package var name: String { folder.lastPathComponent }
    let mirror: ObjectMirror

    package func reloaded() async throws -> Repository {
        let result = try await Self.load(folder, mirror: mirror)
        guard result.commonDirectory == commonDirectory else {
            throw Failure("A different Git repository now occupies this folder. Reopen it to continue.")
        }
        return result
    }

    package static func open(_ location: URL) async throws -> Repository {
        try await load(location, mirror: ObjectMirror())
    }

    private static func load(_ location: URL, mirror: ObjectMirror) async throws -> Repository {
        let git = Git(at: location)
        let version = try await git.text("--version")
        // Git 2.43 fixed merge-tree with an explicit attribute source.
        let numbers =
            version.split(separator: " ").dropFirst(2).first?.split(separator: ".").compactMap { Int($0) } ?? []
        guard numbers.count >= 2, !numbers.lexicographicallyPrecedes([2, 43]) else {
            throw Failure(
                "MUTX needs Git 2.43 or newer. Update your Command Line Tools or install a recent Git.")
        }
        let root = try await git.text("rev-parse", "--show-toplevel")
        let current = URL(fileURLWithPath: root, isDirectory: true).resolvingSymlinksInPath()
        let common = try await git.text("rev-parse", "--path-format=absolute", "--git-common-dir")
        let format = try await git.text("rev-parse", "--show-object-format")
        guard ["sha1", "sha256"].contains(format) else { throw Failure("Unsupported Git object format.") }
        let fields = try await git.fields(["worktree", "list", "--porcelain", "-z"])
        let trees = parseWorktrees(fields)
        let refs = try await git.string([
            "for-each-ref", "--sort=-committerdate", "--format=%(objectname)%00%(refname)%00%(symref)",
            "refs/heads", "refs/remotes",
        ])
        var sources = [Source]()
        var unavailable = 0
        var checkouts = [String: URL]()
        let byBranch = Dictionary(grouping: trees.compactMap(\.branch), by: { $0 })
        for tree in trees where !tree.bare {
            guard let head = tree.head, head.isObjectID, head.contains(where: { $0 != "0" }) else { continue }
            let folder = URL(fileURLWithPath: tree.path, isDirectory: true).resolvingSymlinksInPath()
            guard FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git").path) else {
                unavailable += 1
                continue
            }
            if let ref = tree.branch, byBranch[ref]?.count == 1 {
                checkouts[ref] = folder
            } else {
                // A forced checkout can share a branch and HEAD with another
                // directory. Give both live inputs their own identity.
                let id = (tree.branch ?? "worktree") + ":" + folder.path
                sources.append(
                    Source(
                        id: id, name: folder.lastPathComponent, head: head,
                        folder: folder, remote: false, branch: tree.branch))
            }
        }
        let paths = sources.compactMap { $0.folder?.pathComponents }
        sources = sources.enumerated().map { index, source in
            var depth = 1
            while depth < paths[index].count,
                paths.indices.contains(where: {
                    $0 != index && paths[$0].suffix(depth).elementsEqual(paths[index].suffix(depth))
                })
            { depth += 1 }
            let prefix = source.branch.map { String($0.dropFirst("refs/heads/".count)) + " · " } ?? ""
            let name = prefix + paths[index].suffix(depth).joined(separator: "/")
            return Source(
                id: source.id, name: name, head: source.head, folder: source.folder, remote: false,
                branch: source.branch)
        }
        for line in refs.split(separator: "\n") {
            let parts = line.split(separator: "\0", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[2].isEmpty, String(parts[0]).isObjectID else { continue }
            let ref = String(parts[1])
            let remote = ref.hasPrefix("refs/remotes/")
            let name = String(ref.dropFirst(remote ? "refs/remotes/".count : "refs/heads/".count))
            sources.append(
                Source(
                    id: ref, name: name, head: String(parts[0]), folder: checkouts[ref], remote: remote,
                    branch: ref))
        }
        guard !sources.isEmpty else {
            throw Failure("This repository needs at least one commit before you can rehearse a merge.")
        }
        let primary = trees.first.flatMap {
            URL(fileURLWithPath: $0.path, isDirectory: true).resolvingSymlinksInPath()
        }
        let currentSource = sources.first { $0.folder?.path == current.path }
        let base =
            ["refs/heads/main", "refs/heads/master", "refs/remotes/origin/main", "refs/remotes/origin/master"]
            .compactMap { ref in sources.first { $0.id == ref } }.first
            ?? sources.first { $0.folder?.path == primary?.path } ?? currentSource ?? sources[0]
        return Repository(
            folder: current, commonDirectory: URL(fileURLWithPath: common, isDirectory: true), sources: sources,
            defaultBase: base, initialSource: currentSource, missingWorktrees: unavailable,
            objectFormat: format, mirror: mirror
        )
    }

    private struct Worktree {
        let path: String
        var head: String?
        var branch: String?
        var bare = false
    }

    private static func parseWorktrees(_ fields: [String]) -> [Worktree] {
        var result = [Worktree]()
        for field in fields {
            if field.hasPrefix("worktree ") {
                result.append(Worktree(path: String(field.dropFirst(9))))
            } else if let last = result.indices.last {
                if field.hasPrefix("HEAD ") { result[last].head = String(field.dropFirst(5)) }
                if field.hasPrefix("branch ") { result[last].branch = String(field.dropFirst(7)) }
                if field == "bare" { result[last].bare = true }
            }
        }
        return result
    }
}
