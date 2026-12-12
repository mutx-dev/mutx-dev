import Darwin
import Foundation

/// A folder a package manager or build tool fills from a manifest in the same checkout.
struct DependencyKind: Sendable {
    let name: String
    let owner: String
    /// fnmatch patterns. One must sit beside the folder and be tracked by Git.
    let manifests: [String]
    /// Lockfile name to the command that restores from it. When not empty, one must sit beside the folder or at the checkout's top level.
    let locks: [String: String]
    let rebuild: String

    static let all: [Self] = {
        let python = ["pyproject.toml", "requirements*.txt", "uv.lock"]
        let node = ["package.json"]
        return [
            Self(
                name: "node_modules", owner: "npm", manifests: node,
                locks: [
                    "package-lock.json": "npm ci", "npm-shrinkwrap.json": "npm ci",
                    "yarn.lock": "yarn install --frozen-lockfile",
                    "pnpm-lock.yaml": "pnpm install --frozen-lockfile",
                    "bun.lock": "bun install --frozen-lockfile", "bun.lockb": "bun install --frozen-lockfile",
                ], rebuild: "npm ci"),
            Self(name: ".venv", owner: "Python", manifests: python, locks: [:], rebuild: "uv sync"),
            Self(name: "venv", owner: "Python", manifests: python, locks: [:], rebuild: "uv sync"),
            Self(
                name: ".build", owner: "SwiftPM", manifests: ["Package.swift"], locks: [:],
                rebuild: "swift build"),
            Self(name: "target", owner: "Cargo", manifests: ["Cargo.toml"], locks: [:], rebuild: "cargo build"),
            Self(
                name: "DerivedData", owner: "Xcode",
                manifests: ["*.xcodeproj", "*.xcworkspace", "Package.swift"],
                locks: [:], rebuild: "a build in Xcode"),
            Self(name: ".next", owner: "Next.js", manifests: node, locks: [:], rebuild: "next build"),
            Self(name: ".turbo", owner: "Turborepo", manifests: node, locks: [:], rebuild: "turbo run build"),
            Self(name: ".nuxt", owner: "Nuxt", manifests: node, locks: [:], rebuild: "nuxt build"),
            Self(
                name: ".svelte-kit", owner: "SvelteKit", manifests: node, locks: [:], rebuild: "svelte-kit sync"
            ),
            Self(name: ".parcel-cache", owner: "Parcel", manifests: node, locks: [:], rebuild: "parcel build"),
            Self(
                name: ".gradle", owner: "Gradle",
                manifests: ["build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"],
                locks: [:], rebuild: "./gradlew build"),
            Self(
                name: "Pods", owner: "CocoaPods", manifests: ["Podfile.lock"], locks: [:],
                rebuild: "pod install"),
        ]
    }()

    static func named(_ name: String) -> Self? { all.first { $0.name == name } }

    func manifest(in names: [String]) -> String? {
        names.first { name in manifests.contains { fnmatch($0, name, 0) == 0 } }
    }
}

/// Finds dependency folders in checkouts. Directory entries only, at most `depth` levels down, one device.
enum DependencyScan {
    static let depth = 6
    static let budget = 250_000

    /// Project folders plus the places agent harnesses create worktrees.
    static func defaultRoots(_ context: TidyContext) -> [URL] {
        let harness = [".codex/worktrees", ".claude/worktrees", ".cursor/worktrees", ".t3"].map {
            context.home.appending(path: $0, directoryHint: .isDirectory)
        }
        return context.projectFolders + harness + [URL(filePath: "/private/tmp", directoryHint: .isDirectory)]
    }

    /// Never enters `.git` or a dependency folder, so a nested `node_modules` is never reported on its own.
    static func folders(in roots: [URL]) -> [URL] {
        var found = [URL]()
        var seen = Set<DiskKey>()
        var remaining = budget
        func visit(_ url: URL, level: Int) {
            for entry in Toolchain.list(url, directoriesOnly: true) where remaining > 0 && entry.name != ".git"
            {
                guard entry.isDirectory, seen.insert(DiskKey(entry.info)).inserted else { continue }
                remaining -= 1
                if DependencyKind.named(entry.name) != nil {
                    found.append(entry.url)
                } else if level < depth {
                    visit(entry.url, level: level + 1)
                }
            }
        }
        for root in roots {
            guard let real = Toolchain.physical(root),
                !real.pathComponents.contains(where: { DependencyKind.named($0) != nil || $0 == ".git" }),
                let info = Toolchain.info(real), info.st_mode & S_IFMT == S_IFDIR,
                seen.insert(DiskKey(info)).inserted
            else { continue }
            visit(real, level: 1)
        }
        return found
    }
}

struct IdleDependenciesRule: TidyRule {
    var roots: @Sendable (TidyContext) -> [URL] = { DependencyScan.defaultRoots($0) }

    let id = "idle-dependencies"
    let title = "Idle dependency folders"
    let summary =
        "node_modules, virtual environments and build folders that Git ignores, in checkouts nobody touched for two weeks."
    let group = TidyGroup.dependencies
    let safety = TidySafety.recoverable
    let defaultHours = 336

    func territory(in context: TidyContext) -> [URL] { DependencyScan.folders(in: roots(context)) }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        var findings = [TidyFinding]()
        for folder in DependencyScan.folders(in: roots(context)) {
            try Task.checkCancellation()
            if let finding = try? await evaluate(folder, context: context, measure: true) {
                findings.append(finding)
            }
        }
        try Task.checkCancellation()
        return findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let url = finding.url else {
            throw Failure("This finding belongs to another rule.")
        }
        try Toolchain.confirm(try await evaluate(url, context: context, measure: false), matches: finding)
    }

    /// Re-derives every piece of evidence from disk and Git. Throws the first reason it doesn't qualify.
    func evaluate(_ folder: URL, context: TidyContext, measure: Bool) async throws -> TidyFinding {
        guard let kind = DependencyKind.named(folder.lastPathComponent) else {
            throw Failure("MUTX doesn’t recognize this dependency folder.")
        }
        let parent = folder.deletingLastPathComponent()
        guard
            !parent.pathComponents.contains(where: { DependencyKind.named($0) != nil || $0 == ".git" }),
            Toolchain.isDirectory(folder)
        else { throw Failure("It’s inside another dependency or Git folder.") }
        try Toolchain.check(folder, context)
        let siblings = Toolchain.list(parent).map(\.name)
        guard let manifest = kind.manifest(in: siblings),
            !manifest.contains(where: { "*?[]\\".contains($0) })
        else { throw Failure("No \(kind.manifests.joined(separator: " or ")) sits beside it.") }

        var git = Git(at: parent)
        let paths = try await git.run(["rev-parse", "--absolute-git-dir", "--show-toplevel"], timeout: 5)
        let lines = String(decoding: paths.out, as: UTF8.self).split(separator: "\n").map(String.init)
        guard lines.count == 2 else { throw Failure("Git couldn’t identify the checkout.") }
        let gitDirectory = URL(filePath: lines[0], directoryHint: .isDirectory)
        let checkout = URL(filePath: lines[1], directoryHint: .isDirectory)
        guard parent.path == checkout.path || parent.path.hasPrefix(checkout.path + "/") else {
            throw Failure("It isn’t inside the checkout Git reports.")
        }
        try Toolchain.check(checkout, context)

        var rebuild = kind.rebuild
        var stamps = [
            folder, parent, checkout, parent.appending(path: manifest), gitDirectory.appending(path: "index"),
        ]
        if !kind.locks.isEmpty {
            let lock =
                siblings.first { kind.locks[$0] != nil }.map { parent.appending(path: $0) }
                ?? Toolchain.list(checkout).first { kind.locks[$0.name] != nil }?.url
            guard let lock else { throw Failure("No lockfile pins what it would reinstall.") }
            rebuild = kind.locks[lock.lastPathComponent] ?? rebuild
            stamps.append(lock)
        }
        // Package managers rewrite the folder itself, the manifest or the lockfile; editing the checkout touches the index.
        // Files inside node_modules keep publish dates, so their times say nothing about use.
        guard let newest = stamps.compactMap(Toolchain.modified).max(),
            newest <= Toolchain.cutoff(self, context)
        else { throw Failure("The checkout changed in the last \(context.hours(for: self)) hours.") }

        // check-ignore rejects literal pathspec magic. The names come from the fixed kinds and a matched manifest.
        git.extra["GIT_LITERAL_PATHSPECS"] = "0"
        let ignored = try await git.run(
            ["check-ignore", "-q", "--", kind.name], accepting: [0, 1], timeout: 5)
        guard ignored.status == 0 else { throw Failure("Git doesn’t ignore it.") }
        git.extra["GIT_ICASE_PATHSPECS"] = "1"
        let listed = try await git.run(
            ["ls-files", "-z", "--cached", "--with-tree=HEAD", "--", manifest, kind.name], limit: 1024 * 1024,
            timeout: 5)
        let tracked = listed.out.split(separator: 0).map { String(decoding: $0, as: UTF8.self).lowercased() }
        let (lowerManifest, lowerName) = (manifest.lowercased(), kind.name.lowercased())
        guard !listed.truncated,
            tracked.contains(where: { $0 == lowerManifest || $0.hasPrefix(lowerManifest + "/") }),
            !tracked.contains(where: { $0 == lowerName || $0.hasPrefix(lowerName + "/") })
        else { throw Failure("Git must track \(manifest) and nothing inside \(kind.name).") }

        let fingerprint = try Fingerprint.of(folder)
        let bytes = measure ? TreeStats.measure(folder, deadline: Date().addingTimeInterval(20)).bytes : 0
        let name = checkout.lastPathComponent + parent.path.dropFirst(checkout.path.count)
        return TidyFinding(
            rule: id, path: folder.path, title: "\(kind.name) in \(name)",
            detail:
                "Git ignores it and tracks nothing inside, and the checkout hasn’t changed in \(Toolchain.days(since: newest, context)) days. Restore it with \(rebuild).",
            bytes: bytes, lastActivity: newest, owner: kind.owner, action: .trash, fingerprint: fingerprint)
    }
}

/// BuildReview's compiler and bundler caches, found in the same checkouts as dependency folders.
struct BuildCachesRule: TidyRule {
    var roots: @Sendable (TidyContext) -> [URL] = { DependencyScan.defaultRoots($0) }

    let id = "build-caches"
    let title = "Build caches"
    let summary =
        "Next.js, Turborepo, SwiftPM module and Rust incremental caches that Git ignores and nobody used for two weeks."
    let group = TidyGroup.caches
    let safety = TidySafety.regenerable
    let defaultHours = 336
    static let groups: Set<String> = [".next", ".turbo", ".build", "target"]

    // The idle-dependencies territory already contains every cache folder.
    func territory(in context: TidyContext) -> [URL] { [] }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        var findings = [TidyFinding]()
        for group in DependencyScan.folders(in: roots(context))
        where Self.groups.contains(group.lastPathComponent) {
            for cache in BuildReview.candidates(in: group) where Toolchain.isDirectory(cache) {
                try Task.checkCancellation()
                if let finding = try? await evaluate(cache, context: context) { findings.append(finding) }
            }
        }
        try Task.checkCancellation()
        return findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let url = finding.url else {
            throw Failure("This finding belongs to another rule.")
        }
        try Toolchain.confirm(try await evaluate(url, context: context), matches: finding)
    }

    func evaluate(_ cache: URL, context: TidyContext) async throws -> TidyFinding {
        try Toolchain.check(cache, context)
        let fingerprint = try Fingerprint.of(cache)
        // BuildReview accepts only its fixed cache paths, checks Git and requires every file to be two weeks old.
        let review = try await BuildReview.evaluate(cache)
        guard review.lastModified <= Toolchain.cutoff(self, context) else {
            throw Failure("Something inside it changed in the last \(context.hours(for: self)) hours.")
        }
        let parts = cache.pathComponents
        let start = parts.lastIndex(where: Self.groups.contains) ?? parts.count - 1
        let project = start > 0 ? parts[start - 1] : ""
        return TidyFinding(
            rule: id, path: cache.path, title: parts[start...].joined(separator: "/") + " in " + project,
            detail: review.reason, bytes: review.bytes, lastActivity: review.lastModified,
            owner: DependencyKind.named(parts[start])?.owner, action: .trash, fingerprint: fingerprint)
    }
}
