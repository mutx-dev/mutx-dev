import Darwin
import Foundation
import MUTXCore

/// Advisory `flock`s shared by every MUTX process: the app, the CLI, hooks, the LaunchAgent and MCP servers.
enum FileLock {
    /// Waits for the lock and returns the descriptor holding it.
    static func hold(_ file: URL) throws -> Int32 {
        let descriptor = try openLock(file)
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else { throw closing(descriptor) }
        }
        return descriptor
    }

    /// The descriptor holding the lock, or nil when another process holds it.
    static func attempt(_ file: URL) throws -> Int32? {
        let descriptor = try openLock(file)
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK {
                close(descriptor)
                return nil
            }
            throw closing(descriptor)
        }
        return descriptor
    }

    private static func openLock(_ file: URL) throws -> Int32 {
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(file.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return descriptor
    }

    private static func closing(_ descriptor: Int32) -> POSIXError {
        let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        close(descriptor)
        return error
    }

    static func release(_ descriptor: Int32) { close(descriptor) }

    /// Held by tidy, apply and undo, so runs never overlap on the journal, the Trash or the status file.
    static func runs(in support: URL) -> URL { support.appending(path: "tidy.lock") }
    /// Held by every writer of `policy.json`, which re-reads the file under it.
    static func policy(beside file: URL) -> URL {
        file.deletingLastPathComponent().appending(path: "policy.lock")
    }
}

enum PolicyFile {
    /// Adds paths to the protected list. Edits only that key of the file as it is on disk, under the policy lock,
    /// so a hand-edited file keeps every other setting and a concurrent writer's change survives.
    /// Refuses, changing nothing, when the file exists but isn't a JSON object with a list of paths.
    static func protect(_ paths: [String], in file: URL) throws -> (added: [String], readable: Bool) {
        let lock = try FileLock.hold(FileLock.policy(beside: file))
        defer { FileLock.release(lock) }
        var object: [String: Any]
        if FileManager.default.fileExists(atPath: file.path) {
            guard let parsed = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
            else { throw Failure("\(file.path) isn’t a JSON object. MUTX left it unchanged.") }
            object = parsed
        } else {
            object =
                try JSONSerialization.jsonObject(with: JSONEncoder().encode(TidyPolicy())) as? [String: Any]
                ?? [:]
        }
        guard let protected = (object["protected"] ?? [String]()) as? [String] else {
            throw Failure("“protected” in \(file.path) isn’t a list of paths. MUTX left it unchanged.")
        }
        let added = paths.reduce(into: [String]()) { list, path in
            if !protected.contains(path) && !list.contains(path) { list.append(path) }
        }
        guard !added.isEmpty else { return ([], readable(file)) }
        object["protected"] = protected + added
        try JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ).write(to: file, options: .atomic)
        return (added, readable(file))
    }

    /// False when the policy loader can't decode the file and falls back to defaults, protections included.
    private static func readable(_ file: URL) -> Bool {
        (try? JSONDecoder().decode(TidyPolicy.self, from: Data(contentsOf: file))) != nil
    }
}

enum Attendance {
    /// Variables coding agents set in the shells they run. Best effort: the terminal check is the main gate.
    static let agentVariables = [
        "AI_AGENT", "CLAUDECODE", "CODEX_SANDBOX", "CODEX_THREAD_ID", "CURSOR_AGENT", "GEMINI_CLI",
    ]

    /// True only for a person at a terminal: both ends are TTYs and no agent harness is in the environment.
    static func attended(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        isatty(0) == 1 && isatty(1) == 1 && !agentVariables.contains { environment[$0] != nil }
    }

    /// Lists what needs approval on stderr, so `--json` output stays clean, and waits for “yes”.
    static func confirm(_ listing: String) -> Bool {
        FileHandle.standardError.write(Data((listing + "\nType yes to apply these: ").utf8))
        return readLine()?.trimmingCharacters(in: .whitespaces).lowercased() == "yes"
    }
}
