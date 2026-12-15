import Darwin
import Foundation

/// Git's own scratch in a repository's object store: quarantine folders (`objects/tmp_objdir-*`) and half-written
/// packs and indexes (`objects/pack/tmp_pack_*`, `tmp_idx_*`) that a killed fetch, push, clone or gc leaves behind.
/// Git never reads them again. Only repositories the worktree census found are searched, and nothing is touched while
/// a Git process works in the repository.
struct GitTempObjectsRule: TidyRule {
    var shared = WorktreeCensus.sharedTemporary
    let id = "git-temp-objects"
    let title = "Git temporary objects"
    let summary =
        "Half-written packs and quarantine folders that a stopped fetch, push or gc left in a repository’s object store."
    let group = TidyGroup.worktrees
    let safety = TidySafety.regenerable
    let defaultHours = 1

    /// Exactly the temporary entries present now, found without running Git, so coverage never claims a whole
    /// object store and the executor can check a finding is one of them.
    func territory(in context: TidyContext) -> [URL] {
        var commons = [String: URL]()
        for (root, depth) in WorktreeCensus.roots(context, shared: shared) {
            for checkout in WorktreeCensus.checkouts(under: root, depth: depth) {
                if let common = WorktreeCensus.commonDirectory(ofCheckout: checkout) {
                    commons[common.path] = common
                }
            }
        }
        return commons.values.flatMap(Self.candidates)
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        var findings = [TidyFinding]()
        var skipped = 0
        for hint in try await WorktreeCensus.survey(context, shared: shared).repositories {
            try Task.checkCancellation()
            let candidates = Self.candidates(hint.commonDir)
            guard !candidates.isEmpty else { continue }
            guard let repository = try? await WorktreeCensus.verified(hint) else {
                try Task.checkCancellation()
                skipped += 1
                continue
            }
            for url in candidates {
                try Task.checkCancellation()
                guard let fingerprint = try? Fingerprint.of(url) else { continue }
                let stats = TreeStats.measure(url, deadline: Date().addingTimeInterval(30))
                guard refusal(url, stats, repository, context) == nil else { continue }
                let quiet = context.now.timeIntervalSince(stats.newest ?? context.now)
                findings.append(
                    TidyFinding(
                        rule: id, path: url.path, title: "\(Self.kind(url)) in \(Self.name(repository))",
                        detail:
                            "Git’s temporary \(Self.kind(url).lowercased()) from a stopped fetch, push or gc, untouched for \(idle(quiet)); no Git process is working in \(Self.name(repository)).",
                        bytes: stats.bytes, lastActivity: stats.newest, owner: "Git", action: .trash,
                        fingerprint: fingerprint))
            }
        }
        if skipped > 0 {
            let count = skipped == 1 ? "one repository" : "\(skipped) repositories"
            findings.append(
                TidyFinding(
                    rule: id, path: nil, title: "Incomplete Git object check",
                    detail: "Git couldn’t verify temporary objects in \(count).", bytes: 0, lastActivity: nil,
                    owner: "Git", action: .report, fingerprint: ""))
        }
        return findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard let url = finding.url else { throw Failure("The finding has no path.") }
        try Fingerprint.verify(url, finding.fingerprint)
        guard let common = Self.common(of: url), Self.candidates(common).map(\.path).contains(url.path) else {
            throw Failure("It isn’t a Git temporary object any more.")
        }
        let repository = try await WorktreeCensus.load(common)
        let stats = TreeStats.measure(url, deadline: Date().addingTimeInterval(30))
        let checkouts = WorktreeSurvey.Repository(commonDir: common, checkouts: repository.entries.map(\.path))
        if let refusal = refusal(url, stats, checkouts, context) { throw Failure(refusal) }
        guard let then = finding.lastActivity, let now = stats.newest, now <= then else {
            throw Failure("Git wrote to it after MUTX found it.")
        }
    }

    private func refusal(
        _ url: URL, _ stats: TreeStats, _ repository: WorktreeSurvey.Repository, _ context: TidyContext
    ) -> String? {
        guard stats.complete, let newest = stats.newest else { return "MUTX couldn’t measure all of it." }
        if stats.kept { return "Something inside it is protected." }
        let quiet = context.now.timeIntervalSince(newest)
        if quiet < TimeInterval(context.hours(for: self)) * 3600 {
            return "Git wrote to it \(idle(quiet)) ago."
        }
        if let git = Self.git(in: repository, context) {
            return "Git is running in the repository (\(git.pid))."
        }
        return context.blocker(for: url)
    }

    /// A Git process (`git`, `git-remote-https`, …) whose working directory or open file is in the repository: one
    /// of its checkouts or its Git directory.
    static func git(in repository: WorktreeSurvey.Repository, _ context: TidyContext) -> Liveness.Holder? {
        let folders = ([repository.commonDir] + repository.checkouts).map {
            StorageLocation.physical($0).path.lowercased()
        }
        return context.liveness.holders.first { holder in
            guard holder.name == "git" || holder.name.hasPrefix("git-") else { return false }
            let path = StorageLocation.physical(URL(filePath: holder.path)).path.lowercased()
            return folders.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
    }

    /// Temporary entries of the object store in `common`: real folders named `tmp_objdir-*` in `objects`, and real
    /// files named `tmp_pack_*` or `tmp_idx_*` in `objects/pack`. Symbolic links never count.
    static func candidates(_ common: URL) -> [URL] {
        let objects = common.appending(path: "objects", directoryHint: .isDirectory)
        let pack = objects.appending(path: "pack", directoryHint: .isDirectory)
        func entries(_ folder: URL, _ prefixes: [String], _ type: mode_t) -> [URL] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            return names.sorted().filter { name in prefixes.contains(where: name.hasPrefix) }.compactMap {
                name in
                let url = folder.appending(
                    path: name, directoryHint: type == S_IFDIR ? .isDirectory : .notDirectory)
                var st = stat()
                return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == type ? url : nil
            }
        }
        return entries(objects, ["tmp_objdir-"], S_IFDIR) + entries(pack, ["tmp_pack_", "tmp_idx_"], S_IFREG)
    }

    /// The Git directory whose object store holds `url`.
    private static func common(of url: URL) -> URL? {
        var folder = url.deletingLastPathComponent()
        if folder.lastPathComponent == "pack" { folder.deleteLastPathComponent() }
        guard folder.lastPathComponent == "objects" else { return nil }
        return StorageLocation.physical(folder.deletingLastPathComponent())
    }

    private static func kind(_ url: URL) -> String {
        let name = url.lastPathComponent
        if name.hasPrefix("tmp_objdir-") { return "Quarantine folder" }
        return name.hasPrefix("tmp_idx_") ? "Partial pack index" : "Partial pack"
    }

    private static func name(_ repository: WorktreeSurvey.Repository) -> String {
        (repository.checkouts.first ?? repository.commonDir.deletingLastPathComponent()).lastPathComponent
    }
}
