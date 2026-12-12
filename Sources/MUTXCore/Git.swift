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
        "GIT_AUTHOR_NAME": "MUTX", "GIT_AUTHOR_EMAIL": "preview@mutx.invalid",
        "GIT_COMMITTER_NAME": "MUTX", "GIT_COMMITTER_EMAIL": "preview@mutx.invalid",
    ]

    func run(
        _ arguments: [String], accepting: Set<Int32> = [0], input: Data? = nil,
        limit: Int = 16 * 1024 * 1024, timeout: TimeInterval = 60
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
            if error.contains("unrelated histories") {
                throw Failure(
                    "These branches have no common ancestor. Choose a related branch or a different base.")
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

    // Only the scalar checkout settings belong in the private index. In
    // particular, never import repository hooks, filters or merge drivers.
    func checkoutSettings() async throws -> [String] {
        let keys = ["core.filemode", "core.symlinks", "core.autocrlf", "core.eol"]
        let result = try await run(
            ["config", "--null", "--get-regexp", #"^core\.(filemode|symlinks|autocrlf|eol)$"#],
            accepting: [0, 1])
        guard !result.truncated else { throw Failure("Couldn’t read this checkout’s Git settings.") }
        var config = [String]()
        for record in try result.out.nulFields() {
            let pair = record.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(pair[0])
            let value = pair.count == 1 ? "true" : pair[1].lowercased()
            guard keys.contains(key) else { continue }
            config += ["-c", key + "=" + value]
        }
        return config
    }

    func bytes(_ arguments: [String], input: Data? = nil) async throws -> Data {
        let result = try await run(arguments, input: input)
        guard !result.truncated else {
            throw Failure("Git returned too much data to preview reliably. Try a smaller set of changes.")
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
