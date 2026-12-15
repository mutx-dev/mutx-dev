import Foundation

enum GitHubRepo {
    static func components(of fullName: String) -> (owner: String, name: String)? {
        guard
            let match = fullName.wholeMatch(of: #/([A-Za-z0-9][A-Za-z0-9_-]{0,99})/([A-Za-z0-9._-]{1,100})/#),
            ![".", "..", ".git"].contains(match.2.lowercased())
        else { return nil }
        return (String(match.1), String(match.2))
    }
}

enum GitHub {
    private static var executable: String? {
        ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/opt/local/bin/gh"]
            .first(where: FileManager.default.isExecutableFile)
    }

    private static let install = Failure("Install GitHub CLI with brew install gh in Terminal, then try again.")
    private static let environment = [
        "GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1", "GH_TELEMETRY": "0",
    ]

    typealias RemoteCheck = @Sendable (RepositoryAudit) async throws -> Void

    /// Read the remote advertisement over HTTPS, outside the checkout. A tracking branch is only a local cache.
    static func checkRemote(_ audit: RepositoryAudit) async throws {
        guard let executable else { throw install }
        let fullName = "\(audit.owner)/\(audit.name)"
        guard GitHubRepo.components(of: fullName) != nil else {
            throw Failure("Invalid GitHub repository name.")
        }
        var git = Git(at: URL(fileURLWithPath: "/"))
        git.extra = environment
        git.extra["GIT_ALLOW_PROTOCOL"] = "https"
        git.settings = [
            "-c", "credential.https://github.com.helper=\(executable) auth git-credential",
            "-c", "http.followRedirects=false",
        ]
        let output: String
        do {
            output = try await git.string([
                "ls-remote", "--refs", "--heads", "--tags", "--", "https://github.com/\(fullName).git",
            ])
        } catch {
            try Task.checkCancellation()
            throw Failure(
                "Couldn’t verify this checkout on GitHub. Check the connection and GitHub CLI access.")
        }
        try verifyReferences(audit.requiredRefs, in: output)
    }

    static func verifyReferences(_ required: [String: String], in output: String) throws {
        let mismatch = Failure("GitHub doesn’t match every local branch and tag. Keep this checkout.")
        guard !required.isEmpty else { throw mismatch }
        var found = [String: String]()
        for line in output.split(separator: "\n") {
            let pair = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard pair.count == 2, String(pair[0]).isObjectID,
                found.updateValue(String(pair[0]), forKey: String(pair[1])) == nil
            else { throw mismatch }
        }
        guard required.allSatisfy({ found[$0.key] == $0.value }) else { throw mismatch }
    }
}
