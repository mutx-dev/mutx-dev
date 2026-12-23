import Darwin
import Foundation

extension AgentRule {
    static let agentLogs = AgentRule(
        id: "agent-logs", title: "Agent logs",
        summary: "Codex and Claude Code log files, rotated logs and Claude debug logs.",
        group: .agents, safety: .regenerable, hours: 336, roots: logFolders,
        scan: { context in logFolders(context).flatMap { children(of: $0) { !$0.hasPrefix(".") } } },
        evidence: { url, context in
            guard logFolders(context).contains(where: { isChild(url, of: $0) }), let item = info(url),
                isFile(item)
            else { return nil }
            return logEvidence(url)
        })

    static func logFolders(_ context: TidyContext) -> [URL] {
        [".codex", ".claude"].flatMap { tool in
            ["log", "logs", "debug"].map { context.home.appending(path: tool).appending(path: $0) }
        }
    }

    static func logEvidence(_ url: URL) -> AgentEvidence? {
        let name = url.lastPathComponent
        let folder = url.deletingLastPathComponent()
        let directory = folder.lastPathComponent
        let tool = folder.deletingLastPathComponent().lastPathComponent
        let owner = tool == ".codex" ? "Codex" : "Claude Code"
        let lower = name.lowercased()
        guard !name.hasPrefix(".") else { return nil }
        if tool == ".claude", directory == "debug", lower.hasSuffix(".txt"),
            UUID(uuidString: String(name.dropLast(4))) != nil
        {
            return AgentEvidence(owner: owner, reason: "Claude debug log with a session UUID.")
        }
        if lower.hasSuffix(".log") {
            return AgentEvidence(owner: owner, reason: "Agent log in \(tool)/\(directory).")
        }
        if let dot = lower.lastIndex(of: "."), lower[..<dot].hasSuffix(".log") {
            let rotation = lower[lower.index(after: dot)...]
            if !rotation.isEmpty && rotation.utf8.allSatisfy({ (48...57).contains($0) }) {
                return AgentEvidence(owner: owner, reason: "Rotated agent log in \(tool)/\(directory).")
            }
        }
        return nil
    }

    static let codexEmptyWorktrees = AgentRule(
        id: "codex-empty-worktrees", title: "Empty Codex worktree folders",
        summary: "Folders in ~/.codex/worktrees that hold no checkout, at most Codex’s name marker.",
        group: .worktrees, safety: .regenerable, hours: 24, roots: { [codexWorktrees($0)] },
        scan: { context in children(of: codexWorktrees(context)) },
        evidence: { url, context in
            guard isChild(url, of: codexWorktrees(context)), let item = info(url), isDirectory(item),
                names(in: url).allSatisfy({ name in
                    [".codex-worktree-name", ".DS_Store"].contains(name)
                        && info(url.appending(path: name)).map(isFile) == true
                })
            else { return nil }
            return AgentEvidence(owner: "Codex", reason: "Codex left this worktree folder without a checkout.")
        })

    static func codexWorktrees(_ context: TidyContext) -> URL {
        context.home.appending(path: ".codex/worktrees")
    }

    static func npxCache(programs: @escaping @Sendable () -> [String]? = AgentPrograms.running) -> AgentRule {
        AgentRule(
            id: "npx-cache", title: "npx package installs",
            summary: "Packages that npx installed into ~/.npm/_npx, such as MCP servers, unused for two weeks.",
            group: .caches, safety: .recoverable, hours: 336, programs: programs, roots: { [npxFolder($0)] },
            scan: { context in children(of: npxFolder(context)) { isHex($0) } },
            evidence: { url, context in
                guard isChild(url, of: npxFolder(context)), isHex(url.lastPathComponent), let item = info(url),
                    isDirectory(item)
                else { return nil }
                return AgentEvidence(
                    owner: "npm", reason: "npx downloads this package again the next time it runs.")
            })
    }

    static func npxFolder(_ context: TidyContext) -> URL { context.home.appending(path: ".npm/_npx") }

    static func isHex(_ name: String) -> Bool {
        name.utf8.count >= 8 && name.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func codexRuntimeReleases(programs: @escaping @Sendable () -> [String]? = AgentPrograms.running)
        -> AgentRule
    {
        AgentRule(
            id: "codex-runtime-releases", title: "Old Codex releases",
            summary: "Codex standalone releases other than the current one and the newest previous one.",
            group: .caches, safety: .recoverable, hours: 168, programs: programs,
            roots: { [codexReleases($0)] },
            scan: { context in children(of: codexReleases(context)) { isVersion($0) } },
            evidence: { url, context in
                let releases = codexReleases(context)
                let name = url.lastPathComponent
                guard isChild(url, of: releases), isVersion(name), let item = info(url), isDirectory(item),
                    let current = currentCodexRelease(releases)
                else { return nil }
                let others = names(in: releases).filter { isVersion($0) && $0 != current }
                    .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
                guard name != current, name != others.first else { return nil }
                return AgentEvidence(
                    owner: "Codex",
                    reason: "Codex runs \(current) and keeps \(others.first ?? name) for rollback.")
            })
    }

    static func codexReleases(_ context: TidyContext) -> URL {
        context.home.appending(path: ".codex/packages/standalone/releases")
    }

    static func isVersion(_ name: String) -> Bool {
        name.first?.isASCII == true && name.first?.isNumber == true
    }

    /// The release the `current` link names. Nil when the link is missing or points elsewhere, so nothing qualifies.
    static func currentCodexRelease(_ releases: URL) -> String? {
        let standalone = releases.deletingLastPathComponent()
        let link = standalone.appending(path: "current")
        guard let item = info(link), item.st_mode & S_IFMT == S_IFLNK,
            let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)
        else { return nil }
        let resolved = (target.hasPrefix("/") ? URL(filePath: target) : standalone.appending(path: target))
            .standardized
        guard isChild(resolved, of: releases) else { return nil }
        return resolved.lastPathComponent
    }

    static let claudeOrphanTranscripts = AgentRule(
        id: "claude-orphan-transcripts", title: "Transcripts of deleted folders",
        summary: "Claude Code project transcripts whose recorded working folder no longer exists.",
        group: .agents, safety: .irreplaceable, hours: 168, roots: { [claudeProjects($0)] },
        scan: { context in children(of: claudeProjects(context)) { $0.hasPrefix("-") } },
        evidence: { url, context in
            guard isChild(url, of: claudeProjects(context)), url.lastPathComponent.hasPrefix("-"),
                let item = info(url), isDirectory(item)
            else { return nil }
            let folders = recordedFolders(inProject: url)
            guard !folders.isEmpty, folders.allSatisfy(isMissing) else { return nil }
            return AgentEvidence(
                owner: "Claude Code", reason: "The working folder these transcripts recorded no longer exists.")
        })

    static func claudeProjects(_ context: TidyContext) -> URL {
        context.home.appending(path: ".claude/projects")
    }

    /// Working folders recorded at the start of the three newest transcripts. Reads at most 64 KB of each.
    static func recordedFolders(inProject project: URL) -> [String] {
        let transcripts = names(in: project).filter { $0.hasSuffix(".jsonl") }.compactMap { name in
            let url = project.appending(path: name)
            return info(url).flatMap { isFile($0) ? (url, modifiedDate($0)) : nil }
        }
        return transcripts.sorted { ($0.1, $0.0.path) > ($1.1, $1.0.path) }.prefix(3).flatMap { transcript in
            head(transcript.0).map(recordedFolders) ?? []
        }
    }

    /// Values of `"cwd"` and `"relocatedCwd"` keys in JSON Lines text, without parsing the lines themselves.
    static func recordedFolders(_ data: Data) -> [String] {
        let bytes = [UInt8](data)
        func next(_ key: [UInt8], from index: Int) -> Int? {
            bytes.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress, index < buffer.count,
                    let match = memmem(base + index, buffer.count - index, key, key.count)
                else { return nil }
                return UnsafeRawPointer(match) - base
            }
        }
        var found = [String]()
        for key in [Array(#""cwd":"#.utf8), Array(#""relocatedCwd":"#.utf8)] {
            var index = 0
            while let match = next(key, from: index) {
                var start = match + key.count
                while start < bytes.count, bytes[start] == 0x20 { start += 1 }
                index = start
                guard start < bytes.count, bytes[start] == 0x22 else { continue }
                var end = start + 1
                while end < bytes.count, bytes[end] != 0x22 { end += bytes[end] == 0x5C ? 2 : 1 }
                guard end < bytes.count else { break }
                index = end + 1
                if let value = try? JSONSerialization.jsonObject(
                    with: Data(bytes[start...end]), options: .fragmentsAllowed) as? String,
                    value.hasPrefix("/")
                {
                    found.append(value)
                }
            }
        }
        return found
    }

    /// True only when the folder is certainly gone, not merely on an unmounted volume or unreadable.
    static func isMissing(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.hasPrefix("/Volumes/") else { return false }
        var item = stat()
        return lstat(path, &item) != 0 && errno == ENOENT
    }

    static func head(_ url: URL, limit: Int = 64 * 1024) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var item = stat()
        guard fstat(fd, &item) == 0, isFile(item) else { return nil }
        var data = Data(count: limit)
        var count = 0
        let complete = data.withUnsafeMutableBytes { buffer in
            while count < limit {
                let read = Darwin.read(fd, buffer.baseAddress! + count, limit - count)
                if read == 0 { return true }
                if read < 0 && errno != EINTR { return false }
                count += max(read, 0)
            }
            return true
        }
        return complete ? data.prefix(count) : nil
    }

    static let codexArchivedSessions = AgentRule(
        id: "codex-archived-sessions", title: "Archived Codex sessions",
        summary: "Codex session files someone archived more than 30 days ago.",
        group: .agents, safety: .irreplaceable, hours: 720, roots: { [codexArchive($0)] },
        scan: { context in children(of: codexArchive(context)) { isRollout($0) } },
        evidence: { url, context in
            guard isChild(url, of: codexArchive(context)), isRollout(url.lastPathComponent),
                let item = info(url),
                isFile(item)
            else { return nil }
            return AgentEvidence(owner: "Codex", reason: "An archived Codex session.")
        })

    static func codexArchive(_ context: TidyContext) -> URL {
        context.home.appending(path: ".codex/archived_sessions")
    }

    static let codexOldSessions = AgentRule(
        id: "codex-old-sessions", title: "Old Codex sessions",
        summary:
            "Codex session files in ~/.codex/sessions untouched for 60 days. Codex’s index and databases stay.",
        group: .agents, safety: .irreplaceable, mode: .off, hours: 1440, roots: { [codexSessions($0)] },
        scan: { context in
            let days = children(of: codexSessions(context)) { isNumber($0, 4) }
                .flatMap { children(of: $0) { isNumber($0, 2) } }
                .flatMap { children(of: $0) { isNumber($0, 2) } }
            return days.flatMap { children(of: $0, isRollout) }
        },
        evidence: { url, context in
            let day = url.deletingLastPathComponent()
            let month = day.deletingLastPathComponent()
            let year = month.deletingLastPathComponent()
            guard isChild(year, of: codexSessions(context)), isNumber(year.lastPathComponent, 4),
                isNumber(month.lastPathComponent, 2), isNumber(day.lastPathComponent, 2),
                isRollout(url.lastPathComponent), let item = info(url), isFile(item)
            else { return nil }
            return AgentEvidence(owner: "Codex", reason: "A Codex session that hasn’t changed in 60 days.")
        })

    static func codexSessions(_ context: TidyContext) -> URL { context.home.appending(path: ".codex/sessions") }

    static func isRollout(_ name: String) -> Bool {
        name.hasPrefix("rollout-") && (name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst"))
    }

    static func isNumber(_ name: String, _ length: Int) -> Bool {
        name.utf8.count == length && name.utf8.allSatisfy { (48...57).contains($0) }
    }

    static let screenshots = AgentRule(
        id: "screenshots", title: "Old screenshots",
        summary:
            "Images in ~/Pictures/Screenshots and its project folders older than 30 days. Never the Desktop.",
        group: .captures, safety: .irreplaceable, hours: 720, roots: { [screenshotFolder($0)] },
        scan: { context in screenshotImages(in: screenshotFolder(context), depth: 3) },
        evidence: { url, context in
            let root = screenshotFolder(context).pathComponents
            let parts = url.pathComponents
            guard parts.count > root.count, parts.count <= root.count + 4,
                Array(parts.prefix(root.count)) == root,
                !parts.dropFirst(root.count).contains(where: { $0.hasPrefix(".") }),
                isImage(url.lastPathComponent), let item = info(url), isFile(item)
            else { return nil }
            return AgentEvidence(owner: nil, reason: "Image in the Screenshots folder.")
        })

    static func screenshotFolder(_ context: TidyContext) -> URL {
        context.home.appending(path: "Pictures/Screenshots")
    }

    /// Images in `folder` and up to `depth` levels of real subfolders below it.
    static func screenshotImages(in folder: URL, depth: Int) -> [URL] {
        children(of: folder) { !$0.hasPrefix(".") }.flatMap { url -> [URL] in
            guard let item = info(url) else { return [] }
            if isDirectory(item) { return depth > 0 ? screenshotImages(in: url, depth: depth - 1) : [] }
            return isImage(url.lastPathComponent) ? [url] : []
        }
    }

    static func isImage(_ name: String) -> Bool {
        [".png", ".jpg", ".jpeg", ".webp"].contains(where: name.lowercased().hasSuffix)
    }

    static let diagnosticReports = AgentRule(
        id: "diagnostic-reports", title: "Old diagnostic reports",
        summary: "The user’s crash, hang and diagnostic reports older than 30 days.",
        group: .system, safety: .regenerable, hours: 720, roots: { [diagnosticFolder($0)] },
        scan: { context in children(of: diagnosticFolder(context)) { !$0.hasPrefix(".") } },
        evidence: { url, context in
            guard isChild(url, of: diagnosticFolder(context)), !url.lastPathComponent.hasPrefix("."),
                let item = info(url), isFile(item)
            else { return nil }
            return AgentEvidence(owner: "macOS", reason: "An old crash or diagnostic report.")
        })

    static func diagnosticFolder(_ context: TidyContext) -> URL {
        context.home.appending(path: "Library/Logs/DiagnosticReports")
    }
}
