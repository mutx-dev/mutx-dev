import Darwin
import Foundation

package struct Failure: LocalizedError, Sendable {
    package let errorDescription: String?
    package init(_ message: String) {
        errorDescription = message
    }
}

struct Git: Sendable {
    let directory: URL
    let executable: String
    var extra: [String: String] = [:]
    var settings: [String] = []

    init(at directory: URL, executable: String = Git.installed) {
        self.directory = directory
        self.executable = executable
    }

    static let installed: String = {
        // Use the tool directly to avoid launching the xcrun shim for every Git operation.
        let tools = [
            "/opt/homebrew/bin/git", "/usr/local/bin/git",
            "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
            "/Library/Developer/CommandLineTools/usr/bin/git",
        ]
        return tools.first(where: FileManager.default.isExecutableFile) ?? "/usr/bin/git"
    }()

    static let environment = [
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
        "LC_ALL": "C", "HOME": NSHomeDirectory(),
        "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_ATTR_NOSYSTEM": "1", "GIT_NO_REPLACE_OBJECTS": "1", "GIT_NO_LAZY_FETCH": "1",
        "GIT_ALLOW_PROTOCOL": "", "GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0",
        "GIT_PAGER": "cat", "GIT_LITERAL_PATHSPECS": "1",
        "GIT_AUTHOR_NAME": "MUTX", "GIT_AUTHOR_EMAIL": "mutx@mutx.invalid",
        "GIT_COMMITTER_NAME": "MUTX", "GIT_COMMITTER_EMAIL": "mutx@mutx.invalid",
    ]

    func run(
        _ arguments: [String], accepting: Set<Int32> = [0], input: Data? = nil,
        limit: Int = 16 * 1024 * 1024, timeout: TimeInterval = 60
    ) async throws -> CommandResult {
        let modified =
            arguments.first == "ls-files"
            && arguments.prefix(while: { $0 != "--" }).contains(where: { $0 == "--modified" || $0 == "-m" })
        if arguments.first == "status" || modified {
            var remaining = 50
            return try await inspect(
                arguments, accepting: accepting, input: input, limit: limit,
                deadline: ProcessInfo.processInfo.systemUptime + timeout,
                remaining: &remaining)
        }
        return try await invoke(arguments, accepting: accepting, input: input, limit: limit, timeout: timeout)
    }

    // Both status and ls-files --modified can run a clean or process filter when refreshing stale
    // index entries. Ask Git about effective keys (including worktree config and includes), never values.
    private func inspect(
        _ arguments: [String], accepting: Set<Int32> = [0], input: Data? = nil,
        limit: Int, deadline: TimeInterval, remaining: inout Int
    ) async throws -> CommandResult {
        let failure = Failure("Git couldn’t check this checkout without filters or missing objects.")
        func budget() throws -> TimeInterval {
            try Task.checkCancellation()
            let seconds = deadline - ProcessInfo.processInfo.systemUptime
            guard seconds > 0 else { throw failure }
            return seconds
        }
        var git = self
        git.settings += [
            "--git-dir=.git", "--work-tree=.", "-c", "submodule.recurse=false",
            "-c", "status.submoduleSummary=false",
        ]
        var request = arguments
        if request.first == "status" {
            try await git.checkGitlinks(deadline: deadline, remaining: &remaining, timeout: budget())
            request.removeAll { $0 == "--ignore-submodules=none" }
            request.append("--ignore-submodules=dirty")
        }
        let keys = #"^(filter\.|extensions\.partialclone$|remote\..*\.(promisor|partialclonefilter)$)"#
        let config = try? await git.invoke(
            ["config", "--includes", "--name-only", "--get-regexp", keys],
            accepting: [0, 1], limit: 256, timeout: min(5, try budget()))
        try Task.checkCancellation()
        guard let config, config.status == 1, !config.truncated, config.err.isEmpty, config.out.isEmpty else {
            throw failure
        }
        return try await git.invoke(
            request, accepting: accepting, input: input, limit: limit, timeout: budget())
    }

    // Never let status launch an unchecked child status. Gitlinks can exist without .gitmodules.
    // Keep Git's comparison of their commit IDs and check initialized working copies separately.
    private func checkGitlinks(deadline: TimeInterval, remaining: inout Int, timeout: TimeInterval) async throws
    {
        let failure = Failure("Git couldn’t verify every submodule in this checkout.")
        let links = try await invoke(
            ["ls-files", "-z", "--format=%(objectmode) %(path)"], limit: 64 << 20, timeout: timeout)
        guard !links.truncated, links.err.isEmpty else { throw failure }
        let prefix = Data("160000 ".utf8)
        guard links.out.range(of: prefix) != nil else { return }
        for entry in links.out.split(separator: 0) where entry.starts(with: prefix) {
            guard remaining > 0, let path = String(data: entry.dropFirst(prefix.count), encoding: .utf8)
            else { throw failure }
            remaining -= 1
            guard let folder = try initializedSubmodule(path) else { continue }
            let child = try await Git(at: folder, executable: executable).inspect(
                ["status", "--porcelain=v1", "-z", "--untracked-files=normal"],
                limit: 1024, deadline: deadline, remaining: &remaining)
            guard child.out.isEmpty, child.err.isEmpty, !child.truncated else {
                throw Failure("A submodule has local changes or couldn’t be checked.")
            }
        }
    }

    /// Both the index and .gitmodules can name a directory. Never follow a link out of this checkout.
    func initializedSubmodule(_ path: String) throws -> URL? {
        let failure = Failure("Git couldn’t verify a local submodule path.")
        guard !path.isEmpty, !path.utf8.contains(0),
            !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: {
                $0.isEmpty || $0 == "." || $0 == ".." || $0.lowercased() == ".git"
            })
        else { throw failure }
        let folder = StorageLocation.physical(directory).appending(path: path, directoryHint: .isDirectory)
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw failure
        }
        defer { close(fd) }
        var info = stat()
        guard fstatat(fd, ".git", &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw failure
        }
        guard info.st_mode & S_IFMT == S_IFREG || info.st_mode & S_IFMT == S_IFDIR else { throw failure }
        return folder
    }

    private func invoke(
        _ arguments: [String], accepting: Set<Int32> = [0], input: Data? = nil,
        limit: Int, timeout: TimeInterval
    ) async throws -> CommandResult {
        try Task.checkCancellation()
        let options = [
            "--no-pager", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
            "-c", "maintenance.auto=false", "-c", "gc.auto=0", "-c", "core.quotePath=false",
            "-c", "diff.ignoreSubmodules=all", "-c", "commit.gpgSign=false",
        ]
        let result = try await Command.run(
            executable, options + settings + arguments, in: directory,
            environment: Self.environment.merging(extra) { _, rhs in rhs },
            input: input, timeout: timeout, limit: limit
        )
        guard accepting.contains(result.status) else {
            let error = String(decoding: result.err.prefix(1200), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if error.contains("not a git repository") {
                throw Failure("Choose a folder inside a local Git repository.")
            }
            if error.contains("xcode-select") || error.contains("xcrun: error") {
                throw Failure(
                    "Git needs the Xcode Command Line Tools. Install them with xcode-select --install in Terminal."
                )
            }
            throw Failure(
                error.isEmpty
                    ? "Git couldn’t complete the \(arguments.first ?? "repository") operation." : error)
        }
        return result
    }

    func bytes(_ arguments: [String], input: Data? = nil) async throws -> Data {
        let result = try await run(arguments, input: input)
        guard !result.truncated else {
            throw Failure("Git returned too much data to verify this repository.")
        }
        return result.out
    }

    @discardableResult
    func text(_ arguments: String...) async throws -> String {
        try await string(arguments)
    }

    func string(_ arguments: [String]) async throws -> String {
        let data = try await bytes(arguments)
        guard var value = String(data: data, encoding: .utf8) else {
            throw Failure("A Git path or reference is not valid UTF-8. Rename it to continue.")
        }
        if value.hasSuffix("\n") { value.removeLast() }
        return value
    }

    func fields(_ arguments: [String]) async throws -> [String] {
        try await bytes(arguments).nulFields()
    }
}

extension Data {
    func nulFields() throws -> [String] {
        try split(separator: UInt8(0)).map { field in
            guard let string = String(data: field, encoding: .utf8) else {
                throw Failure("A path in this repository is not valid UTF-8. Rename it to continue.")
            }
            return string
        }
    }
}

extension String {
    var isObjectID: Bool {
        (utf8.count == 40 || utf8.count == 64)
            && utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    package var shortHash: String { String(prefix(8)) }
}
