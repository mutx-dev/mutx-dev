import Darwin
import Foundation

extension AgentRule {
    /// Executable names of JetBrains IDEs and Android Studio.
    static let jetBrainsIDEs: Set<String> = [
        "idea", "pycharm", "webstorm", "goland", "clion", "rider", "rubymine", "phpstorm", "datagrip",
        "dataspell", "rustrover", "aqua", "writerside", "fleet", "studio",
    ]

    /// IDE cache folders, one per product and version, such as `IntelliJIdea2025.2` or `AndroidStudio2025.1`.
    static let ideCaches = AgentRule(
        id: "ide-caches", title: "JetBrains and Android Studio caches",
        summary:
            "Index and cache folders of JetBrains IDEs and Android Studio, unused for two weeks while no IDE runs.",
        group: .caches, safety: .regenerable, hours: 336, roots: { ideCacheRoots($0) },
        scan: { context in
            children(of: ideCacheFolders(context)[0]) { !$0.hasPrefix(".") }
                + children(of: ideCacheFolders(context)[1]) { $0.hasPrefix("AndroidStudio") }
        },
        evidence: { url, context in
            let (jetBrains, google) = (ideCacheFolders(context)[0], ideCacheFolders(context)[1])
            guard !context.liveness.running(jetBrainsIDEs), let item = info(url), isDirectory(item) else {
                return nil
            }
            if isChild(url, of: jetBrains), !url.lastPathComponent.hasPrefix(".") {
                return AgentEvidence(
                    owner: "JetBrains", reason: "IDE caches and indexes. The IDE rebuilds them when it opens.")
            }
            guard isChild(url, of: google), url.lastPathComponent.hasPrefix("AndroidStudio") else { return nil }
            return AgentEvidence(
                owner: "Android Studio",
                reason: "Android Studio’s caches and indexes. It rebuilds them when it opens.")
        })

    static func ideCacheFolders(_ context: TidyContext) -> [URL] {
        ["Library/Caches/JetBrains", "Library/Caches/Google"].map { context.home.appending(path: $0) }
    }

    /// JetBrains' cache folder and Android Studio's folders in Google's, which also holds Chrome's caches.
    static func ideCacheRoots(_ context: TidyContext) -> [URL] {
        [ideCacheFolders(context)[0]]
            + children(of: ideCacheFolders(context)[1]) { $0.hasPrefix("AndroidStudio") }
    }

    /// Editors built on VS Code, by profile folder.
    static let codeEditors = ["Code", "Code - Insiders", "VSCodium", "Cursor", "Windsurf", "Antigravity"]

    /// Logs developer tools write per session or version, which no tool reads again.
    static let devToolLogs = AgentRule(
        id: "dev-tool-logs", title: "Developer tool logs",
        summary:
            "Session logs of VS Code and editors built on it, JetBrains and Android Studio logs, and Homebrew’s build logs, untouched for two weeks.",
        group: .system, safety: .regenerable, hours: 336,
        roots: { context in
            let folders = devLogFolders(context)
            return folders.filter { $0.lastPathComponent != "Google" }
                + children(of: folders[folders.count - 2]) { $0.hasPrefix("AndroidStudio") }
        },
        scan: { context in
            let folders = devLogFolders(context)
            return folders.dropLast(3).flatMap { children(of: $0, isSession) }
                + children(of: folders[folders.count - 3]) { !$0.hasPrefix(".") }
                + children(of: folders[folders.count - 2]) { $0.hasPrefix("AndroidStudio") }
                + children(of: folders[folders.count - 1]) { !$0.hasPrefix(".") }
        },
        evidence: { url, context in
            let folders = devLogFolders(context)
            guard let item = info(url), isDirectory(item), !url.lastPathComponent.hasPrefix(".") else {
                return nil
            }
            let name = url.lastPathComponent
            if folders.dropLast(3).contains(where: { isChild(url, of: $0) }), isSession(name) {
                let folder = url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
                let editor = ["Code": "VS Code", "Code - Insiders": "VS Code Insiders"][folder] ?? folder
                return AgentEvidence(owner: editor, reason: "Logs of one \(editor) session.")
            }
            if isChild(url, of: folders[folders.count - 3])
                || (isChild(url, of: folders[folders.count - 2])
                    && name.hasPrefix("AndroidStudio"))
            {
                guard !context.liveness.running(jetBrainsIDEs) else { return nil }
                return AgentEvidence(owner: "JetBrains", reason: "Logs of an IDE version.")
            }
            guard isChild(url, of: folders[folders.count - 1]), !context.liveness.running(["brew", "ruby"])
            else {
                return nil
            }
            return AgentEvidence(owner: "Homebrew", reason: "Build logs Homebrew kept from installing \(name).")
        })

    /// The editors' `logs` folders, then JetBrains', Google's and Homebrew's log folders, in that order.
    static func devLogFolders(_ context: TidyContext) -> [URL] {
        codeEditors.map { context.home.appending(path: "Library/Application Support/\($0)/logs") }
            + ["Library/Logs/JetBrains", "Library/Logs/Google", "Library/Logs/Homebrew"].map {
                context.home.appending(path: $0)
            }
    }

    /// A VS Code session log folder such as `20261201T101010`.
    static func isSession(_ name: String) -> Bool {
        name.wholeMatch(of: /[0-9]{8}T[0-9]{6}/) != nil
    }

    /// Chromium cache folders of other Electron apps, found by the `Local State` file Chromium keeps beside them.
    /// The agent and editor apps that `app-caches` names are left to it.
    static let electronAppCaches = AgentRule(
        id: "electron-app-caches", title: "Other Electron app caches",
        summary:
            "Browser-engine caches of other Electron apps, such as Slack, Discord or Postman, unused for a week while the app is closed.",
        group: .caches, safety: .regenerable, hours: 168, roots: { electronCacheFolders($0) },
        scan: { electronCacheFolders($0) },
        evidence: { url, context in
            let app = url.deletingLastPathComponent()
            let name = app.lastPathComponent
            guard isChild(app, of: applicationSupport(context)), isElectronCache(url),
                let item = info(url), isDirectory(item), !running(app: name, context)
            else { return nil }
            return AgentEvidence(owner: name, reason: "\(name) rebuilds this cache the next time it opens.")
        })

    static func applicationSupport(_ context: TidyContext) -> URL {
        context.home.appending(path: "Library/Application Support")
    }

    /// Chromium's disk caches. Session data, cookies and local storage beside them stay.
    static let electronCaches: Set<String> = [
        "Cache", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache", "GraphiteDawnCache",
    ]

    /// Cache folders in Application Support profiles that hold Chromium's `Local State`, except the apps
    /// `app-caches` covers. Only one level down, so browsers' nested profiles are never reached.
    static func electronCacheFolders(_ context: TidyContext) -> [URL] {
        children(of: applicationSupport(context)) { !$0.hasPrefix(".") }.flatMap { app in
            children(of: app) { electronCaches.contains($0) }
        }.filter(isElectronCache)
    }

    static func isElectronCache(_ url: URL) -> Bool {
        let app = url.deletingLastPathComponent()
        guard electronCaches.contains(url.lastPathComponent),
            !IdleCacheRule.electronApps.contains(where: { $0.folder == app.lastPathComponent }),
            let state = info(app.appending(path: "Local State"))
        else { return false }
        return isFile(state)
    }

    /// True when a program named like the app's profile folder runs, including its helpers (`Slack Helper (GPU)`).
    static func running(app: String, _ context: TidyContext) -> Bool {
        let name = app.lowercased()
        return context.liveness.programs.contains {
            let program = $0.lowercased()
            return program == name || program.hasPrefix(name + " ")
        }
    }
}
