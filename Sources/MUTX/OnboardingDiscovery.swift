import Foundation
import MUTXCore

/// What MUTX can find on its own at first launch. Reads folder names only, never follows symbolic links and never
/// looks inside Desktop, Documents or Downloads, so it can't trigger a privacy prompt.
struct Discovery: Sendable, Equatable {
    struct Harness: Identifiable, Sendable, Equatable {
        let name: String
        let folder: URL
        let found: Bool
        var id: String { name }
    }

    let harnesses: [Harness]
    let projectFolders: [URL]
    let bollard: Bool

    static let harnessFolders = [
        ("Codex", ".codex"), ("Claude Code", ".claude"), ("Cursor", ".cursor"), ("T3 Code", ".t3"),
        ("Gemini", ".gemini"),
    ]
    /// Conventional homes for checkouts, outermost first so a broader folder wins over one inside it.
    static let projectCandidates = [
        "Developer", "Developer/Code/Repos", "Code", "Projects", "src", "dev", "GitHub",
    ]

    static func scan(home: URL, bollard: URL = BollardActivity.app) -> Discovery {
        Discovery(
            harnesses: harnessFolders.map { name, path in
                let folder = home.appending(path: path, directoryHint: .isDirectory)
                return Harness(name: name, folder: folder, found: isDirectory(folder))
            },
            projectFolders: projectFolders(home: home),
            bollard: isDirectory(bollard))
    }

    static func projectFolders(home: URL) -> [URL] {
        var chosen = [URL]()
        for path in projectCandidates {
            let folder = home.appending(path: path, directoryHint: .isDirectory)
            guard !chosen.contains(where: { folder.path.hasPrefix($0.path + "/") }), isDirectory(folder),
                containsRepository(folder, depth: 3)
            else { continue }
            chosen.append(folder)
        }
        return chosen
    }

    /// True when `folder` or a real directory up to `depth` levels below it has a `.git` entry. A whole level is
    /// checked before any of it is listed, so one huge folder can't spend the budget before its siblings are seen.
    static func containsRepository(_ folder: URL, depth: Int, budget: Int = 4000) -> Bool {
        var remaining = budget
        var level = [folder]
        for current in 0...depth {
            if level.contains(where: { exists($0.appending(path: ".git")) }) { return true }
            guard current < depth else { break }
            var next = [URL]()
            for directory in level {
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
                    continue
                }
                for name in names where !name.hasPrefix(".") && !ProjectDiscovery.isIgnoredDirectory(name) {
                    remaining -= 1
                    guard remaining > 0 else { return next.contains { exists($0.appending(path: ".git")) } }
                    let child = directory.appending(path: name, directoryHint: .isDirectory)
                    if isDirectory(child) { next.append(child) }
                }
            }
            level = next
        }
        return false
    }

    /// Device and inode, so `~/developer` and `~/Developer` on a case-insensitive volume count as one folder.
    static func identity(_ url: URL) -> String {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return url.standardizedFileURL.path }
        return "\(st.st_dev):\(st.st_ino)"
    }

    static func canAdd(_ url: URL) -> Bool {
        canScan(url.standardizedFileURL.resolvingSymlinksInPath())
    }

    private static func canScan(_ folder: URL) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        let components = folder.pathComponents
        return folder.isFileURL && components.count > 2
            && !home.pathComponents.starts(with: components)
            && !(components.count == 3 && components[1] == "Volumes")
    }

    /// The app, CLI and scheduler share this exact scope. Monitoring locations only measure storage.
    static func savedFolders(in defaults: UserDefaults) -> [URL] {
        let paths = defaults.stringArray(forKey: "workspace.roots") ?? []
        return cleanupFolders(
            paths.filter { $0.hasPrefix("/") }.map {
                URL(filePath: $0, directoryHint: .isDirectory)
            })
    }

    static func cleanupFolders(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.compactMap { url in
            let folder = url.standardizedFileURL.resolvingSymlinksInPath()
            guard canScan(folder), seen.insert(identity(folder)).inserted else { return nil }
            return folder
        }
    }

    static func contains(_ folders: [URL], _ url: URL) -> Bool {
        let id = identity(url)
        return folders.contains { identity($0) == id }
    }

    private static func exists(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    /// A real directory, not a symbolic link to one.
    static func isDirectory(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }
}
