import Darwin
import Foundation

extension TidyEngine {
    /// Rules for what agents and their tools leave in temporary folders, logs, transcripts and captures.
    package static var agentRules: [any TidyRule] {
        [
            AgentRule.pytestBasetemps(), AgentRule.temporaryToolFolders, AgentRule.nodeCompileCache(),
            AgentRule.automationCaptures, AgentRule.agentScratchWorkspaces(), AgentRule.claudeSessionTemp(),
            AgentRule.agentLogs, AgentRule.codexEmptyWorktrees, AgentRule.npxCache(),
            AgentRule.codexRuntimeReleases(),
            AgentRule.claudeOrphanTranscripts, AgentRule.codexArchivedSessions, AgentRule.codexOldSessions,
            AgentRule.screenshots, AgentRule.diagnosticReports,
        ]
    }
}

/// Why one path qualifies, beyond the shared gates.
struct AgentEvidence: Sendable {
    let owner: String?
    /// One sentence, ending with a period.
    let reason: String
}

/// A rule that trashes single files or folders. Each rule supplies where to look and its own evidence for one path;
/// the shared gates (ownership, symlinks, protection, liveness, idle time and identity) are applied here.
struct AgentRule: TidyRule {
    let id: String
    let title: String
    let summary: String
    let group: TidyGroup
    let safety: TidySafety
    let defaultMode: TidyMode
    let defaultHours: Int
    let roots: @Sendable (TidyContext) -> [URL]
    /// Paths worth a closer look. Listing only: nothing is opened or measured here.
    let scan: @Sendable (TidyContext) -> [URL]
    /// Rule evidence for one path, including that it still sits where the rule looks. Nil when it doesn't qualify.
    let evidence: @Sendable (URL, TidyContext) -> AgentEvidence?
    /// Refuse folders with a Git checkout anywhere inside: its uncommitted work belongs to the worktree rules.
    let refusesCheckouts: Bool
    /// Paths that running processes execute: executables and absolute arguments. Nil when some couldn't be read.
    /// Set for rules whose targets are programs, because a running program holds no open file in its own folder.
    let programs: (@Sendable () -> [String]?)?

    /// Longest time one rule may spend checking candidates before it reports that it stopped early.
    static let budget: TimeInterval = 300

    init(
        id: String, title: String, summary: String, group: TidyGroup, safety: TidySafety, mode: TidyMode? = nil,
        hours: Int, refusesCheckouts: Bool = false, programs: (@Sendable () -> [String]?)? = nil,
        roots: @escaping @Sendable (TidyContext) -> [URL],
        scan: @escaping @Sendable (TidyContext) -> [URL],
        evidence: @escaping @Sendable (URL, TidyContext) -> AgentEvidence?
    ) {
        self.id = id
        self.title = title
        self.summary = summary
        self.group = group
        self.safety = safety
        defaultMode = mode ?? (safety == .regenerable ? .automatic : .review)
        defaultHours = hours
        self.refusesCheckouts = refusesCheckouts
        self.programs = programs
        self.roots = roots
        self.scan = scan
        self.evidence = evidence
    }

    func territory(in context: TidyContext) -> [URL] { roots(context) }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        let deadline = Date().addingTimeInterval(Self.budget)
        let running = try runningPrograms()
        let candidates = scan(context)
        var findings = [TidyFinding]()
        for (index, url) in candidates.enumerated() {
            try Task.checkCancellation()
            guard Date() < deadline else {
                throw Failure(
                    "Stopped after \(Int(Self.budget / 60)) minutes with \(index) of \(candidates.count) checked."
                )
            }
            guard let finding = try? check(url, in: context, running: running, deadline: deadline) else {
                continue
            }
            findings.append(finding)
        }
        return findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let path = finding.path else {
            throw Failure("It isn’t a finding of this rule.")
        }
        let current = try check(
            URL(filePath: path), in: context, running: try runningPrograms(),
            deadline: Date().addingTimeInterval(Self.budget))
        guard current.fingerprint == finding.fingerprint else {
            throw Failure("It changed after MUTX found it.")
        }
    }

    private func runningPrograms() throws -> [String] {
        guard let programs else { return [] }
        guard let running = programs() else { throw Failure("MUTX couldn’t read every running program.") }
        return running
    }

    private func check(_ url: URL, in context: TidyContext, running: [String], deadline: Date) throws
        -> TidyFinding
    {
        if let blocker = context.blocker(for: url) { throw Failure(blocker) }
        guard let info = Self.info(url), Self.isPlain(info),
            let parent = Self.info(url.deletingLastPathComponent()), parent.st_dev == info.st_dev
        else { throw Failure("It isn’t a plain file or folder on this volume.") }
        guard let evidence = evidence(url, context) else { throw Failure("It no longer matches this rule.") }
        if let program = running.first(where: { $0 == url.path || $0.hasPrefix(url.path + "/") }) {
            throw Failure("A running process uses \(program).")
        }
        let fingerprint = try Fingerprint.of(url)
        let itemDeadline = min(deadline, Date().addingTimeInterval(30))
        let activity = Self.activity(url, deadline: itemDeadline)
        guard activity.complete else { throw Failure("MUTX couldn’t read all of it.") }
        if refusesCheckouts && activity.checkout { throw Failure("A Git checkout sits inside it.") }
        let hours = context.hours(for: self)
        guard let newest = activity.newest, newest <= context.now.addingTimeInterval(-Double(hours) * 3600)
        else {
            throw Failure("It was used in the last \(Self.age(Double(hours) * 3600)).")
        }
        let stats = TreeStats.measure(url, deadline: itemDeadline)
        guard stats.complete else { throw Failure("MUTX couldn’t read all of it.") }
        try Fingerprint.verify(url, fingerprint)
        return TidyFinding(
            rule: id, path: url.path, title: url.lastPathComponent,
            detail: evidence.reason + " Last activity \(Self.age(context.now.timeIntervalSince(newest))) ago.",
            bytes: stats.bytes, lastActivity: newest, owner: evidence.owner, action: .trash,
            fingerprint: fingerprint)
    }
}

extension AgentRule {
    static func info(_ url: URL) -> stat? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info : nil
    }

    static func isDirectory(_ info: stat) -> Bool { info.st_mode & S_IFMT == S_IFDIR }
    static func isFile(_ info: stat) -> Bool { info.st_mode & S_IFMT == S_IFREG }

    /// A directory, or a regular file with a single link that isn't locked or a cloud placeholder.
    static func isPlain(_ info: stat) -> Bool {
        let locked =
            UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE) | UInt32(UF_APPEND) | UInt32(SF_APPEND)
            | UInt32(SF_DATALESS)
        guard info.st_flags & locked == 0 else { return false }
        return isDirectory(info) || (isFile(info) && info.st_nlink == 1)
    }

    /// Names in `directory`, without following it if it is a link. Empty when it can't be listed.
    static func names(in directory: URL) -> [String] {
        guard let info = info(directory), isDirectory(info) else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    static func children(of directory: URL, _ include: (String) -> Bool = { _ in true }) -> [URL] {
        names(in: directory).filter(include).map { directory.appending(path: $0) }
    }

    /// True when `url` sits directly in `directory`.
    static func isChild(_ url: URL, of directory: URL) -> Bool {
        url.deletingLastPathComponent().path == directory.path
    }

    /// Newest change of anything in the tree, counting ctime because copies and unpacked archives (`cp -p`,
    /// `rsync -a`, `tar x`, `ditto`) keep old mtimes, and renames such as archiving don't touch mtime at all.
    /// Also notes any `.git` entry. Walks physically on one device; a cut-off walk is incomplete.
    static func activity(_ url: URL, deadline: Date) -> (newest: Date?, checkout: Bool, complete: Bool) {
        var newest: Date?
        var checkout = false
        let path = url.path
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return (nil, false, false) }
        let paths = [strdup(path), nil]
        defer { free(paths[0]) }
        guard
            let stream = fts_open(
                paths.map { UnsafeMutablePointer($0) }, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil)
        else { return (nil, false, false) }
        defer { fts_close(stream) }
        var count = 0
        while let entry = fts_read(stream) {
            count += 1
            if count & 1023 == 0 && Date() > deadline { return (newest, checkout, false) }
            switch Int32(entry.pointee.fts_info) {
            case FTS_DNR, FTS_ERR, FTS_NS: return (newest, checkout, false)
            case FTS_DP: continue
            default: break
            }
            if entry.pointee.fts_level > 0, String(cString: entry.pointee.fts_path).hasSuffix("/.git") {
                checkout = true
            }
            guard let item = entry.pointee.fts_statp?.pointee else { return (newest, checkout, false) }
            let changed = Date(
                timeIntervalSince1970: TimeInterval(max(item.st_mtimespec.tv_sec, item.st_ctimespec.tv_sec)))
            if newest.map({ changed > $0 }) ?? true { newest = changed }
        }
        return (newest, checkout, true)
    }

    static func matches(_ name: String, _ pattern: String) -> Bool { fnmatch(pattern, name, 0) == 0 }

    static func age(_ seconds: TimeInterval) -> String {
        let hours = max(0, Int(seconds / 3600))
        if hours >= 48 { return "\(hours / 24) days" }
        return hours == 1 ? "1 hour" : "\(hours) hours"
    }
}
