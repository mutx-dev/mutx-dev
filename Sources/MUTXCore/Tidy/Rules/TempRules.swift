import Darwin
import Foundation

extension AgentRule {
    /// pytest puts its base temps in `$TMPDIR`, or in `/private/tmp` when `TMPDIR` is unset or `/tmp`.
    static func pytestBasetemps(sharedTemporary: URL = URL(filePath: "/private/tmp")) -> AgentRule {
        AgentRule(
            id: "pytest-basetemps", title: "pytest base temps",
            summary:
                "Numbered pytest base temps beyond the newest three, except the one pytest-current points to.",
            group: .temporary, safety: .regenerable, hours: 6,
            roots: { pytestRoots([$0.temporary, sharedTemporary]) },
            scan: { context in
                pytestRoots([context.temporary, sharedTemporary]).flatMap {
                    children(of: $0) { pytestNumber($0) != nil }
                }
            },
            evidence: { url, context in
                let root = url.deletingLastPathComponent()
                guard [context.temporary, sharedTemporary].contains(where: { isChild(root, of: $0) }),
                    root.lastPathComponent.hasPrefix("pytest-of-"),
                    let number = pytestNumber(url.lastPathComponent),
                    let item = info(url), isDirectory(item)
                else { return nil }
                let newest = names(in: root).compactMap(pytestNumber).sorted(by: >).prefix(3)
                guard !newest.contains(number) else { return nil }
                let current = root.appending(path: "pytest-current")
                if let link = info(current) {
                    // An unreadable marker means the current run is unknown, so nothing qualifies.
                    guard link.st_mode & S_IFMT == S_IFLNK,
                        let target = try? FileManager.default.destinationOfSymbolicLink(atPath: current.path),
                        URL(filePath: target).lastPathComponent != url.lastPathComponent
                    else { return nil }
                }
                return AgentEvidence(
                    owner: "pytest",
                    reason:
                        "pytest keeps its newest three base temps; this is an older one and not the current run."
                )
            })
    }

    static let temporaryToolFolders = AgentRule(
        id: "temporary-tool-folders", title: "Tool scratch in temporary storage",
        summary:
            "Scratch folders and files that Foundation, Python, mktemp, Playwright, Puppeteer, uv, Swift, "
            + "xcrun, Instruments and tsx create directly in the user’s temporary folder.",
        group: .temporary, safety: .regenerable, hours: 24, refusesCheckouts: true, roots: { [$0.temporary] },
        scan: { context in children(of: context.temporary) { toolOwner($0) != nil } },
        evidence: { url, context in
            guard isChild(url, of: context.temporary), let owner = toolOwner(url.lastPathComponent) else {
                return nil
            }
            return AgentEvidence(owner: owner, reason: "\(owner) names its scratch like this and recreates it.")
        })

    /// Name patterns (fnmatch) of scratch that tools create in `$TMPDIR`, with the tool that owns them.
    static let toolPatterns: [(pattern: String, owner: String)] = [
        ("TemporaryDirectory.?*", "Foundation"),
        ("tmp." + String(repeating: "[A-Za-z0-9]", count: 10), "mktemp"),
        ("playwright_*profile-?*", "Playwright"),
        ("playwright-artifacts-?*", "Playwright"),
        ("puppeteer_dev_*profile-?*", "Puppeteer"),
        ("uv-?*", "uv"),
        ("swift-?*", "Swift"),
        ("xcrun_db*", "xcrun"),
        ("instruments*.ktrace", "Instruments"),
        ("tsx-[0-9]*", "tsx"),
    ]

    static func toolOwner(_ name: String) -> String? {
        isPythonTemporary(name) ? "Python" : toolPatterns.first { matches(name, $0.pattern) }?.owner
    }

    /// Python's `tempfile` names: "tmp", at least six of `[a-z0-9_]`, then the caller's suffix if any (`.json`).
    static func isPythonTemporary(_ name: String) -> Bool {
        guard name.hasPrefix("tmp") else { return false }
        let rest = name.dropFirst(3)
        let random = rest.prefix { $0 == "_" || ($0.isASCII && ($0.isLowercase || $0.isNumber)) }
        let suffix = rest.dropFirst(random.count)
        return random.count >= 6
            && (suffix.isEmpty
                || (suffix.count > 1 && suffix.first == "." && suffix.dropFirst().allSatisfy(\.isASCII)
                    && suffix.dropFirst().allSatisfy { $0.isLetter || $0.isNumber }))
    }

    /// Node writes its compile cache to `$TMPDIR`, or to `/private/tmp` when `TMPDIR` is unset.
    static func nodeCompileCache(sharedTemporary: URL = URL(filePath: "/private/tmp")) -> AgentRule {
        let caches = { @Sendable (context: TidyContext) in
            [context.temporary, sharedTemporary].map { $0.appending(path: "node-compile-cache") }
        }
        return AgentRule(
            id: "node-compile-cache", title: "Node compile cache",
            summary: "Per-version folders of Node’s compile cache in temporary storage.",
            group: .caches, safety: .regenerable, hours: 168, roots: caches,
            scan: { context in caches(context).flatMap { children(of: $0) { $0.hasPrefix("v") } } },
            evidence: { url, context in
                guard caches(context).contains(where: { isChild(url, of: $0) }),
                    url.lastPathComponent.hasPrefix("v"),
                    let item = info(url), isDirectory(item)
                else { return nil }
                return AgentEvidence(
                    owner: "Node.js", reason: "Node rebuilds its compile cache when it next runs.")
            })
    }

    static let automationCaptures = AgentRule(
        id: "automation-captures", title: "Automation captures",
        summary:
            "Screenshots that Codex and Playwright leave directly in the user’s temporary folder.",
        group: .captures, safety: .regenerable, hours: 24, roots: { [$0.temporary] },
        scan: { context in children(of: context.temporary) { captureOwner($0) != nil } },
        evidence: { url, context in
            guard isChild(url, of: context.temporary), let owner = captureOwner(url.lastPathComponent),
                let item = info(url), isFile(item)
            else { return nil }
            return AgentEvidence(owner: owner, reason: "Named automation capture in user temporary storage.")
        })

    static func captureOwner(_ name: String) -> String? {
        let lower = name.lowercased()
        guard [".png", ".jpg", ".jpeg", ".webp"].contains(where: lower.hasSuffix) else { return nil }
        let prefixes = [
            ("codex-screenshot-", "Codex"), ("codex-capture-", "Codex"),
            ("playwright-screenshot-", "Playwright"), ("playwright-capture-", "Playwright"),
        ]
        return prefixes.first { lower.hasPrefix($0.0) }?.1
    }

    /// Scratch that agents create with `mktemp` and similar in the shared `/private/tmp`.
    static func agentScratchWorkspaces(sharedTemporary: URL = URL(filePath: "/private/tmp")) -> AgentRule {
        AgentRule(
            id: "agent-scratch-workspaces", title: "Agent scratch in /private/tmp",
            summary:
                "The user’s own folders and logs in /private/tmp that hold no Git checkout, sockets or system "
                + "items.",
            group: .temporary, safety: .regenerable, hours: 48, refusesCheckouts: true,
            roots: { _ in [sharedTemporary] },
            scan: { _ in children(of: sharedTemporary) { !isReservedScratch($0) } },
            evidence: { url, _ in
                guard isChild(url, of: sharedTemporary), !isReservedScratch(url.lastPathComponent),
                    let item = info(url)
                else { return nil }
                if isFile(item) {
                    // Other loose files are often an agent's only copy of a patch or script.
                    guard isThrowawayFile(url.lastPathComponent) else { return nil }
                    return AgentEvidence(
                        owner: nil, reason: "A log or marker file in /private/tmp that no process holds.")
                }
                // Sticky folders are shared drop boxes, and sockets belong to servers that may be idle. Empty folders
                // free nothing and are often where a running app will create its socket next.
                let contents = names(in: url)
                guard isDirectory(item), item.st_mode & S_ISVTX == 0, !contents.isEmpty,
                    !contents.contains(where: { name in
                        info(url.appending(path: name)).map { isFile($0) || isDirectory($0) } != true
                    })
                else { return nil }
                return AgentEvidence(
                    owner: nil,
                    reason: "A scratch folder in /private/tmp that holds no Git checkout and no process holds.")
            })
    }

    static func isThrowawayFile(_ name: String) -> Bool {
        name.hasSuffix(".log") || (name.hasPrefix("claude-") && name.hasSuffix("-cwd"))
    }

    /// System items, other rules' folders, and per-user runtime folders that apps name after the uid
    /// (`codex-daemon-501`, `ccd-ssh.501`) to hold sockets they create later.
    static func isReservedScratch(_ name: String) -> Bool {
        let uid = String(getuid())
        return name.hasPrefix(".") || name.hasSuffix(uid) || name == "node-compile-cache"
            || ["com.", "launchd", "tmux-", "powerlog", "pytest-of-"].contains(where: name.hasPrefix)
            || [".pid", ".lock", ".sock", ".socket"].contains(where: name.hasSuffix)
    }

    /// Claude Code's per-session scratch: `/private/tmp/claude-<uid>/<project slug>/<session id>`.
    static func claudeSessionTemp(sharedTemporary: URL = URL(filePath: "/private/tmp")) -> AgentRule {
        let root = sharedTemporary.appending(path: "claude-\(getuid())")
        return AgentRule(
            id: "claude-session-temp", title: "Claude Code session scratch",
            summary: "Claude Code’s per-session temporary folders, and project folders there that are empty.",
            group: .temporary, safety: .regenerable, hours: 168, refusesCheckouts: true, roots: { _ in [root] },
            scan: { _ in
                children(of: root) { $0.hasPrefix("-") }.flatMap { project in
                    let sessions = children(of: project) { UUID(uuidString: $0) != nil }
                    return names(in: project).isEmpty ? [project] : sessions
                }
            },
            evidence: { url, context in
                guard let item = info(url), isDirectory(item) else { return nil }
                let project = url.deletingLastPathComponent()
                if UUID(uuidString: url.lastPathComponent) != nil, isChild(project, of: root),
                    project.lastPathComponent.hasPrefix("-")
                {
                    // A session may sit idle without holding anything here; its transcript shows it is still used.
                    let hours = context.policy.hours["claude-session-temp"] ?? 168
                    let since = context.now.addingTimeInterval(-Double(hours) * 3600)
                    guard !claudeTranscripts(url.lastPathComponent, context).contains(where: { $0 > since })
                    else {
                        return nil
                    }
                    return AgentEvidence(
                        owner: "Claude Code", reason: "Scratch of an idle Claude Code session.")
                }
                guard isChild(url, of: root), url.lastPathComponent.hasPrefix("-"), names(in: url).isEmpty
                else {
                    return nil
                }
                return AgentEvidence(
                    owner: "Claude Code", reason: "An empty Claude Code project scratch folder.")
            })
    }

    /// Last change of each transcript of `session`. Its project folder can differ from the scratch folder's.
    static func claudeTranscripts(_ session: String, _ context: TidyContext) -> [Date] {
        children(of: claudeProjects(context)).compactMap { project in
            info(project.appending(path: session + ".jsonl")).map {
                Date(timeIntervalSince1970: TimeInterval(max($0.st_mtimespec.tv_sec, $0.st_ctimespec.tv_sec)))
            }
        }
    }

    static func pytestRoots(_ folders: [URL]) -> [URL] {
        folders.flatMap { folder in
            let own = folder.appending(path: "pytest-of-\(NSUserName())")
            let found = children(of: folder) { $0.hasPrefix("pytest-of-") }
            return found.contains { $0.path == own.path } ? found : [own] + found
        }
    }

    static func pytestNumber(_ name: String) -> Int? {
        guard name.hasPrefix("pytest-") else { return nil }
        let digits = name.dropFirst(7)
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(digits)
    }
}
