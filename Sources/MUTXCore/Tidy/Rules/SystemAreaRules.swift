import Darwin
import Foundation
import MUTXSystem

extension TidyEngine {
    /// Rules for root-owned areas. They find nothing until the person turns on the system helper, and every action
    /// goes through it: the helper checks the item again as root and moves it into its holding folder.
    static var systemRules: [any TidyRule] {
        SystemCleanup.allCases.map { SystemCleanupRule(cleanup: $0) } + [SystemAreasRule()]
    }
}

/// One allowlisted root cleanup. The helper decides what qualifies; the rule adds the person's own protections and
/// their process census, and re-checks the identity before the executor asks the helper to act.
struct SystemCleanupRule: TidyRule, TidyActionKinds {
    let cleanup: SystemCleanup
    var helper: @Sendable () -> any SystemHelping = { SystemHelperClient.live }
    var roots = SystemRoots()
    /// The developer folder `xcode-select -p` prints for this user, which may differ from the system's.
    var selected: @Sendable () async -> String? = OldXcodeAppsRule().selected

    let actions: Set<TidyAction.Kind> = [.system]
    let group = TidyGroup.system
    /// Root areas always ask first, whatever their class: the person turned the helper on to review them.
    let defaultMode = TidyMode.review

    var id: String {
        switch cleanup {
        case .installer: "system-installers"
        case .simulatorCache: "system-simulator-caches"
        case .simulatorRuntime: "system-simulator-runtimes"
        case .xcode: "system-xcode-copies"
        case .libraryCache: "system-library-caches"
        }
    }

    var title: String {
        switch cleanup {
        case .installer: "Old macOS installers"
        case .simulatorCache: "Stale simulator caches"
        case .simulatorRuntime: "Unused system simulator runtimes"
        case .xcode: "Old system Xcode copies"
        case .libraryCache: "Idle system caches"
        }
    }

    var summary: String {
        switch cleanup {
        case .installer: "Install macOS apps in /Applications for a macOS older than the one running."
        case .simulatorCache:
            "Simulator caches in /Library/Developer/CoreSimulator built for an earlier macOS build."
        case .simulatorRuntime:
            "Simulator runtimes in /Library/Developer that no simulator of any user on this Mac uses."
        case .xcode: "Root-owned Xcode copies in /Applications older than the selected Xcode."
        case .libraryCache: "Entries in /Library/Caches, other than Apple’s, that nothing changed for a month."
        }
    }

    var safety: TidySafety {
        cleanup == .simulatorCache || cleanup == .libraryCache ? .regenerable : .recoverable
    }
    var defaultHours: Int { cleanup.minimumHours }

    func territory(in context: TidyContext) -> [URL] {
        let folder = roots.folder(cleanup)
        switch cleanup {
        case .simulatorCache, .simulatorRuntime, .libraryCache:
            return [URL(filePath: folder, directoryHint: .isDirectory)]
        case .installer, .xcode:
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            return names.filter { name in
                var info = stat()
                let path = folder + "/" + name
                let owned =
                    lstat(path, &info) == 0 && info.st_uid == roots.owner && info.st_mode & S_IFMT == S_IFDIR
                return owned
                    && (cleanup == .xcode
                        ? name.hasPrefix("Xcode") && name.hasSuffix(".app") : name.hasPrefix("Install "))
            }.map { URL(filePath: folder + "/" + $0, directoryHint: .isDirectory) }
        }
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        let helper = helper()
        guard helper.available else { return [] }
        let candidates = try await Self.memo.value(String(context.now.timeIntervalSince1970)) {
            try await helper.candidates()
        }
        let mine = await selected()
        return candidates.filter { $0.cleanup == cleanup }.compactMap { candidate in
            let url = URL(filePath: candidate.path)
            guard context.systemBlocker(for: url) == nil, !Self.selects(mine, candidate.path) else {
                return nil
            }
            return TidyFinding(
                rule: id, path: candidate.path, title: url.deletingPathExtension().lastPathComponent,
                detail: candidate.detail, bytes: candidate.bytes, lastActivity: candidate.newest,
                owner: cleanup == .installer || cleanup == .libraryCache ? "macOS" : "Xcode",
                action: TidyAction(.system, [cleanup.rawValue]), fingerprint: candidate.fingerprint)
        }
    }

    /// Only what the helper can check again as root: the folder, the name and the identity. Its contents, idle time
    /// and evidence are the helper's to judge right before it moves the item.
    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let url = finding.url,
            finding.action == TidyAction(.system, [cleanup.rawValue])
        else { throw Failure("This finding belongs to another rule.") }
        guard url.deletingLastPathComponent().path == roots.folder(cleanup) else {
            throw Failure("It isn’t in \(roots.folder(cleanup)).")
        }
        guard helper().available else { throw Failure("The system helper is off.") }
        if cleanup == .xcode, Self.selects(await selected(), url.path) {
            throw Failure("It’s the Xcode xcode-select picks for you.")
        }
        try Fingerprint.verify(url, finding.fingerprint)
    }

    static func selects(_ developer: String?, _ app: String) -> Bool {
        developer.map { ($0 + "/").hasPrefix(app + "/") } ?? false
    }

    /// One helper survey serves all five rules of an engine survey.
    private static let memo = SurveyMemo<[SystemCandidate]>()
}

/// Sizes of root-only areas, so coverage can name where the rest of the disk went. Reports only.
struct SystemAreasRule: TidyRule {
    var helper: @Sendable () -> any SystemHelping = { SystemHelperClient.live }

    let id = "system-areas"
    let title = "System areas"
    let summary =
        "Sizes of system databases, logs, Spotlight, caches, simulator files, installers and other accounts’ temporary folders. Listed for their size."
    let group = TidyGroup.system
    let safety = TidySafety.irreplaceable
    let defaultHours = 0

    func territory(in context: TidyContext) -> [URL] {
        SystemArea.all.map { URL(filePath: $0.path, directoryHint: .isDirectory) }
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        let helper = helper()
        guard helper.available else { return [] }
        return try await helper.measure().filter { $0.bytes > 0 }.map { area in
            TidyFinding(
                rule: id, path: area.path, title: area.title,
                detail: (area.complete
                    ? "Measured as root." : "Measured as root, but part of it couldn’t be read.")
                    + (area.count.map { " \($0) folders." } ?? ""),
                bytes: area.bytes, lastActivity: nil, owner: "macOS", action: TidyAction(.report, [area.area]),
                fingerprint: area.area)
        }
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        throw Failure("Shown for coverage only. Nothing to do.")
    }
}

extension TidyContext {
    /// The person's own gates for a root-owned item: a plain absolute path, not protected by policy, and no process
    /// of theirs in it. Ownership, links, markers inside and every other user's processes are the helper's to check.
    func systemBlocker(for url: URL) -> String? {
        let path = url.path
        guard path.hasPrefix("/"), !path.utf8.contains(0),
            !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else { return "The path isn’t absolute." }
        if policy.protects(url, checkingMarkers: false) { return "It’s protected." }
        if let holder = liveness.holder(of: url) {
            return holder.pid == 0
                ? "MUTX couldn’t check every process, so it treats this as in use."
                : "In use by \(holder.name) (\(holder.pid))."
        }
        return nil
    }
}
