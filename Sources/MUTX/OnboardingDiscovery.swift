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

    /// True when `folder` or a real directory up to `depth` levels below it has a `.git` entry.
    static func containsRepository(_ folder: URL, depth: Int, budget: Int = 4000) -> Bool {
        var remaining = budget
        var level = [folder]
        for current in 0...depth {
            var next = [URL]()
            for directory in level {
                if exists(directory.appending(path: ".git")) { return true }
                guard current < depth,
                    let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
                else { continue }
                for name in names where !name.hasPrefix(".") && !ProjectDiscovery.isIgnoredDirectory(name) {
                    remaining -= 1
                    guard remaining > 0 else { return false }
                    let child = directory.appending(path: name, directoryHint: .isDirectory)
                    if isDirectory(child) { next.append(child) }
                }
            }
            level = next
        }
        return false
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
