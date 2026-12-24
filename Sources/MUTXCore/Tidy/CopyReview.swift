import CryptoKit
import Darwin
import Foundation
import MUTXSystem

extension SpaceReview {
    /// An explicit local review. Neither the inventory nor the possible matches enter the survey cache.
    package static func copies(_ context: TidyContext) async -> Self {
        let task = Task.detached(priority: .caller) { CopyScan(context).review() }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

/// Executor only. No ordinary survey, policy or schedule can ask this rule to discover a file.
struct CopyReviewRule: TidyRule {
    static let ruleID = "personal-copies"
    fileprivate static let areas: [MediaArea] = [.downloads, .movies, .music, .pictures, .documents]
    /// Large files of one type and exactly one length are suggested even with different names, such as a renamed
    /// export or a second download. Smaller ones need a matching name too. Compare still decides.
    static let renamedMinimum: Int64 = 50_000_000
    let id = Self.ruleID
    let title = "Possible copies"
    let summary = "Only local media or installers you selected for comparison with a file that stays."
    let group = TidyGroup.captures
    let safety = TidySafety.irreplaceable
    let defaultHours = 0

    func territory(in context: TidyContext) -> [URL] { Self.areas.map { $0.root(context.home) } }

    func findings(in context: TidyContext) async throws -> [TidyFinding] { [] }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        _ = try retained(finding, in: context)
    }

    /// Both compare and move recheck the same pair. The kept path alone never authorizes a file read.
    func retained(_ finding: TidyFinding, in context: TidyContext) throws -> URL {
        try Task.checkCancellation()
        guard let pair = pair(finding, context) else { throw Failure("Choose a file from Copies again.") }
        let review = CopyScan(context, checking: pair).review()
        try Task.checkCancellation()
        guard review.problems.isEmpty, let item = review.items.first, let fresh = item.finding,
            item.compareWith?.path == pair[1].path, fresh.bytes == finding.bytes,
            fresh.lastActivity == finding.lastActivity, fresh.title == finding.title,
            fresh.owner == finding.owner
        else {
            throw Failure("One of the files changed, is in use or can’t be checked. Review the pair again.")
        }
        try Toolchain.confirm(fresh, matches: finding)
        return pair[1]
    }

    func activityTargets(for finding: TidyFinding, in context: TidyContext) -> [URL] {
        guard let pair = pair(finding, context) else { return [] }
        // Nothing acts on a file in Documents. `retained` checks that it hasn’t changed since the comparison.
        let documents = MediaArea.documents.root(context.home).path + "/"
        var urls = pair.filter { !$0.path.hasPrefix(documents) }
        for file in urls {
            let parts = file.path.dropFirst(context.home.path.count + 1).split(separator: "/")
            guard parts.count > 2 else { continue }
            let folder = context.home.appending(
                path: parts.prefix(2).joined(separator: "/"), directoryHint: .isDirectory)
            if !urls.contains(folder) { urls.append(folder) }
        }
        return urls
    }

    /// Reject untrusted path spellings before constructing a URL or touching either file.
    private func pair(_ finding: TidyFinding, _ context: TidyContext) -> [URL]? {
        let prefix = context.home.path + "/"
        guard finding.rule == id, finding.action.kind == .trash, finding.action.arguments.count == 3,
            let target = finding.path, target.hasPrefix(prefix)
        else { return nil }
        let paths = [String(target.dropFirst(prefix.count)), finding.action.arguments[0]]
        // Documents is where people keep things, so a copy there always stays.
        guard !paths[0].hasPrefix(MediaArea.documents.rawValue + "/") else { return nil }
        for path in paths {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard (2...CopyScan.maximumDepth + 2).contains(parts.count),
                Self.areas.contains(where: { $0.rawValue == parts[0] }),
                !parts.contains(where: { $0.isEmpty || $0.hasPrefix(".") || $0.utf8.contains(0) })
            else { return nil }
        }
        return paths.map { context.home.appending(path: $0, directoryHint: .notDirectory) }
    }
}

private final class CopyScan {
    static let maximumDepth = 16
    private static let maximumEntries = 200_000
    private static let maximumFiles = 60_000
    private static let maximumFolders = 10_000
    private static let maximumRows = 1_000
    private static let archives: Set<String> = ["zip", "tar", "gz", "7z", "rar"]
    private static let forbidden = UInt32(
        UF_HIDDEN | UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND | SF_DATALESS)
    private let incomplete = "Some folders couldn’t be fully checked. Their files were kept."
    private let context: TidyContext
    private let rule = CopyReviewRule()
    private let reader = DirectoryReader()
    // Reserve five seconds for actual matches if a large collection uses the entire listing budget.
    private let listingDeadline = ContinuousClock.now.advanced(by: .seconds(15))
    private let excluded: [String]
    /// For an action, visit only the two paths but still look for project and keep markers beside each ancestor.
    private let wanted: [String: Set<String>]?
    private var problems = Set<String>()
    private var entries = 0
    private var files = 0
    private var folders = 0
    private var groups = [Match: [Candidate]]()

    /// `renamed` groups by extension alone, for files of at least `renamedMinimum` bytes.
    private struct Match: Hashable {
        let name: String
        let length: Int64
        var renamed = false
    }

    private struct Candidate {
        let url: URL
        let ancestors: String
        let identity: PathIdentity
        let numbered: Bool
        let inbox: Bool
        let documents: Bool
        let advice: Bool

        func preferred(to other: Candidate) -> Bool {
            if documents != other.documents { return documents }
            if numbered != other.numbered { return !numbered }
            if inbox != other.inbox { return !inbox }
            return url.path < other.url.path
        }
    }

    init(_ context: TidyContext, checking pair: [URL]? = nil) {
        self.context = TidyContext(
            home: context.home, temporary: context.temporary, now: context.now, liveness: context.liveness,
            policy: context.policy.fresh(), projectFolders: context.projectFolders)
        excluded =
            (context.policy.protected
            + context.projectFolders.map {
                StorageLocation.physical($0.standardizedFileURL).path
            }).map { $0.lowercased() }
        wanted = pair.map { pair in
            var children = [String: Set<String>]()
            for file in pair {
                var child = file
                while child.path.hasPrefix(context.home.path + "/") {
                    let parent = child.deletingLastPathComponent()
                    children[parent.path, default: []].insert(child.lastPathComponent)
                    child = parent
                }
            }
            return children
        }
    }

    /// The VFS setting is thread-local. All metadata checks below are synchronous.
    func review() -> SpaceReview {
        guard context.liveness.summary.complete, context.liveness.summary.bollardProblem == nil else {
            return .init(
                items: [], problems: ["MUTX couldn’t verify activity. Check again before reviewing copies."])
        }
        guard !Task.isCancelled, geteuid() != 0, context.home.path != "/",
            context.policy.mode(for: rule) != .off
        else { return .init(items: [], problems: []) }
        let kind = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(kind, IOPOL_SCOPE_THREAD)
        guard previous >= 0, setiopolicy_np(kind, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        else { return .init(items: [], problems: [incomplete]) }
        defer { setiopolicy_np(kind, IOPOL_SCOPE_THREAD, previous) }
        do {
            let (fd, home) = try openRoot(context.home)
            defer { close(fd) }
            var volume = statfs()
            var marker = stat()
            guard fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
                fstatat(fd, ".git", &marker, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT,
                fstatat(fd, ".mutx-keep", &marker, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT
            else { return .init(items: [], problems: [incomplete]) }
            for area in CopyReviewRule.areas {
                if let wanted, wanted[context.home.path]?.contains(area.rawValue) != true { continue }
                if [.downloads, .documents].contains(area),
                    !CoverageReport.hasFullDiskAccess(home: context.home)
                {
                    problems.insert("\(area.rawValue) was skipped because MUTX doesn’t have Full Disk Access.")
                    continue
                }
                try visit(area.root(context.home), area: area, home: home, depth: 0, ancestors: "\(home.inode)")
            }
        } catch { problems.insert(incomplete) }
        if Task.isCancelled { return .init(items: [], problems: []) }
        let items = matches()
        return .init(items: Task.isCancelled ? [] : items, problems: problems.sorted())
    }

    private func visit(_ folder: URL, area: MediaArea, home: DiskKey, depth: Int, ancestors: String) throws {
        guard !Task.isCancelled, .now < listingDeadline else { throw Failure(incomplete) }
        if let wanted, wanted[folder.path] == nil { return }
        let lower = folder.path.lowercased()
        guard !excluded.contains(where: { lower == $0 || lower.hasPrefix($0 + "/") }) else { return }
        let fd: Int32
        let key: DiskKey
        do {
            (fd, key) = try openRoot(folder)
        } catch POSIXError.ENOENT where depth == 0 { return } catch {
            problems.insert(incomplete)
            return
        }
        defer { close(fd) }
        var info = stat()
        guard key.device == home.device, fstat(fd, &info) == 0, local(folder, info, directory: true),
            depth != 1 || area == .documents || context.blocker(for: folder) == nil
        else { return }
        let chain = ancestors + "/\(key.inode)"
        var children = [URL]()
        var candidates = [(Match, Candidate)]()
        var project = false
        let only = wanted?[folder.path]
        let code = try reader.read(fd) { entry in
            entries += 1
            if entries > Self.maximumEntries
                || (entries & 255 == 0 && (Task.isCancelled || .now >= listingDeadline))
            {
                throw Failure(incomplete)
            }
            guard let name = entry.name, entry.error == 0 else {
                project = true; problems.insert(incomplete); return
            }
            if MediaKind.projectMarker(name) { project = true }
            guard !project, only?.contains(name) != false, !name.hasPrefix("."), !entry.isMountPoint,
                entry.info.st_dev == home.device, entry.info.st_uid == geteuid(),
                entry.info.st_flags & Self.forbidden == 0
            else { return }
            if entry.type == S_IFDIR {
                guard MediaKind.plainFolder(name), !MediaKind.library(name, area: area), !Self.privateName(name)
                else { return }
                guard depth < Self.maximumDepth, folders < Self.maximumFolders else {
                    problems.insert(incomplete)
                    return
                }
                folders += 1
                children.append(folder.appending(component: name, directoryHint: .isDirectory))
            } else if entry.type == S_IFREG, entry.info.st_nlink == 1, entry.info.st_size > 0,
                entry.info.st_blocks > 0, entry.info.st_mode & 0o111 == 0, !TidyPolicy.keeps(name),
                let dot = name.lastIndex(of: ".")
            {
                let ext = name[name.index(after: dot)...].lowercased()
                let advice = area == .downloads && Self.archives.contains(ext)
                guard
                    MediaKind.audio.contains(ext) || MediaKind.video.contains(ext)
                        || MediaKind.images.contains(ext)
                        || (area == .downloads && MediaKind.installer(name)) || advice
                else { return }
                guard files < Self.maximumFiles else { throw Failure(incomplete) }
                files += 1
                let url = folder.appending(component: name, directoryHint: .notDirectory)
                let original = name.contains(" ") ? DownloadNames.original(of: url) : nil
                let base = original ?? url
                guard !Self.privateName(base.deletingPathExtension().lastPathComponent) else { return }
                let match = Match(name: base.lastPathComponent.lowercased(), length: entry.info.st_size)
                candidates.append(
                    (
                        match,
                        Candidate(
                            url: url, ancestors: chain, identity: PathIdentity(entry.info),
                            numbered: original != nil, inbox: area == .downloads,
                            documents: area == .documents, advice: advice)
                    ))
            }
        }
        // A marker may be the last entry in a folder. Publish nothing from a partial or changing listing.
        guard code == 0, PathIdentity.of(folder.path) == PathIdentity(info) else {
            problems.insert(incomplete)
            return
        }
        guard !project else { return }
        for (match, candidate) in candidates {
            groups[match, default: []].append(candidate)
            let ext = candidate.url.pathExtension.lowercased()
            if match.length >= CopyReviewRule.renamedMinimum {
                groups[Match(name: ext, length: match.length, renamed: true), default: []].append(candidate)
            }
        }
        for child in children {
            try visit(child, area: area, home: home, depth: depth + 1, ancestors: chain)
        }
    }

    private static func privateName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return TidyPolicy.keeps(name) || lower == "library" || lower == "application support"
            || lower == "repositories" || lower == "projects" || lower.hasPrefix("archive")
            || ["backup", "time machine", "password", "credential", "keychain", "secret", "session", "history"]
                .contains(where: lower.contains)
    }

    private func local(_ url: URL, _ info: stat, directory: Bool) -> Bool {
        guard info.st_uid == geteuid(), info.st_flags & Self.forbidden == 0,
            let values = try? url.resourceValues(forKeys: [
                .isAliasFileKey, .isUbiquitousItemKey, .isPackageKey,
            ]),
            values.isAliasFile == false, !directory || values.isPackage == false
        else { return false }
        // Documents often syncs to iCloud. A file there is only compared and always stays, and one that isn't
        // downloaded is already out by its flags.
        let documents = MediaArea.documents.root(context.home).path
        if url.path == documents || url.path.hasPrefix(documents + "/") { return true }
        return !(values.isUbiquitousItem ?? FileManager.default.isUbiquitousItem(at: url))
    }

    private func check(_ candidate: Candidate, length: Int64) -> stat? {
        let url = candidate.url
        var info = stat()
        // No rule may act in Documents, so its files are blocked. Here they are only the copy that stays.
        guard candidate.documents || context.blocker(for: url) == nil, lstat(url.path, &info) == 0,
            PathIdentity(info) == candidate.identity, info.st_mode & S_IFMT == S_IFREG,
            info.st_nlink == 1, info.st_mode & 0o111 == 0, info.st_size == length,
            info.st_blocks > 0, local(url, info, directory: false)
        else { return nil }
        return info
    }

    private func matches() -> [SpaceReview.Item] {
        var items = [SpaceReview.Item]()
        let deadline = listingDeadline.advanced(by: .seconds(5))
        // Name matches come first, so a pair that also matches by name keeps that stronger description.
        let matches = groups.keys.filter { (groups[$0]?.count ?? 0) > 1 }.sorted {
            if $0.renamed != $1.renamed { return !$0.renamed }
            return $0.length == $1.length ? $0.name < $1.name : $0.length > $1.length
        }
        var listed = Set<String>()
        outer: for match in matches {
            guard !Task.isCancelled, .now < deadline else { problems.insert(incomplete); break }
            guard let group = groups[match] else { continue }
            let ordered = group.sorted { $0.preferred(to: $1) }
            guard let kept = ordered.first, let original = check(kept, length: match.length) else { continue }
            for file in ordered.dropFirst() where !file.documents {
                guard items.count < Self.maximumRows, !Task.isCancelled, .now < deadline else {
                    problems.insert(
                        "Only part of this review is shown. Check again after reviewing these files.")
                    break outer
                }
                guard
                    match.renamed || !kept.numbered
                        || file.url.lastPathComponent.lowercased() == kept.url.lastPathComponent.lowercased(),
                    !listed.contains(file.url.path),
                    let info = check(file, length: match.length), info.st_ino != original.st_ino
                else { continue }
                let latest = Date(
                    timeIntervalSince1970: Double(max(file.identity.modified, file.identity.changed)) / 1e9)
                guard latest <= Toolchain.cutoff(rule, context) else { continue }
                let name = file.url.lastPathComponent
                let bytes = Int64(info.st_blocks) * 512
                let relative = String(kept.url.path.dropFirst(context.home.path.count + 1))
                let detail =
                    match.renamed
                    ? "Possible match by type and exact size, under another name. “\(relative)” stays in place."
                    : "Possible match by name and size. “\(relative)” stays in place."
                // Pin both paths and their parent identities, but not directory timestamps. Moving a selected
                // sibling changes those timestamps and must not invalidate a second confirmed selection.
                let proof = [
                    file.url.path, file.ancestors, SystemFingerprint.of(info), kept.url.path,
                    kept.ancestors, SystemFingerprint.of(original), String(match.length),
                ].joined(separator: "\0")
                let digest = Data(SHA256.hash(data: Data(proof.utf8))).base64EncodedString()
                let finding =
                    file.advice || kept.advice
                    ? nil
                    : TidyFinding(
                        rule: rule.id, path: file.url.path, title: name, detail: detail, bytes: bytes,
                        lastActivity: latest,
                        owner: "Personal files",
                        action: TidyAction(.trash, [relative, digest, SystemFingerprint.of(original)]),
                        fingerprint: SystemFingerprint.of(info))
                listed.insert(file.url.path)
                items.append(
                    .init(
                        url: file.url, title: name, detail: detail, bytes: bytes,
                        finding: finding, groups: [], compareWith: kept.url))
            }
        }
        return items.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
    }
}
