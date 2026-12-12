import Foundation

/// A pack write or an ignored build product needn't invalidate the check
/// you're reading. Ref, checkout and index changes always trigger a refresh.
package struct WatchedFiles: Sendable {
    private let common: String
    private let worktrees: [URL]

    package init(repository: Repository, inputs: [Input]) {
        common = repository.commonDirectory.path
        worktrees = inputs.filter(\.edits).compactMap(\.source.folder).sorted { $0.path.count > $1.path.count }
    }

    package var paths: [String] { Array(Set([common] + worktrees.map(\.path))) }

    package func affectsPreview(_ events: [String]) async -> Bool {
        guard !events.isEmpty, events.count <= 8_192 else { return true }
        var groups = [URL: Set<String>]()
        for path in events {
            if path.hasPrefix(common + "/") {
                let name = path.dropFirst(common.count + 1)
                if name.hasSuffix(".lock") || name.hasPrefix("logs/") || name.hasPrefix("objects/")
                    || name.hasPrefix("hooks/") || (name.hasPrefix("worktrees/") && name.contains("/logs/"))
                {
                    continue
                }
                return true
            }
            guard let folder = worktrees.first(where: { path.hasPrefix($0.path + "/") }) else { return true }
            let relative = String(path.dropFirst(folder.path.count + 1))
            if relative == ".git" || relative.hasSuffix(".gitignore") { return true }
            groups[folder, default: []].insert("./" + relative)
        }
        for (folder, names) in groups {
            var git = Git(at: folder)
            // check-ignore rejects pathspec magic, including Git's global literal switch.
            git.extra["GIT_LITERAL_PATHSPECS"] = "0"
            let data = Data((names.joined(separator: "\0") + "\0").utf8)
            guard
                let result = try? await git.run(
                    ["check-ignore", "--stdin", "-z"], accepting: [0, 1], input: data),
                !result.truncated, let ignored = try? result.out.nulFields(), ignored.count == names.count
            else { return true }
        }
        return false
    }
}
