import Darwin
import Foundation

package struct GitHubRepo: Sendable, Hashable, Identifiable {
    package let fullName: String
    package let isPrivate: Bool
    package let archived: Bool
    package var id: String { fullName.lowercased() }

    static func components(of fullName: String) -> (owner: String, name: String)? {
        guard
            let match = fullName.wholeMatch(of: #/([A-Za-z0-9][A-Za-z0-9_-]{0,99})/([A-Za-z0-9._-]{1,100})/#),
            ![".", "..", ".git"].contains(match.2.lowercased())
        else { return nil }
        return (String(match.1), String(match.2))
    }
}

package enum GitHub {
    private static var executable: String? {
        ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/opt/local/bin/gh"]
            .first(where: FileManager.default.isExecutableFile)
    }

    package static var installed: Bool { executable != nil }

    private static let install = Failure("Install GitHub CLI with brew install gh in Terminal, then try again.")
    private static let signIn = Failure(
        "Sign in with gh auth login --hostname github.com in Terminal, then try again.")
    private static let unavailable = Failure("Couldn’t reach GitHub. Check your connection and try again.")
    private static let environment = [
        "GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1", "GH_TELEMETRY": "0",
    ]

    package static func repositories() async throws -> [GitHubRepo] {
        guard let executable else { throw install }
        return try await repositories(using: executable)
    }

    static func repositories(using cli: String) async throws -> [GitHubRepo] {
        let result: CommandResult
        do {
            result = try await Command.run(
                cli,
                [
                    "api", "--hostname", "github.com", "--paginate", "--jq",
                    ".[] | [.full_name, .private, .archived] | @tsv", "user/repos?per_page=100&sort=full_name",
                ],
                in: URL(fileURLWithPath: "/"),
                environment: Git.environment.merging(environment) { _, rhs in rhs },
                timeout: 90, limit: 2 * 1024 * 1024)
        } catch {
            try Task.checkCancellation()
            throw unavailable
        }
        guard result.status == 0 else {
            let message = String(decoding: result.err.prefix(2048), as: UTF8.self).lowercased()
            if result.status == 4 || message.contains("http 401") || message.contains("gh auth login") {
                throw signIn
            }
            if message.contains("rate limit") {
                throw Failure("GitHub’s request limit was reached. Try again later.")
            }
            throw unavailable
        }

        let unreadable = Failure("Couldn’t read the complete repository list from GitHub. Try again.")
        guard !result.truncated, let text = String(data: result.out, encoding: .utf8) else { throw unreadable }
        var seen = Set<String>()
        var repositories = [GitHubRepo]()
        for line in text.split(separator: "\n") {
            try Task.checkCancellation()
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 3, let isPrivate = Bool(String(fields[1])),
                let archived = Bool(String(fields[2]))
            else { throw unreadable }
            let repo = GitHubRepo(fullName: String(fields[0]), isPrivate: isPrivate, archived: archived)
            guard GitHubRepo.components(of: repo.fullName) != nil else { throw unreadable }
            if seen.insert(repo.id).inserted { repositories.append(repo) }
        }
        return repositories
    }

    package static func clone(_ repo: GitHubRepo, into root: URL) async throws -> URL {
        guard let executable else { throw install }
        return try await checkout(repo, into: root) { temporary in
            var git = Git(at: temporary)
            git.extra = environment
            git.extra["GIT_ALLOW_PROTOCOL"] = "https"
            git.settings = [
                "-c", "credential.https://github.com.helper=\(executable) auth git-credential",
                "-c", "http.followRedirects=false",
            ]
            do {
                _ = try await git.run(
                    [
                        "clone", "--quiet", "--template=", "--no-recurse-submodules", "--",
                        "https://github.com/\(repo.fullName).git", "checkout",
                    ], limit: 8192, timeout: 600)
            } catch {
                try Task.checkCancellation()
                let message = error.localizedDescription.lowercased()
                if message.contains("authentication failed") || message.contains("could not read username") {
                    throw signIn
                }
                throw Failure(
                    "Couldn’t clone this repository. Check your connection, access and free disk space.")
            }
        }
    }

    static func checkout(
        _ repo: GitHubRepo, into root: URL, clone: (URL) async throws -> Void
    ) async throws -> URL {
        try Task.checkCancellation()
        guard let (owner, name) = GitHubRepo.components(of: repo.fullName) else {
            throw Failure("Invalid GitHub repository name.")
        }
        let folderError = Failure(
            "Choose a writable workspace folder. The destination itself can’t be a symbolic link.")
        let exists = Failure(
            "This repository’s destination already exists. Open it locally or choose another workspace.")
        guard root.isFileURL, !root.path.utf8.contains(0) else { throw folderError }
        // Foundation keeps system aliases such as /var even after resolving symlinks.
        // Pin the chosen directory, then open each single child relative to its descriptor.
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        let workspace = open(root.path, flags)
        guard workspace >= 0 else { throw folderError }
        defer { close(workspace) }

        let current = openat(workspace, owner, flags)
        if current >= 0 {
            defer { close(current) }
            var info = stat()
            guard fstatat(current, name, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { throw exists }
        } else if errno != ENOENT {
            throw folderError
        }

        // An exclusive rename on the same volume keeps partial or competing clones out of the workspace.
        let files = FileManager.default
        guard
            let temporary = try? files.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: root, create: true)
        else { throw folderError }
        defer { try? files.removeItem(at: temporary) }
        try await clone(temporary)
        try Task.checkCancellation()

        guard mkdirat(workspace, owner, 0o755) == 0 || errno == EEXIST else { throw folderError }
        let directory = openat(workspace, owner, flags)
        guard directory >= 0 else { throw folderError }
        defer { close(directory) }
        let source = temporary.appendingPathComponent("checkout")
        guard renameatx_np(AT_FDCWD, source.path, directory, name, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? exists : folderError
        }
        return root.appendingPathComponent(repo.fullName, isDirectory: true)
    }
}
