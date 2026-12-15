import Darwin
import Foundation

/// Local evidence only. Every tip in `requiredRefs` still needs an exact match on GitHub before a move.
package struct RepositoryAudit: Sendable {
    package let owner: String
    package let name: String
    package let branch: String
    package let head: String
    package let requiredRefs: [String: String]

    package static func inspect(_ root: URL) async throws -> Self {
        do {
            try Task.checkCancellation()
            return try await CheckoutAudit(root).inspect()
        } catch let failure as Failure {
            throw failure
        } catch {
            try Task.checkCancellation()
            throw Failure("MUTX couldn’t verify every file in this checkout.")
        }
    }
}

private struct CheckoutAudit {
    let root: URL
    let admin: URL
    let git: Git
    let device: dev_t

    init(_ url: URL) throws {
        let root = StorageLocation.physical(url.standardizedFileURL)
        let admin = root.appending(path: ".git", directoryHint: .isDirectory)
        var folder = stat()
        var marker = stat()
        guard url.isFileURL, !root.path.utf8.contains(0), lstat(root.path, &folder) == 0,
            folder.st_mode & S_IFMT == S_IFDIR, lstat(admin.path, &marker) == 0,
            marker.st_mode & S_IFMT == S_IFDIR, folder.st_dev == marker.st_dev,
            folder.st_uid == geteuid(), marker.st_uid == geteuid()
        else { throw Failure("Choose a primary checkout with its own local Git directory.") }
        self.root = root
        self.admin = admin
        device = folder.st_dev
        var git = Git(at: root)
        git.settings = ["--git-dir=.git", "--work-tree=."]
        self.git = git
    }

    /// Keep Git diagnostics private. Even an error message can contain a remote URL or a sensitive filename.
    private func read(_ arguments: [String], _ reason: String, input: Data? = nil, status: Int32 = 0)
        async throws -> Data
    {
        do {
            let result = try await git.run(arguments, accepting: [status], input: input)
            guard !result.truncated, result.err.isEmpty else { throw Failure(reason) }
            return result.out
        } catch {
            try Task.checkCancellation()
            throw Failure(reason)
        }
    }

    func inspect() async throws -> RepositoryAudit {
        let files = try administrativeFiles()
        let (owner, name, branch) = try await configuration()
        let refs = try await references(branch: branch, files: files)
        guard let head = refs["refs/heads/" + branch] else { throw Failure("The upstream branch is missing.") }
        let worktrees = try await read(
            ["worktree", "list", "--porcelain", "-z"], "Git couldn’t verify this checkout’s worktrees."
        ).nulFields()
        guard worktrees == ["worktree " + root.path, "HEAD " + head, "branch refs/heads/" + branch] else {
            throw Failure("This checkout is detached, has another worktree, or doesn’t match its upstream.")
        }
        try await checkout()
        let history = "The repository has local-only objects, incomplete history or damaged Git data."
        let issues = try await read(
            ["fsck", "--full", "--strict", "--no-progress", "--no-cache", "--no-reflogs", "--unreachable"],
            history)
        guard issues.isEmpty else { throw Failure(history) }
        try await checkRecords(files, refs: refs, owner: owner, name: name)
        return RepositoryAudit(owner: owner, name: name, branch: branch, head: head, requiredRefs: refs)
    }

    /// Accept only the settings written by a normal GitHub clone. Filter values within Git, then compare the
    /// entire file by object ID so duplicate keys, extra text and credentials cannot slip through or be displayed.
    private func configuration() async throws -> (String, String, String) {
        let reason = "This checkout has custom Git settings, credentials or an unsupported GitHub origin."
        let config = ["config", "--file", ".git/config", "--no-includes", "--null"]
        let keys = #"^(core\.[a-z]+|remote\.origin\.(url|fetch)|branch\.[A-Za-z0-9._/-]+\.(remote|merge))$"#
        let allowed =
            #"^(0|true|false|origin|refs/heads/[A-Za-z0-9._/-]+"#
            + #"|\+refs/heads/(\*|[A-Za-z0-9._/-]+):refs/remotes/origin/(\*|[A-Za-z0-9._/-]+)"#
            + #"|(https://github\.com/|git@github\.com:|ssh://git@github\.com/)[A-Za-z0-9-]+/[A-Za-z0-9._-]+)$"#
        let rows = try await read(config + ["--get-regexp", keys, allowed], reason).nulFields()
        let names = try await read(config + ["--name-only", "--list"], reason)
        guard names.lazy.filter({ $0 == 0 }).count == rows.count else { throw Failure(reason) }
        var values = [String: String]()
        var canonical = ""
        var section = ""
        for row in rows {
            let pair = row.split(separator: "\n", maxSplits: 1).map(String.init)
            guard pair.count == 2, values.updateValue(pair[1], forKey: pair[0]) == nil,
                let dot = pair[0].lastIndex(of: ".")
            else { throw Failure(reason) }
            let prefix = pair[0][..<dot].split(separator: ".", maxSplits: 1)
            let title = prefix.count == 2 ? "\(prefix[0]) \"\(prefix[1])\"" : "core"
            if title != section {
                section = title
                canonical += "[\(title)]\n"
            }
            canonical += "\t\(pair[0][pair[0].index(after: dot)...]) = \(pair[1])\n"
        }
        guard let url = values["remote.origin.url"],
            let start = ["https://github.com/", "git@github.com:", "ssh://git@github.com/"]
                .first(where: url.hasPrefix),
            let repo = GitHubRepo.components(
                of: String(url.dropFirst(start.count).dropLast(url.hasSuffix(".git") ? 4 : 0))),
            repo.owner.count <= 39, !repo.owner.hasSuffix("-"), !repo.owner.contains("--"),
            !repo.name.lowercased().hasSuffix(".git"),
            let merge = values.first(where: { $0.key.hasSuffix(".merge") })?.value,
            merge.hasPrefix("refs/heads/")
        else { throw Failure(reason) }
        let branch = String(merge.dropFirst("refs/heads/".count))
        let required = [
            "core.repositoryformatversion": "0", "core.bare": "false", "core.logallrefupdates": "true",
            "remote.origin.url": url, "branch.\(branch).remote": "origin", "branch.\(branch).merge": merge,
        ]
        let flags: Set<String> = [
            "core.filemode", "core.ignorecase", "core.precomposeunicode", "core.symlinks",
        ]
        guard required.allSatisfy({ values[$0.key] == $0.value }),
            let fetch = values["remote.origin.fetch"],
            ["+refs/heads/*:refs/remotes/origin/*", "+\(merge):refs/remotes/origin/\(branch)"].contains(fetch),
            values.allSatisfy({ key, value in
                required[key] != nil || key == "remote.origin.fetch"
                    || (flags.contains(key) && Bool(value) != nil)
            })
        else { throw Failure(reason) }
        try await matches(".git/config", bytes: Data(canonical.utf8), reason: reason)
        return (repo.owner, repo.name, branch)
    }

    private func matches(_ path: String, bytes: Data, reason: String) async throws {
        let ids = try await read(
            ["hash-object", "--no-filters", "--stdin", "--", path], reason, input: bytes
        ).split(separator: 10)
        guard ids.count == 2, ids[0] == ids[1] else { throw Failure(reason) }
    }

    private func references(branch: String, files: Set<String>) async throws -> [String: String] {
        let reason = "Git has an extra local branch, stash, private ref or an unmatched upstream."
        let listing = try await read(
            ["for-each-ref", "--format=%(refname)%00%(objectname)%00%(symref)%00%(upstream)%00%(objecttype)"],
            reason)
        guard let text = String(data: listing, encoding: .utf8) else { throw Failure(reason) }
        let local = "refs/heads/" + branch
        let tracking = "refs/remotes/origin/"
        var localHead: String?
        var known = Set<String>()
        var required = [String: String]()
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 5, fields[1].isObjectID, known.insert(fields[0]).inserted else {
                throw Failure(reason)
            }
            let ref = fields[0]
            if ref == tracking + "HEAD" {
                guard fields[2] == tracking + branch else { throw Failure(reason) }
                continue
            }
            guard fields[2].isEmpty else { throw Failure(reason) }
            if ref == local {
                guard fields[3] == tracking + branch, fields[4] == "commit" else { throw Failure(reason) }
                localHead = fields[1]
            } else if ref.hasPrefix(tracking), fields[4] == "commit" {
                required["refs/heads/" + ref.dropFirst(tracking.count)] = fields[1]
            } else if ref.hasPrefix("refs/tags/") {
                required[ref] = fields[1]
            } else {
                throw Failure(reason)
            }
        }
        guard let localHead, required[local] == localHead else {
            throw Failure("The checked-out branch and its origin tracking branch have different commits.")
        }
        for file in files where file.hasPrefix("refs/") || file.hasPrefix("logs/refs/") {
            let name = file.hasPrefix("logs/") ? String(file.dropFirst(5)) : file
            guard known.contains(name) else { throw Failure(reason) }
        }
        return required
    }

    /// Git ignores empty folders, ignored files and some index flags. Check every directory against the index
    /// and compare raw blob IDs without executing filters, trusting timestamps or reading private file values.
    private func checkout() async throws {
        let reason = "This checkout has staged, hidden, missing or modified files."
        let listing = try await read(["ls-files", "-v", "--stage", "--sparse", "-z"], reason).nulFields()
        var paths = [String]()
        var ids = [String]()
        var modes = [String: Bool]()
        var folders = Set<String>()
        for item in listing {
            let parts = item.split(separator: "\t", maxSplits: 1)
            let fields = parts.first?.split(separator: " ") ?? []
            guard parts.count == 2, fields.count == 4, fields[0] == "H", fields[3] == "0",
                fields[1] == "100644" || fields[1] == "100755", String(fields[2]).isObjectID
            else { throw Failure("The index contains hidden changes, a link, a submodule or a conflict.") }
            let path = String(parts[1])
            guard !path.contains("\n"), !path.contains("\r"), !path.hasPrefix("/"),
                modes.updateValue(fields[1] == "100755", forKey: path) == nil
            else { throw Failure(reason) }
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard !components.contains(where: { Self.privateName(String($0)) }) else {
                throw Failure("The checkout contains a private, protected, LFS or submodule path.")
            }
            var parent = ""
            for name in components.dropLast() {
                parent += (parent.isEmpty ? "" : "/") + name
                folders.insert(parent)
            }
            paths.append("./" + path)
            ids.append(String(fields[2]))
        }
        var pending = [""]
        while let folder = pending.popLast() {
            try Task.checkCancellation()
            for name in try FileManager.default.contentsOfDirectory(atPath: root.appending(path: folder).path) {
                if folder.isEmpty && name == ".git" { continue }
                let path = folder.isEmpty ? name : folder + "/" + name
                let info = try entry(root.appending(path: path))
                if info.st_mode & S_IFMT == S_IFDIR, folders.remove(path) != nil {
                    pending.append(path)
                } else if let executable = modes.removeValue(forKey: path) {
                    guard info.st_mode & S_IFMT == S_IFREG, executable == (info.st_mode & S_IXUSR != 0)
                    else { throw Failure(reason) }
                } else {
                    throw Failure(
                        "The checkout contains ignored or untracked data, possibly inside a subfolder.")
                }
            }
        }
        guard modes.isEmpty, folders.isEmpty else { throw Failure(reason) }
        _ = try await read(
            ["diff-index", "--cached", "--quiet", "--ignore-submodules=none", "HEAD", "--"], reason)
        guard try await read(["ls-files", "--resolve-undo", "-z"], reason).isEmpty else {
            throw Failure(reason)
        }
        let input = paths.isEmpty ? Data() : Data((paths.joined(separator: "\n") + "\n").utf8)
        let hashes = try await read(["hash-object", "--no-filters", "--stdin-paths"], reason, input: input)
        guard hashes.split(separator: 10).map({ String(decoding: $0, as: UTF8.self) }) == ids else {
            throw Failure(reason)
        }
        _ = try await read(
            [
                "grep", "--cached", "--no-textconv", "--quiet", "-i", "-E", "-e",
                "filter[[:space:]]*=[[:space:]]*lfs|^version https://(git-lfs|hawser)[.]github[.]com/spec/v1",
                "--",
            ],
            "The repository uses Git LFS or its objects couldn’t be verified.", status: 1)
    }

    private static func privateName(_ component: String) -> Bool {
        let key = component.lowercased()
        return TidyPolicy.keeps(component) || key.hasPrefix(".env") || key.hasPrefix("id_rsa")
            || key.hasPrefix("id_ed25519") || key.hasPrefix("id_ecdsa")
            || [
                "", ".", "..", ".git", ".gitmodules", ".lfsconfig", ".netrc", ".ssh", ".aws", ".npmrc",
                ".git-credentials", "credentials", "credentials.json", "secrets.json",
            ].contains(key)
            || [".pem", ".key", ".p12", ".pfx", ".local", ".keychain", ".keychain-db"].contains(
                where: key.hasSuffix)
    }

    private func entry(_ url: URL) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_uid == geteuid(), info.st_dev == device,
            info.st_flags & UInt32(SF_DATALESS) == 0,
            info.st_mode & S_IFMT == S_IFDIR || info.st_mode & S_IFMT == S_IFREG
        else { throw Failure("The checkout contains a link, special file, offline item or inaccessible data.") }
        return info
    }

    private func administrativeFiles() throws -> Set<String> {
        let templates = URL(filePath: git.executable).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "share/git-core/templates")
        let reason =
            "The Git directory contains custom data, an operation in progress or an unsupported object store."
        var pending = [""]
        var files = Set<String>()
        var packFiles = Set<String>()
        var packs = Set<String>()
        var indexes = Set<String>()
        while let folder = pending.popLast() {
            try Task.checkCancellation()
            for name in try FileManager.default.contentsOfDirectory(atPath: admin.appending(path: folder).path)
            {
                let path = folder.isEmpty ? name : folder + "/" + name
                let url = admin.appending(path: path)
                let info = try entry(url)
                if info.st_mode & S_IFMT == S_IFDIR {
                    if path == "worktrees" { throw Failure("Git has another or missing linked worktree.") }
                    guard
                        [
                            "objects", "objects/pack", "objects/info", "hooks", "info", "logs", "refs",
                            "logs/refs",
                            "branches",
                        ].contains(path)
                            || path.hasPrefix("refs/") || path.hasPrefix("logs/refs/")
                            || path.wholeMatch(of: #/objects/[0-9a-f]{2}/#) != nil
                    else { throw Failure(reason) }
                    pending.append(path)
                } else if path == "description" || path == "info/exclude"
                    || (folder == "hooks" && name.hasSuffix(".sample"))
                {
                    guard
                        FileManager.default.contentsEqual(
                            atPath: url.path, andPath: templates.appending(path: path).path)
                    else {
                        throw Failure("The repository has a custom hook, description or local exclusion list.")
                    }
                } else if path.wholeMatch(of: #/objects/[0-9a-f]{2}/[0-9a-f]{38}/#) != nil {
                    continue
                } else if folder == "objects/pack",
                    let pack = name.wholeMatch(of: #/(pack-[0-9a-f]{40})\.(idx|pack|rev|bitmap)/#)
                {
                    packFiles.insert(String(pack.1))
                    if pack.2 == "pack" { packs.insert(String(pack.1)) }
                    if pack.2 == "idx" { indexes.insert(String(pack.1)) }
                } else if [
                    "config", "HEAD", "index", "packed-refs", "logs/HEAD", "FETCH_HEAD", "ORIG_HEAD",
                    "COMMIT_EDITMSG", "objects/info/commit-graph",
                ].contains(path)
                    || path.hasPrefix("refs/") || path.hasPrefix("logs/refs/")
                {
                    files.insert(path)
                } else {
                    throw Failure(reason)
                }
            }
        }
        guard files.isSuperset(of: ["config", "HEAD", "index"]), packs == indexes, packs == packFiles else {
            throw Failure(reason)
        }
        return files
    }

    private func checkRecords(_ files: Set<String>, refs: [String: String], owner: String, name: String)
        async throws
    {
        if files.contains("COMMIT_EDITMSG") {
            let reason = "Git has a draft commit message that does not match the latest commit."
            let message = try await read(["log", "-1", "--no-notes", "--format=format:%B", "HEAD"], reason)
            try await matches(".git/COMMIT_EDITMSG", bytes: message, reason: reason)
        }
        if files.contains("ORIG_HEAD") {
            let reason = "Git’s previous HEAD cannot be recovered from the current branches and tags."
            let file = admin.appending(path: "ORIG_HEAD")
            guard try entry(file).st_size == 41 else { throw Failure(reason) }
            let bytes = try Data(contentsOf: file)
            guard bytes.last == 10, let id = String(data: bytes.dropLast(), encoding: .utf8), id.isObjectID
            else {
                throw Failure(reason)
            }
            let extra = try await read(
                ["rev-list", "--max-count=1", id + "^{commit}", "--not", "--all"], reason)
            guard extra.isEmpty else { throw Failure(reason) }
        }
        if files.contains("FETCH_HEAD") {
            let reason = "Git has fetch records that could not be matched to the GitHub origin."
            let file = admin.appending(path: "FETCH_HEAD")
            guard try entry(file).st_size <= 16 << 20 else { throw Failure(reason) }
            let records = try Data(contentsOf: file)
            guard records.isEmpty || records.last == 10 else { throw Failure(reason) }
            let urls = ["https://github.com/", "git@github.com:", "github.com:", "ssh://git@github.com/"]
                .map { $0 + owner + "/" + name }
            let origins = Set(urls.flatMap { [Data($0.utf8), Data(($0 + ".git").utf8)] })
            var descriptions = [Data: String]()
            for (ref, id) in refs {
                let branch = ref.hasPrefix("refs/heads/")
                let short = ref.dropFirst((branch ? "refs/heads/" : "refs/tags/").count)
                let description = (branch ? "branch" : "tag") + " '" + short + "' of"
                descriptions[Data(description.utf8)] = id
            }
            // Compare the URL bytes without decoding or displaying an unexpected credentialed URL.
            for line in records.split(separator: 10) {
                let fields = line.split(separator: 9, omittingEmptySubsequences: false)
                guard fields.count == 3, fields[1].isEmpty || fields[1].elementsEqual("not-for-merge".utf8),
                    let space = fields[2].lastIndex(of: 32), origins.contains(fields[2][(space + 1)...]),
                    let id = descriptions[fields[2][..<space]], fields[0].elementsEqual(id.utf8)
                else { throw Failure(reason) }
            }
        }
    }
}
