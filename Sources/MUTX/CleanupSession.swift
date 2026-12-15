import Foundation
import Observation

enum AppSection: String, CaseIterable {
    case tidy = "Cleanup", storage = "Storage", usage = "Usage"
}

@MainActor @Observable
final class CleanupSession {
    var section: AppSection = .tidy
    private(set) var roots: [URL]
    private(set) var pinnedFolders: [URL]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        roots = Discovery.savedFolders(in: defaults)
        // Older versions pinned the Git common directory. Keep the whole project, including its build folders.
        var seen = Set<String>()
        pinnedFolders = (defaults.stringArray(forKey: "workspace.pins") ?? []).compactMap { path in
            let url = URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL
            let folder = url.lastPathComponent == ".git" ? url.deletingLastPathComponent() : url
            return seen.insert(folder.path).inserted ? folder : nil
        }
    }

    func setRoots(_ folders: [URL]) {
        let unique = Discovery.cleanupFolders(folders)
        guard roots != unique else { return }
        roots = unique
        defaults.set(roots.map(\.path), forKey: "workspace.roots")
    }

    func unpin(_ folder: URL) {
        pinnedFolders.removeAll { $0 == folder }
        defaults.set(pinnedFolders.map(\.path), forKey: "workspace.pins")
    }
}

extension URL {
    var shortPath: String { (path as NSString).abbreviatingWithTildeInPath }
}
