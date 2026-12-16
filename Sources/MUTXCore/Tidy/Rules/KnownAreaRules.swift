import Darwin
import Foundation

extension TidyEngine {
    /// Rules for places agents and dev tools fill that no other rule owns: caches they rebuild or fetch again, and
    /// models, virtual machines, toolchains and app data that MUTX explains but keeps.
    static var areaRules: [any TidyRule] {
        [
            IdleCacheRule.appCaches, IdleCacheRule.downloadCaches, AgentRule.agentAppLogs,
            IdleCacheRule.xcodeCaches, AgentRule.ideCaches, AgentRule.devToolLogs, AgentRule.electronAppCaches,
            AgentRule.xcodeArchives, AgentRule.deviceBackups, AreaReportRule.localModels,
            AreaReportRule.virtualMachines, AreaReportRule.toolchains, AreaReportRule.agentData,
            ProjectContextRule(),
        ]
    }
}

/// A folder in home that a known tool owns.
struct KnownArea: Sendable {
    /// Relative to home.
    let path: String
    let owner: String
    /// One sentence for findings: why it's kept, or how the tool itself reclaims it.
    let note: String
    /// Report each entry this many levels below `path`, such as one finding per model. 0 reports the folder.
    var depth = 0
    /// False when other rules already list what's inside, so the area only counts toward coverage.
    var report = true
    /// Entries at `depth` to leave out, such as the toolchain in use.
    var skip: (@Sendable (URL) -> Bool)?

    func url(_ home: URL) -> URL { home.appending(path: path, directoryHint: .isDirectory) }
}

/// Each present area with its size, so held space is never a mystery. Removable areas go to the Trash only from a
/// reviewed Deep or MOAB cleanup; the rest are explained and kept.
struct AreaReportRule: TidyRule {
    let id: String
    let title: String
    let summary: String
    let group: TidyGroup
    let safety: TidySafety
    let defaultHours = 0
    let areas: [KnownArea]
    /// Downloads a tool fetches again, such as models and toolchains. Other areas hold state their tool manages.
    var removable = false
    /// Smaller entries aren't worth a line.
    static let minimum: Int64 = 1 << 20

    func territory(in context: TidyContext) -> [URL] { areas.map { $0.url(context.home) } }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        try localFindings(in: context)
    }

    /// The thread-local policy also covers opening roots and listing model directories before TreeStats runs.
    private func localFindings(in context: TidyContext) throws -> [TidyFinding] {
        let kind = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(kind, IOPOL_SCOPE_THREAD)
        guard previous >= 0, setiopolicy_np(kind, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        else { throw Failure("MUTX couldn’t limit this check to local files.") }
        defer { setiopolicy_np(kind, IOPOL_SCOPE_THREAD, previous) }
        guard let home = Toolchain.info(context.home) else { return [] }
        var findings = [TidyFinding]()
        var reported = Set<DiskKey>()
        for area in areas where area.report {
            try Task.checkCancellation()
            let root = area.url(context.home)
            guard !AppData.closed(root.path), let (fd, key) = try? openRoot(root) else { continue }
            defer { close(fd) }
            var info = stat()
            guard key.device == home.st_dev, fstat(fd, &info) == 0 else { continue }
            for entry in entries(ToolchainEntry(url: root, info: info), depth: area.depth) {
                try Task.checkCancellation()
                let url = entry.url
                guard !context.policy.protects(url), area.skip?(url) != true,
                    reported.insert(DiskKey(entry.info)).inserted
                else { continue }
                let stats = TreeStats.measure(url, deadline: Date().addingTimeInterval(20))
                guard stats.bytes >= Self.minimum, let fingerprint = try? Fingerprint.of(url) else { continue }
                let relative = url.path.dropFirst(root.path.count + 1)
                findings.append(
                    TidyFinding(
                        rule: id, path: url.path,
                        title: relative.isEmpty
                            ? "\(area.owner): ~/\(area.path)" : "\(area.owner): \(relative)",
                        detail: area.note + (stats.complete ? "" : " MUTX couldn’t measure all of it."),
                        bytes: stats.bytes, lastActivity: stats.newest, owner: area.owner,
                        action: removable ? .trash : .report,
                        fingerprint: fingerprint))
            }
        }
        return findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard removable, let url = finding.url else {
            throw Failure("MUTX only reports this; it never acts on it.")
        }
        try Fingerprint.verify(url, finding.fingerprint)
        if let reason = context.blocker(for: url) { throw Failure(reason) }
        if let holder = context.liveness.holder(of: url) { throw Failure("\(holder.name) is using it.") }
    }

    /// Only list local folders. Keep hidden names, links and special files out of the results.
    private func entries(_ entry: ToolchainEntry, depth: Int) -> [ToolchainEntry] {
        guard entry.info.st_uid == geteuid(), entry.info.st_flags & UInt32(SF_DATALESS) == 0,
            entry.isDirectory || entry.isFile
        else { return [] }
        guard depth > 0 else { return [entry] }
        guard entry.isDirectory else { return [] }
        return Toolchain.list(entry.url, untilCancelled: true) { name, _ in !name.hasPrefix(".") }.flatMap {
            entries($0, depth: depth - 1)
        }
    }
}

extension AreaReportRule {
    static let localModels = AreaReportRule(
        id: "local-models", title: "Local AI models",
        summary: "Downloaded models, weights and datasets. Review them in the tool that downloaded them.",
        group: .caches, safety: .irreplaceable,
        areas: [
            KnownArea(
                path: ".lmstudio/models", owner: "LM Studio",
                note:
                    "A model someone chose to download. Remove it in LM Studio’s My Models if it’s no longer used.",
                depth: 2),
            KnownArea(
                path: ".ollama/models", owner: "Ollama",
                note: "Ollama’s models share layers. Remove one with ollama rm <model>."),
            KnownArea(
                path: ".cache/huggingface", owner: "Hugging Face",
                note: "Models and datasets can share files. Review cached repositories with hf cache ls.",
                depth: 2),
            KnownArea(
                path: "Library/Caches/llama.cpp", owner: "llama.cpp",
                note: "Local model downloads. Check which models are cached with llama-cli --cache-list."),
            KnownArea(
                path: "Library/Application Support/nomic.ai/GPT4All", owner: "GPT4All",
                note: "A local GGUF model. Choose Models in GPT4All to review downloads.",
                depth: 1, skip: { $0.hasDirectoryPath || $0.pathExtension.lowercased() != "gguf" }),
            KnownArea(
                path: "Library/Application Support/Jan/data/llamacpp/models", owner: "Jan",
                note: "Manage this llama.cpp model in Jan under Settings → Model Providers.", depth: 2),
            KnownArea(
                path: ".cache/torch", owner: "PyTorch",
                note: "Model weights from torch.hub, downloaded again on use."),
            KnownArea(
                path: ".cache/whisper", owner: "Whisper",
                note: "Whisper’s speech models, downloaded again on use."),
        ], removable: true)

    static let virtualMachines = AreaReportRule(
        id: "vm-disks", title: "Virtual machine disks",
        summary: "Disk space used by agent sandboxes, virtual machines and container storage.",
        group: .system, safety: .irreplaceable,
        areas: [
            KnownArea(
                path: "Library/Application Support/Claude/vm_bundles", owner: "Claude",
                note: "The Linux VM Claude runs agent tasks in. It may hold session data; Claude manages it.",
                depth: 1),
            KnownArea(
                path: "Library/Containers/com.docker.docker/Data/vms", owner: "Docker Desktop",
                note:
                    "Docker Desktop’s Linux disk with every image, container and volume. Docker starts a new one.",
                depth: 1),
            KnownArea(
                path: ".orbstack", owner: "OrbStack",
                note: "OrbStack’s machines and containers. Shrink it with docker system prune or orb delete."),
            KnownArea(
                path: ".colima", owner: "Colima",
                note: "Colima’s VM disks. Reclaim space inside with colima prune or docker system prune."),
            KnownArea(
                path: ".local/share/containers/podman/machine", owner: "Podman",
                note: "VM disks and cached images. Review the machines with podman machine list."),
            KnownArea(
                path: "Library/Application Support/com.apple.container", owner: "Apple container",
                note: "Container disks, images and volumes. Check their usage with container system df."),
            KnownArea(
                path: "Library/Application Support/rancher-desktop/lima", owner: "Rancher Desktop",
                note: "Rancher Desktop’s Linux VM. Review its images in the Images tab."),
            KnownArea(
                path: ".lima", owner: "Lima",
                note:
                    "Lima’s VM disks. Remove a stopped VM with limactl delete and old images with limactl prune."
            ),
            KnownArea(path: ".tart", owner: "Tart", note: "Tart’s VM images. Remove old ones with tart prune."),
            KnownArea(
                path: ".android/avd", owner: "Android Emulator",
                note: "An Android virtual device and its data. Delete it in Android Studio’s Device Manager.",
                depth: 1),
        ], removable: true)

    static let toolchains = AreaReportRule(
        id: "installed-toolchains", title: "Installed toolchains",
        summary: "Language runtimes, CLI tools, editor extensions and agent runtimes. Listed for their size.",
        group: .caches, safety: .recoverable,
        areas: [
            KnownArea(
                path: ".rustup/toolchains", owner: "rustup",
                note:
                    "A Rust toolchain other than the default. Remove it with rustup toolchain uninstall <name>.",
                depth: 1, skip: { $0.lastPathComponent == rustDefault($0) }),
            KnownArea(path: ".rustup", owner: "rustup", note: "", report: false),
            KnownArea(
                path: ".local/share/uv", owner: "uv",
                note: "Python versions and tools uv installed. See uv python list and uv tool list.", depth: 1),
            KnownArea(
                path: ".local/pipx", owner: "pipx",
                note: "Tools pipx installed. Remove one with pipx uninstall <name>."),
            KnownArea(
                path: ".vscode/extensions", owner: "VS Code",
                note: "Editor extensions. VS Code removes old versions itself after an update."),
            KnownArea(
                path: ".cursor/extensions", owner: "Cursor",
                note: "Editor extensions. Cursor removes old versions itself after an update."),
            KnownArea(
                path: ".local/share/claude", owner: "Claude Code",
                note: "Claude Code’s installed versions. Claude Code keeps and removes them itself."),
            KnownArea(
                path: ".cache/codex-runtimes", owner: "Codex", note: "Runtimes Codex downloaded for its tools."),
            KnownArea(
                path: ".codex/packages", owner: "Codex",
                note: "Codex’s app server and releases. Old releases are listed under Old Codex releases.",
                depth: 1),
            KnownArea(path: ".t3/tools", owner: "T3 Code", note: "Tools T3 Code installed for its agents."),
            KnownArea(path: ".t3/runtime", owner: "T3 Code", note: "T3 Code’s runtime."),
            KnownArea(
                path: ".lmstudio/extensions", owner: "LM Studio",
                note: "LM Studio’s inference engines. Manage them in LM Studio’s runtime settings."),
            KnownArea(path: ".gemini/antigravity", owner: "Antigravity", note: "Antigravity’s agent runtime."),
            KnownArea(
                path: ".gemini/antigravity-ide", owner: "Antigravity", note: "Antigravity’s editor runtime."),
            KnownArea(path: ".mintlify", owner: "Mintlify", note: "The Mintlify CLI’s local preview runtime."),
            KnownArea(
                path: "go/pkg/mod", owner: "Go",
                note: "Go’s module cache. go clean -modcache empties it; builds download modules again."),
            KnownArea(
                path: ".local/store", owner: "pnpm",
                note: "pnpm’s content store. pnpm store prune removes packages no project uses."),
            KnownArea(path: ".local/share/pnpm", owner: "pnpm", note: "pnpm and its global packages."),
            KnownArea(path: ".local/bin", owner: "Local tools", note: "Programs installed for this user."),
            KnownArea(
                path: "Library/pnpm", owner: "pnpm",
                note:
                    "pnpm’s global packages and content store. pnpm store prune removes packages no project uses."
            ),
            KnownArea(path: ".bun", owner: "Bun", note: "Bun and its global packages."),
            KnownArea(
                path: ".nvm", owner: "nvm", note: "Node versions. Remove one with nvm uninstall <version>.",
                depth: 2),
            KnownArea(path: ".volta", owner: "Volta", note: "Node versions and tools Volta installed."),
            KnownArea(
                path: ".pyenv", owner: "pyenv",
                note: "Python versions. Remove one with pyenv uninstall <version>."),
            KnownArea(path: ".cargo", owner: "Cargo", note: "", report: false),
            KnownArea(path: ".sdkman", owner: "SDKMAN!", note: "JDKs and JVM tools SDKMAN! installed."),
            KnownArea(path: "Library/Java", owner: "Java", note: "JDKs installed for this user.", depth: 2),
            KnownArea(path: "Library/Python", owner: "pip", note: "Packages pip installed with --user."),
            KnownArea(
                path: ".gradle", owner: "Gradle", note: "Gradle’s caches and wrappers, downloaded again on use."
            ),
            KnownArea(
                path: ".m2/repository", owner: "Maven",
                note: "Maven’s local repository, downloaded again on use."),
            KnownArea(
                path: "Library/Android/sdk", owner: "Android SDK",
                note:
                    "SDK packages Android Studio installed. Remove old platforms, build tools and NDKs in its SDK Manager.",
                depth: 1, skip: { $0.lastPathComponent == "system-images" }),
            KnownArea(
                path: "Library/Application Support/JetBrains/Toolbox/apps", owner: "JetBrains Toolbox",
                note: "IDEs JetBrains Toolbox installed. Uninstall old versions in Toolbox.", depth: 1),
            KnownArea(
                path: ".pub-cache", owner: "Dart",
                note:
                    "Packages dart pub get downloaded. Projects build from it; dart pub cache clean empties it."
            ),
            KnownArea(
                path: ".nuget/packages", owner: "NuGet",
                note:
                    "NuGet’s global packages, which builds read in place. dotnet nuget locals global-packages --clear empties it."
            ),
            KnownArea(
                path: "Library/Caches/Coursier", owner: "Coursier",
                note: "JVM dependencies sbt and Mill read in place. Builds download them again."),
        ], removable: true)

    /// The `default_toolchain` named in rustup's settings beside `toolchain`'s parent, or nil.
    static func rustDefault(_ toolchain: URL) -> String? {
        let settings = toolchain.deletingLastPathComponent().deletingLastPathComponent().appending(
            path: "settings.toml")
        guard let info = Toolchain.info(settings), info.st_mode & S_IFMT == S_IFREG, info.st_size < 65_536,
            let text = try? String(contentsOf: settings, encoding: .utf8)
        else { return nil }
        return text.split(separator: "\n").lazy.compactMap { line in
            line.wholeMatch(of: /\s*default_toolchain\s*=\s*"([^"]+)"\s*/).map { String($0.1) }
        }.first
    }

    static let agentData = AreaReportRule(
        id: "agent-app-data", title: "Agent app data",
        summary:
            "History, state and plugin data of coding agents and their apps. Listed for their size; the apps manage them.",
        group: .agents, safety: .irreplaceable,
        areas: [
            KnownArea(path: ".codex", owner: "Codex", note: "", report: false),
            KnownArea(path: ".claude", owner: "Claude Code", note: "", report: false),
            KnownArea(
                path: ".codex/.tmp", owner: "Codex",
                note: "Plugin marketplaces Codex keeps. Codex refreshes them itself.", depth: 1),
            KnownArea(path: ".t3/userdata", owner: "T3 Code", note: "T3 Code’s threads, settings and logs."),
            KnownArea(path: ".t3", owner: "T3 Code", note: "", report: false),
            KnownArea(path: ".gemini", owner: "Gemini CLI", note: "", report: false),
            KnownArea(
                path: ".gemini/tmp", owner: "Gemini CLI", note: "Gemini CLI’s per-project chat checkpoints."),
            KnownArea(path: ".cursor", owner: "Cursor", note: "", report: false),
            KnownArea(
                path: ".cursor/chats", owner: "Cursor CLI",
                note: "Local agent conversations. Review the current project’s chats with cursor agent ls."),
            KnownArea(
                path: ".pi/agent/sessions", owner: "Pi",
                note: "Saved coding sessions. Use /resume in Pi to review this project’s history."),
            KnownArea(
                path: ".openclaw/sandboxes", owner: "OpenClaw",
                note: "Sandbox workspaces may contain unsaved work. Review runtimes with openclaw sandbox list."
            ),
            KnownArea(path: ".windsurf", owner: "Windsurf", note: "Windsurf’s agent data."),
            KnownArea(
                path: ".codeium", owner: "Codeium", note: "Codeium’s and Windsurf’s language server and data."),
            KnownArea(path: ".continue", owner: "Continue", note: "Continue’s sessions, index and settings."),
            KnownArea(path: ".local/share/opencode", owner: "OpenCode", note: "OpenCode’s sessions and logs."),
            KnownArea(path: ".cache/opencode", owner: "OpenCode", note: "OpenCode’s package cache."),
            KnownArea(path: ".local/share/goose", owner: "Goose", note: "Goose’s sessions."),
            KnownArea(path: ".config/goose", owner: "Goose", note: "Goose’s settings."),
            KnownArea(path: ".copilot", owner: "Copilot CLI", note: "GitHub Copilot CLI’s sessions and logs."),
            KnownArea(path: ".aider", owner: "Aider", note: "Aider’s caches."),
            KnownArea(
                path: "Library/Application Support/Claude", owner: "Claude",
                note: "The Claude app’s state, including the Claude Code builds it runs.", report: false),
            KnownArea(
                path: "Library/Application Support/Claude/local-agent-mode-sessions", owner: "Claude Cowork",
                note:
                    "Local Cowork sessions may contain files made during tasks. Save important work before removing a task."
            ),
            KnownArea(
                path: "Library/Application Support/Claude/claude-code", owner: "Claude",
                note: "Claude Code builds the Claude app runs. The app replaces them on update.", depth: 1),
            KnownArea(
                path: "Library/Application Support/Claude/claude-code-vm", owner: "Claude",
                note: "Claude Code builds for the Claude app’s VM. The app replaces them on update.", depth: 1),
            KnownArea(
                path: "Library/Application Support/Codex", owner: "Codex",
                note: "The Codex app’s browser profile and session artifacts."),
            KnownArea(
                path: "Library/Application Support/t3code-v2", owner: "T3 Code",
                note: "The T3 Code app’s profile."),
            KnownArea(
                path: "Library/Application Support/Cursor", owner: "Cursor",
                note: "Cursor’s profile and history."),
            KnownArea(
                path: "Library/Application Support/Windsurf", owner: "Windsurf",
                note: "Windsurf’s profile and history."),
            KnownArea(
                path: "Library/Application Support/Code", owner: "VS Code",
                note: "VS Code’s profile and history."),
            KnownArea(
                path: "Library/Application Support/Antigravity", owner: "Antigravity",
                note: "Antigravity’s profile and history."),
            KnownArea(
                path: "Library/Application Support/Zed", owner: "Zed", note: "Zed’s profile and history."),
        ])
}

/// A cache folder a tool owns whole, trashed when nothing used it for the rule's idle time and its app isn't running.
struct CacheArea: Sendable {
    /// Relative to home.
    let path: String
    let owner: String
    /// Process names that use the cache while they run. Electron apps don't keep cache files open.
    var apps: Set<String> = []
    let detail: String
}

struct IdleCacheRule: TidyRule {
    let id: String
    let title: String
    let summary: String
    let group = TidyGroup.caches
    let safety: TidySafety
    let defaultHours: Int
    let areas: [CacheArea]

    func territory(in context: TidyContext) -> [URL] {
        areas.map { context.home.appending(path: $0.path, directoryHint: .isDirectory) }
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        var findings = [TidyFinding]()
        for area in areas {
            try Task.checkCancellation()
            let url = context.home.appending(path: area.path, directoryHint: .isDirectory)
            guard Toolchain.isDirectory(url), let finding = try? evaluate(area, url, context) else { continue }
            findings.append(finding)
        }
        return findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let url = finding.url,
            let area = areas.first(where: { context.home.appending(path: $0.path).path == url.path })
        else { throw Failure("This finding belongs to another rule.") }
        try Toolchain.confirm(try evaluate(area, url, context), matches: finding)
    }

    func evaluate(_ area: CacheArea, _ url: URL, _ context: TidyContext) throws -> TidyFinding {
        guard !context.liveness.running(area.apps) else { throw Failure("\(area.owner) is running.") }
        let finding = try Toolchain.idleFolder(
            url, rule: self, context: context, title: "\(area.owner): ~/\(area.path)", detail: area.detail,
            owner: area.owner)
        guard finding.bytes > 0 else { throw Failure("It’s empty.") }
        return finding
    }
}

extension IdleCacheRule {
    /// Electron and Chromium cache folders inside an app's profile. Session data, cookies and storage stay.
    static let chromiumCaches = [
        "Cache", "Cache.noindex", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache",
        "GraphiteDawnCache", "CachedData", "CachedExtensionVSIXs", "CachedProfilesData", "component_crx_cache",
    ]

    /// Agent and editor apps built on Electron, by profile folder and process name.
    static let electronApps: [(folder: String, owner: String, apps: Set<String>)] = [
        ("Codex", "Codex", ["Codex"]), ("Claude", "Claude", ["Claude"]), ("Cursor", "Cursor", ["Cursor"]),
        ("Code", "VS Code", ["Code", "Electron"]), ("Windsurf", "Windsurf", ["Windsurf"]),
        ("t3code-v2", "T3 Code", ["T3 Code", "T3 Code (Beta)"]),
        ("Antigravity", "Antigravity", ["Antigravity"]),
    ]

    static let appCaches = IdleCacheRule(
        id: "app-caches", title: "Agent app caches",
        summary:
            "Browser-engine caches of agent and editor apps, and compiler caches, that nothing used for a week while the app was closed.",
        safety: .regenerable, defaultHours: 168,
        areas: electronApps.flatMap { app in
            chromiumCaches.map { name in
                CacheArea(
                    path: "Library/Application Support/\(app.folder)/\(name)", owner: app.owner, apps: app.apps,
                    detail: "\(app.owner) rebuilds this cache the next time it opens.")
            }
        } + [
            CacheArea(
                path: "Library/Caches/Codex", owner: "Codex", apps: ["Codex"],
                detail: "The Codex app’s web cache. Codex rebuilds it the next time it opens."),
            CacheArea(
                path: "Library/Caches/claude-cli-nodejs", owner: "Claude Code",
                detail: "Claude Code’s MCP server logs by project. Claude Code writes new ones as servers run."),
            CacheArea(
                path: "Library/Caches/typescript", owner: "TypeScript",
                detail: "Type definitions the TypeScript server fetched for editors. It fetches them again."),
            CacheArea(
                path: "Library/Caches/ms-playwright-mcp", owner: "Playwright MCP",
                detail: "Browser profiles of the Playwright MCP server. It creates new ones."),
            CacheArea(
                path: "Library/Caches/Zed", owner: "Zed", apps: ["zed"], detail: "Zed rebuilds this cache."),
            CacheArea(
                path: ".android/cache", owner: "Android", apps: ["studio"],
                detail: "Android tools’ download cache. They fetch what they need again."),
            CacheArea(
                path: ".android/build-cache", owner: "Android", apps: ["studio"],
                detail: "The Android Gradle plugin’s build cache. The next build recreates it."),
            CacheArea(
                path: ".gradle/daemon", owner: "Gradle",
                detail:
                    "Logs and registries of Gradle daemons. A running daemon keeps its files open, so it stays."
            ),
        ])

    static let downloadCaches = IdleCacheRule(
        id: "download-caches", title: "Unused download caches",
        summary:
            "Package, header and update downloads that no tool used for a month. Tools download them again when needed.",
        safety: .recoverable, defaultHours: 720,
        areas: [
            CacheArea(
                path: "Library/Caches/pipx", owner: "pipx",
                detail: "pipx downloads packages again when it needs them."),
            CacheArea(
                path: "Library/Caches/virtualenv", owner: "virtualenv",
                detail: "virtualenv downloads its seed packages again."),
            CacheArea(
                path: "Library/Caches/pip-audit", owner: "pip-audit",
                detail: "pip-audit downloads vulnerability data again."),
            CacheArea(
                path: "Library/Caches/node-gyp", owner: "node-gyp",
                detail: "node-gyp downloads Node headers again for the next native build."),
            CacheArea(
                path: "Library/Caches/bun", owner: "Bun",
                detail: "Bun downloads packages again when it needs them."),
            CacheArea(
                path: "Library/Caches/deno", owner: "Deno",
                detail: "Deno downloads modules again when it needs them."),
            CacheArea(
                path: ".yarn/berry/cache", owner: "Yarn",
                detail: "Yarn downloads packages again when it needs them."),
            CacheArea(
                path: "Library/Caches/CocoaPods", owner: "CocoaPods",
                detail: "CocoaPods downloads specs and pods again on the next install."),
            CacheArea(
                path: "Library/Caches/org.carthage.CarthageKit", owner: "Carthage",
                detail: "Carthage downloads dependencies again on the next bootstrap."),
            CacheArea(
                path: "Library/Caches/electron", owner: "Electron",
                detail: "Electron builds downloaded for installs. Installs download them again."),
            CacheArea(
                path: ".cargo/registry/cache", owner: "Cargo",
                detail: "Crate archives Cargo downloaded. Builds download them again."),
            CacheArea(
                path: ".cargo/git/db", owner: "Cargo",
                detail: "Git dependencies Cargo cloned. Builds clone them again."),
            CacheArea(
                path: ".gradle/wrapper/dists", owner: "Gradle",
                detail: "Gradle versions the wrapper downloaded. The wrapper downloads them again."),
            CacheArea(
                path: "Library/Caches/pypoetry/cache", owner: "Poetry",
                detail: "Package metadata Poetry cached. Its virtual environments stay."),
            CacheArea(
                path: "Library/Caches/pypoetry/artifacts", owner: "Poetry",
                detail: "Packages Poetry downloaded. It downloads them again."),
            CacheArea(
                path: "Library/Caches/pdm/http", owner: "PDM", detail: "PDM downloads packages again."),
            CacheArea(
                path: "Library/Caches/pdm/wheels", owner: "PDM", detail: "PDM builds or downloads wheels again."
            ),
            CacheArea(
                path: "Library/Caches/composer", owner: "Composer",
                detail: "Composer downloads packages again on the next install."),
            CacheArea(
                path: ".composer/cache", owner: "Composer",
                detail: "Composer downloads packages again on the next install."),
            CacheArea(
                path: ".cache/pre-commit", owner: "pre-commit",
                detail: "Hook environments pre-commit installed. It installs them again on the next run."),
            CacheArea(
                path: ".cache/prisma", owner: "Prisma", detail: "Prisma engines downloaded for installs."),
            CacheArea(
                path: ".cabal/packages", owner: "Cabal", detail: "Package archives Cabal downloaded."),
            CacheArea(
                path: ".pyenv/cache", owner: "pyenv", detail: "Python sources pyenv downloaded for builds."),
            CacheArea(
                path: ".conda/pkgs", owner: "conda",
                detail: "Packages conda downloaded. Environments keep their own links to what they use."),
            CacheArea(
                path: "miniconda3/pkgs", owner: "conda",
                detail: "Packages conda downloaded. Environments keep their own links to what they use."),
            CacheArea(
                path: "miniforge3/pkgs", owner: "conda",
                detail: "Packages conda downloaded. Environments keep their own links to what they use."),
            CacheArea(
                path: "anaconda3/pkgs", owner: "conda",
                detail: "Packages conda downloaded. Environments keep their own links to what they use."),
            CacheArea(
                path: "Library/Caches/com.anthropic.claudefordesktop.ShipIt", owner: "Claude",
                apps: ["Claude", "ShipIt"],
                detail: "A Claude app update download. The app downloads the current update again."),
            CacheArea(
                path: "Library/Caches/com.google.antigravity", owner: "Antigravity", apps: ["Antigravity"],
                detail: "An Antigravity update download. The app downloads the current update again."),
        ])
}

extension AgentRule {
    /// Desktop app logs of Codex (dated folders) and Claude (flat and rotated log files).
    static let agentAppLogs = AgentRule(
        id: "agent-app-logs", title: "Agent app logs",
        summary: "The Codex app’s dated log folders and the Claude app’s log files, untouched for two weeks.",
        group: .agents, safety: .regenerable, hours: 336, roots: { appLogFolders($0) },
        scan: { context in
            let (codex, claude) = (appLogFolders(context)[0], appLogFolders(context)[1])
            let days = children(of: codex) { isNumber($0, 4) }.flatMap { children(of: $0) { isNumber($0, 2) } }
                .flatMap { children(of: $0) { isNumber($0, 2) } }
            return days + children(of: claude) { !$0.hasPrefix(".") }
        },
        evidence: { url, context in
            let (codex, claude) = (appLogFolders(context)[0], appLogFolders(context)[1])
            guard let item = info(url) else { return nil }
            let month = url.deletingLastPathComponent()
            if isDirectory(item), isNumber(url.lastPathComponent, 2), isNumber(month.lastPathComponent, 2),
                isNumber(month.deletingLastPathComponent().lastPathComponent, 4),
                isChild(month.deletingLastPathComponent(), of: codex)
            {
                return AgentEvidence(owner: "Codex", reason: "A day of Codex app logs.")
            }
            guard isChild(url, of: claude), isFile(item), logEvidence(url) != nil else { return nil }
            return AgentEvidence(owner: "Claude", reason: "A Claude app log or rotated log.")
        })

    static func appLogFolders(_ context: TidyContext) -> [URL] {
        ["Library/Logs/com.openai.codex", "Library/Logs/Claude"].map { context.home.appending(path: $0) }
    }
}
