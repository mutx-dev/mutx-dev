import CryptoKit
import Darwin
import Foundation

/// A snapshot for individual review. Call revalidate immediately before asking Finder to trash this URL.
public struct BuildReview: Identifiable, Equatable, Sendable {
    public var id: String { url.path }
    public let url: URL
    public let bytes: Int64
    public let fileCount: Int
    public let lastModified: Date
    public let reason: String
    private let fingerprint: SHA256.Digest

    /// Possible locations only. A build group itself is never a candidate.
    public static func candidates(in group: URL) -> [URL] {
        CacheRule.all.compactMap { rule in
            guard rule.parts.first == group.lastPathComponent else { return nil }
            return group.appendingPathComponent(
                rule.parts.dropFirst().joined(separator: "/"), isDirectory: true)
        }
    }

    public static func evaluate(_ url: URL) async throws -> Self {
        try Task.checkCancellation()
        guard let rule = CacheRule.all.first(where: { url.path.hasSuffix("/" + $0.path) })
        else { throw Failure("Choose a supported compiler or build cache.") }

        let project = rule.parts.reduce(url) { parent, _ in parent.deletingLastPathComponent() }
        let excluded = [".git", "node_modules", ".build", ".swiftpm"]
        guard
            !project.pathComponents.contains(where: {
                excluded.contains($0.lowercased()) || PythonEnvironment.isNamed($0)
            })
        else {
            throw Failure("A dependency or Git metadata folder cannot be reviewed as a project.")
        }
        let original = try rule.context(url, project: project)
        guard TidyPolicy.permitsReview(of: url) else { throw Failure("This cache is protected.") }
        try await rule.verifyGit(at: project)

        var tree = CacheTree(rule: rule)
        tree.hash.update(data: original)
        let (fd, key) = try openRoot(url)
        try tree.walk(fd, expected: key, depth: 0)
        guard tree.foundProduct, tree.bytes > 0 else { throw Failure("No recognizable cache products found.") }
        guard try rule.context(url, project: project) == original else { throw POSIXError(.ESTALE) }
        try Task.checkCancellation()
        return Self(
            url: url, bytes: tree.bytes, fileCount: tree.files, lastModified: tree.latest,
            reason: "Git ignores this \(rule.kind.rawValue) cache. Last modified at least 14 days ago.",
            fingerprint: tree.hash.finalize())
    }

    public func revalidate() async throws {
        guard try await Self.evaluate(url) == self else {
            throw Failure("This cache changed after review. Review it again before moving it to Trash.")
        }
    }
}

private struct CacheRule: Sendable {
    enum Kind: String, Sendable {
        case webpack = "Next.js webpack"
        case turbo = "Turborepo"
        case cargo = "Rust incremental compilation"
        case swift = "SwiftPM module"
    }

    let path: String
    let manifest: String
    let kind: Kind
    var parts: [String] { path.components(separatedBy: "/") }

    static let all: [Self] = {
        var rules = [
            Self(path: ".next/cache/webpack", manifest: "package.json", kind: .webpack),
            Self(path: ".turbo/cache", manifest: "package.json", kind: .turbo),
            Self(path: ".build/out/ModuleCache.noindex", manifest: "Package.swift", kind: .swift),
            Self(path: ".build/out/SDKExplicitPrecompiledModules", manifest: "Package.swift", kind: .swift),
        ]
        for mode in ["debug", "release"] {
            rules.append(Self(path: "target/\(mode)/incremental", manifest: "Cargo.toml", kind: .cargo))
            for arch in ["arm64", "x86_64"] {
                rules.append(
                    Self(
                        path: ".build/\(arch)-apple-macosx/\(mode)/ModuleCache", manifest: "Package.swift",
                        kind: .swift))
            }
        }
        return rules
    }()

    func verifyGit(at project: URL) async throws {
        var git = Git(at: project)
        // check-ignore rejects literal pathspec magic. Both arguments come only from the fixed rules above.
        git.extra["GIT_LITERAL_PATHSPECS"] = "0"
        let ignored = try await git.run(["check-ignore", "-q", "--", path], accepting: [0, 1], timeout: 4)
        guard ignored.status == 0 else { throw Failure("Git does not ignore this cache directory.") }
        // Check case variants on macOS and protect files staged for removal as well as current index entries.
        git.extra["GIT_ICASE_PATHSPECS"] = "1"
        let index = try await git.run(
            ["ls-files", "-z", "--cached", "--", manifest, path], limit: 4096, timeout: 4)
        let tracked = try await git.run(
            ["ls-files", "-z", "--cached", "--with-tree=HEAD", "--", path], limit: 4096, timeout: 4)
        guard !index.truncated, !tracked.truncated, index.out == Data((manifest + "\0").utf8),
            tracked.out.isEmpty
        else {
            throw Failure("The project manifest must be tracked and the cache must contain no tracked files.")
        }
    }

    func context(_ url: URL, project: URL) throws -> Data {
        let (fd, key) = try openRoot(url)
        defer { close(fd) }
        var context = Data()
        var parent = url
        var info = stat()
        var foundGit = false
        let levels = parts.count
        // Ancestor identity matters even when the same subtree is moved back beneath a new parent.
        for depth in 0..<128 {
            guard lstat(parent.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                throw POSIXError(.ESTALE)
            }
            guard depth != 0 || DiskKey(info) == key else { throw POSIXError(.ESTALE) }
            context.append(contentsOf: (depth == 0 ? stamp(info) : identity(info)).utf8)
            if !foundGit {
                let marker = parent.appendingPathComponent(".git", isDirectory: false)
                if lstat(marker.path, &info) == 0 {
                    guard depth >= levels else { throw Failure("A nested Git worktree owns this cache.") }
                    let type = info.st_mode & S_IFMT
                    guard info.st_uid == geteuid(), type == S_IFDIR || (type == S_IFREG && info.st_nlink == 1)
                    else { throw Failure("The Git worktree marker must be a local file or directory.") }
                    context.append(contentsOf: (type == S_IFDIR ? identity(info) : stamp(info)).utf8)
                    foundGit = true
                } else if errno != ENOENT {
                    throw POSIXError(.EACCES)
                }
            }
            if parent.path == "/" { break }
            parent.deleteLastPathComponent()
        }
        guard foundGit else { throw Failure("Choose a cache inside a local Git worktree.") }
        let (projectFD, _) = try openRoot(project)
        defer { close(projectFD) }
        guard parent.path == "/", fstatat(projectFD, manifest, &info, AT_SYMLINK_NOFOLLOW) == 0,
            info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid()
        else { throw Failure("A local \(manifest) is required to identify this cache.") }
        context.append(contentsOf: stamp(info).utf8)
        return context
    }

    func accepts(_ name: String, directory: Bool, depth: Int) -> Bool {
        switch (kind, directory, depth) {
        case (.webpack, true, 0):
            name.wholeMatch(of: /(?:client|server|edge-server)-(?:production|development)(?:-fallback)?/) != nil
        case (.webpack, false, 1):
            name.wholeMatch(of: /(?:index|[0-9]+)\.pack(?:\.gz|\.br)?(?:\.old)?/) != nil
        case (.turbo, false, 0):
            name.wholeMatch(of: /[0-9a-f]{16}(?:\.tar\.zst|-meta\.json)/) != nil
        case (.cargo, true, 0):
            name.wholeMatch(of: /[A-Za-z0-9_]+-[a-z0-9]+/) != nil
        case (.cargo, true, 1):
            name.wholeMatch(of: /s-[a-z0-9]+-[a-z0-9]+-[a-z0-9]+/) != nil
        case (.cargo, false, 1):
            name.wholeMatch(of: /s-[a-z0-9]+-[a-z0-9]+\.lock/) != nil
        case (.cargo, false, 2):
            ["dep-graph.bin", "query-cache.bin", "work-products.bin", "thin-lto-past-keys.bin"].contains(name)
                || name.wholeMatch(of: /[a-z0-9]+\.(?:o|pre-lto\.bc|thin-lto\.bc)/) != nil
        case (.swift, true, 0):
            name.wholeMatch(of: /[0-9A-Z]+/) != nil
        case (.swift, false, 0...1):
            name == "modules.timestamp" || name == "Session.modulevalidation"
                || name.wholeMatch(of: /[A-Za-z0-9_-]+\.(?:pcm|swiftmodule)/) != nil
        default: false
        }
    }

    func isProduct(_ name: String) -> Bool {
        switch kind {
        case .webpack: name.hasPrefix("index.pack")
        case .turbo: name.hasSuffix(".tar.zst")
        case .cargo: name == "dep-graph.bin"
        case .swift: name.hasSuffix(".pcm") || name.hasSuffix(".swiftmodule")
        }
    }
}

private func identity(_ info: stat) -> String {
    "\(info.st_dev):\(info.st_ino):\(info.st_gen):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec);"
}

private func stamp(_ info: stat) -> String {
    identity(info) + "\(info.st_mode):\(info.st_flags):\(info.st_size):\(info.st_blocks):"
        + "\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec);"
}

private struct CacheTree {
    let rule: CacheRule
    let cutoff = Date().addingTimeInterval(-14 * 86_400)
    let deadline = ContinuousClock.now.advanced(by: .seconds(12))
    var hash = SHA256()
    var bytes: Int64 = 0
    var files = 0
    var entries = 0
    var latest = Date.distantPast
    var foundProduct = false

    mutating func record(_ info: stat, name: String, depth: Int) throws {
        let protected = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND | SF_DATALESS)
        guard info.st_uid == geteuid(), info.st_flags & protected == 0, !TidyPolicy.keeps(name) else {
            throw Failure("The cache includes protected or unavailable items.")
        }
        let modified = modifiedDate(info)
        guard modified <= cutoff else { throw Failure("A cache item was modified in the last 14 days.") }
        latest = max(latest, modified)
        hash.update(data: Data("\(depth):\(name):\(stamp(info))".utf8))
    }

    /// The directory stream takes ownership of fd. Child lookups stay relative to open directories.
    mutating func walk(_ fd: Int32, expected: DiskKey, depth: Int) throws {
        guard let directory = fdopendir(fd) else {
            close(fd)
            throw POSIXError(.EIO)
        }
        defer { closedir(directory) }
        var start = stat()
        guard fstat(fd, &start) == 0, DiskKey(start) == expected else { throw POSIXError(.ESTALE) }
        if depth == 0 { try record(start, name: "", depth: 0) }
        var names = [String]()
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw POSIXError(.EIO) }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            let value = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }
            guard let name = value else { throw POSIXError(.EILSEQ) }
            if name == "." || name == ".." { continue }
            entries += 1
            guard entries <= 75_000, ContinuousClock.now < deadline else {
                throw Failure("The cache is too large to verify in one review.")
            }
            names.append(name)
        }
        for name in names.sorted() {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_dev == expected.device else {
                throw POSIXError(.ESTALE)
            }
            let folder = info.st_mode & S_IFMT == S_IFDIR
            guard
                folder || (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 && info.st_mode & 0o111 == 0),
                rule.accepts(name, directory: folder, depth: depth)
            else { throw Failure("The cache includes a link, special file or unrecognized item.") }
            try record(info, name: name, depth: depth + 1)
            if folder {
                let child = openat(fd, name, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
                guard child >= 0 else { throw POSIXError(.ESTALE) }
                try walk(child, expected: DiskKey(info), depth: depth + 1)
            } else {
                guard info.st_blocks >= 0, info.st_blocks <= (Int64.max - bytes) / 512 else {
                    throw POSIXError(.EOVERFLOW)
                }
                bytes += info.st_blocks * 512
                files += 1
                if rule.isProduct(name) { foundProduct = true }
            }
        }
        var finish = stat()
        guard fstat(fd, &finish) == 0, stamp(start) == stamp(finish) else { throw POSIXError(.ESTALE) }
    }
}
