import Darwin
import Foundation

package struct LocalProject: Identifiable, Hashable, Sendable {
    package let id: String
    package let name: String
    package let folder: URL
    package let githubName: String?
    package let worktrees: [LocalCheckout]
}

package struct LocalCheckout: Identifiable, Hashable, Sendable {
    package var id: String { folder.path }
    package let folder: URL
    package let branch: String?
    package let head: String
}

package struct ProjectDiscovery: Sendable {
    package let projects: [LocalProject]
    /// Unreadable folders, unusable repositories and unavailable registered checkouts.
    package let skipped: Int
    /// The portion of skipped attributable to each discovered project with unavailable checkouts.
    package let missingByProject: [String: Int]

    private static let ignored: Set<String> = [
        "node_modules", "bower_components", "vendor", "Pods", "Carthage", "DerivedData", "Caches",
        "__pycache__", "venv", "build", "dist", "target", "coverage",
    ]

    package static func isIgnoredDirectory(_ name: String) -> Bool {
        name.hasPrefix(".") || ignored.contains(name)
    }

    package static func scan(roots: [URL]) async throws -> ProjectDiscovery {
        try Task.checkCancellation()
        let (folders, skipped) = try candidates(in: roots)
        return try await resolve(folders, skipped: skipped)
    }

    package static func resolve(_ candidates: [URL], skipped: Int = 0) async throws -> ProjectDiscovery {
        var folders = candidates
        var skipped = skipped
        var projects = [String: LocalProject]()
        var missingByProject = [String: Int]()
        var known = Set<String>()
        try await withThrowingTaskGroup(of: (LocalProject?, Int).self) { tasks in
            var active = 0
            while !folders.isEmpty || active > 0 {
                while active < 4, let folder = folders.popLast() {
                    try Task.checkCancellation()
                    guard known.insert(folder.path).inserted else { continue }
                    active += 1
                    tasks.addTask {
                        do {
                            return try await inspect(folder)
                        } catch {
                            try Task.checkCancellation()
                            return (nil, 1)
                        }
                    }
                }
                guard let (project, missing) = try await tasks.next() else { break }
                active -= 1
                if let project {
                    guard projects[project.id] == nil else { continue }
                    projects[project.id] = project
                    if missing > 0 { missingByProject[project.id] = missing }
                    known.formUnion(project.worktrees.map(\.id))
                }
                skipped += missing
            }
        }
        try Task.checkCancellation()
        let sorted = projects.values.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        return ProjectDiscovery(projects: sorted, skipped: skipped, missingByProject: missingByProject)
    }

    private static func candidates(in roots: [URL]) throws -> ([URL], Int) {
        var pending = roots.filter { $0.isFileURL && !$0.pathComponents.contains(".git") }
        var visited = Set<String>()
        var folders = [URL]()
        var skipped = 0
        while let folder = pending.popLast() {
            try Task.checkCancellation()
            guard visited.insert(folder.path).inserted else { continue }
            let fd = open(folder.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
            guard fd >= 0, let directory = fdopendir(fd) else {
                if fd >= 0 { close(fd) }
                skipped += 1
                continue
            }
            defer { closedir(directory) }
            // Avoid allocating a URL or asking for metadata for every source file.
            while true {
                try Task.checkCancellation()
                errno = 0
                guard let entry = readdir(directory) else {
                    if errno != 0 { skipped += 1 }
                    break
                }
                let type = Int(entry.pointee.d_type)
                let length = Int(entry.pointee.d_namlen)
                guard type == Int(DT_DIR) || type == Int(DT_UNKNOWN) || (type == Int(DT_REG) && length == 4)
                else { continue }
                let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                    String(bytes: $0.prefix(length), encoding: .utf8)
                }
                guard let name else {
                    skipped += 1
                    continue
                }
                var isDirectory = type == Int(DT_DIR)
                if type == Int(DT_UNKNOWN) {
                    var info = stat()
                    guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                        skipped += 1
                        continue
                    }
                    let kind = Int(info.st_mode) & Int(S_IFMT)
                    isDirectory = kind == Int(S_IFDIR)
                    guard isDirectory || kind == Int(S_IFREG) else { continue }
                }
                if name == ".git" {
                    folders.append(folder.resolvingSymlinksInPath())
                } else if isDirectory && !isIgnoredDirectory(name) {
                    pending.append(folder.appendingPathComponent(name, isDirectory: true))
                }
            }
        }
        return (folders, skipped)
    }

    private static func inspect(_ folder: URL) async throws -> (LocalProject?, Int) {
        var git = Git(at: folder)
        // A disappearing marker must never fall back to a parent repository.
        git.settings = ["--git-dir=.git"]
        let common = try await git.text("rev-parse", "--path-format=absolute", "--git-common-dir")
        let fields = try await git.fields(["worktree", "list", "--porcelain", "-z"])
        var checkouts = [LocalCheckout]()
        var unbornPrimary: URL?
        var missing = 0
        for (index, tree) in Repository.parseWorktrees(fields).enumerated() where !tree.bare {
            try Task.checkCancellation()
            let path = URL(fileURLWithPath: tree.path, isDirectory: true).resolvingSymlinksInPath()
            guard let head = tree.head, head.isObjectID,
                FileManager.default.isReadableFile(atPath: path.appendingPathComponent(".git").path)
            else {
                missing += 1
                continue
            }
            // Git lists an unborn branch with a zero object ID. Keep the project without a rehearsal input.
            guard head.contains(where: { $0 != "0" }) else {
                if index == 0, tree.branch?.hasPrefix("refs/heads/") == true {
                    unbornPrimary = path
                } else {
                    missing += 1
                }
                continue
            }
            let branch = tree.branch.map { String($0.dropFirst("refs/heads/".count)) }
            checkouts.append(LocalCheckout(folder: path, branch: branch, head: head))
        }
        guard let primary = checkouts.first?.folder ?? unbornPrimary else { return (nil, max(1, missing)) }
        let origin = try? await git.text("config", "--local", "--no-includes", "--get", "remote.origin.url")
        let project = LocalProject(
            id: URL(fileURLWithPath: common, isDirectory: true).resolvingSymlinksInPath().path,
            name: primary.lastPathComponent, folder: primary, githubName: origin.flatMap(githubName),
            worktrees: checkouts)
        return (project, missing)
    }

    private static func githubName(_ origin: String) -> String? {
        let path: String
        if let prefix = origin.range(of: "git@github.com:", options: [.anchored, .caseInsensitive]) {
            path = String(origin[prefix.upperBound...])
        } else {
            guard let url = URLComponents(string: origin), let scheme = url.scheme?.lowercased(),
                ["https", "http", "ssh", "git"].contains(scheme), url.host?.lowercased() == "github.com"
            else { return nil }
            path = String(url.percentEncodedPath.dropFirst())
        }
        var name = path.hasSuffix("/") ? String(path.dropLast()) : path
        if name.hasSuffix(".git") { name.removeLast(4) }
        return GitHubRepo.components(of: name) == nil ? nil : name
    }
}
