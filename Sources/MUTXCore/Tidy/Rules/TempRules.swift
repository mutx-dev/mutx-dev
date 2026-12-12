import Darwin
import Foundation

extension AgentRule {
    static let pytestBasetemps = AgentRule(
        id: "pytest-basetemps", title: "pytest base temps",
        summary: "Numbered pytest base temps beyond the newest three, except the one pytest-current points to.",
        group: .temporary, safety: .regenerable, hours: 6, roots: pytestRoots,
        scan: { context in pytestRoots(context).flatMap { children(of: $0) { pytestNumber($0) != nil } } },
        evidence: { url, context in
            let root = url.deletingLastPathComponent()
            guard isChild(root, of: context.temporary), root.lastPathComponent.hasPrefix("pytest-of-"),
                let number = pytestNumber(url.lastPathComponent), let item = info(url), isDirectory(item)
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
                    "pytest keeps its newest three base temps; this is an older one and not the current run.")
        })

    static let temporaryToolFolders = AgentRule(
        id: "temporary-tool-folders", title: "Tool scratch in temporary storage",
        summary:
            "Scratch folders and files that Foundation, Python, mktemp, Playwright, Puppeteer, uv, Swift and "
            + "xcrun create directly in the user’s temporary folder.",
        group: .temporary, safety: .regenerable, hours: 24, roots: { [$0.temporary] },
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
        ("tmp" + String(repeating: "[a-z0-9_]", count: 8), "Python"),
        ("tmp." + String(repeating: "[A-Za-z0-9]", count: 10), "mktemp"),
        ("playwright_*profile-?*", "Playwright"),
        ("playwright-artifacts-?*", "Playwright"),
        ("puppeteer_dev_*profile-?*", "Puppeteer"),
        ("uv-?*", "uv"),
        ("swift-?*", "Swift"),
        ("xcrun_db*", "xcrun"),
    ]

    static func toolOwner(_ name: String) -> String? {
        toolPatterns.first { matches(name, $0.pattern) }?.owner
    }

    static let nodeCompileCache = AgentRule(
        id: "node-compile-cache", title: "Node compile cache",
        summary: "Per-version folders of Node’s compile cache in the user’s temporary folder.",
        group: .caches, safety: .regenerable, hours: 168,
        roots: { [$0.temporary.appending(path: "node-compile-cache")] },
        scan: { context in
            children(of: context.temporary.appending(path: "node-compile-cache")) { $0.hasPrefix("v") }
        },
        evidence: { url, context in
            guard isChild(url, of: context.temporary.appending(path: "node-compile-cache")),
                url.lastPathComponent.hasPrefix("v"), let item = info(url), isDirectory(item)
            else { return nil }
            return AgentEvidence(owner: "Node.js", reason: "Node rebuilds its compile cache when it next runs.")
        })

    static let automationCaptures = AgentRule(
        id: "automation-captures", title: "Automation captures",
        summary:
            "Screenshots and pasted images that Codex and Playwright leave directly in the user’s temporary "
            + "folder.",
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
            ("codex-screenshot-", "Codex"), ("codex-capture-", "Codex"), ("codex-clipboard-", "Codex"),
            ("playwright-screenshot-", "Playwright"), ("playwright-capture-", "Playwright"),
        ]
        return prefixes.first { lower.hasPrefix($0.0) }?.1
    }

    /// Loose scratch that agents create with `mktemp` and similar in the shared `/private/tmp`.
    static func agentScratchWorkspaces(sharedTemporary: URL = URL(filePath: "/private/tmp")) -> AgentRule {
        AgentRule(
            id: "agent-scratch-workspaces", title: "Agent scratch in /private/tmp",
            summary: "The user’s own folders and files in /private/tmp that aren’t Git worktrees, sockets or "
                + "system items.",
            group: .temporary, safety: .regenerable, hours: 48, roots: { _ in [sharedTemporary] },
            scan: { _ in children(of: sharedTemporary) { !isReservedScratch($0) } },
            evidence: { url, _ in
                guard isChild(url, of: sharedTemporary), !isReservedScratch(url.lastPathComponent),
                    let item = info(url)
                else { return nil }
                if isFile(item) {
                    return AgentEvidence(
                        owner: nil, reason: "A loose file in /private/tmp that no process holds.")
                }
                // Sticky folders are shared drop boxes, and sockets belong to servers that may be idle.
                guard isDirectory(item), item.st_mode & S_ISVTX == 0, info(url.appending(path: ".git")) == nil,
                    !names(in: url).contains(where: { name in
                        info(url.appending(path: name)).map { isFile($0) || isDirectory($0) } != true
                    })
                else { return nil }
                return AgentEvidence(
                    owner: nil,
                    reason: "A scratch folder in /private/tmp that isn’t a Git checkout and no process holds.")
            })
    }

    static func isReservedScratch(_ name: String) -> Bool {
        name.hasPrefix(".") || name == "claude-\(getuid())"
            || ["com.", "launchd", "tmux-", "powerlog"].contains(where: name.hasPrefix)
            || [".pid", ".lock", ".sock", ".socket"].contains(where: name.hasSuffix)
    }

    /// Claude Code's per-session scratch: `/private/tmp/claude-<uid>/<project slug>/<session id>`.
    static func claudeSessionTemp(sharedTemporary: URL = URL(filePath: "/private/tmp")) -> AgentRule {
        let root = sharedTemporary.appending(path: "claude-\(getuid())")
        return AgentRule(
            id: "claude-session-temp", title: "Claude Code session scratch",
            summary: "Claude Code’s per-session temporary folders, and project folders there that are empty.",
            group: .temporary, safety: .regenerable, hours: 24, roots: { _ in [root] },
            scan: { _ in
                children(of: root) { $0.hasPrefix("-") }.flatMap { project in
                    let sessions = children(of: project) { UUID(uuidString: $0) != nil }
                    return names(in: project).isEmpty ? [project] : sessions
                }
            },
            evidence: { url, _ in
                guard let item = info(url), isDirectory(item) else { return nil }
                let project = url.deletingLastPathComponent()
                if UUID(uuidString: url.lastPathComponent) != nil, isChild(project, of: root),
                    project.lastPathComponent.hasPrefix("-")
                {
                    return AgentEvidence(owner: "Claude Code", reason: "Scratch of a Claude Code session.")
                }
                guard isChild(url, of: root), url.lastPathComponent.hasPrefix("-"), names(in: url).isEmpty
                else {
                    return nil
                }
                return AgentEvidence(
                    owner: "Claude Code", reason: "An empty Claude Code project scratch folder.")
            })
    }

    static func pytestRoots(_ context: TidyContext) -> [URL] {
        let own = context.temporary.appending(path: "pytest-of-\(NSUserName())")
        let found = children(of: context.temporary) { $0.hasPrefix("pytest-of-") }
        return found.contains { $0.path == own.path } ? found : [own] + found
    }

    static func pytestNumber(_ name: String) -> Int? {
        guard name.hasPrefix("pytest-") else { return nil }
        let digits = name.dropFirst(7)
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(digits)
    }
}
