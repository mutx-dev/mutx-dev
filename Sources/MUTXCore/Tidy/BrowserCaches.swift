import Darwin
import Foundation

/// Only macOS's separate cache tree. Neither discovery nor revalidation enters the browser's data profile.
struct BrowserCache {
    private struct Browser {
        let folder: String
        let owner: String
        var firefox: Bool { owner == "Firefox" }

        func accepts(_ profile: String) -> Bool {
            if firefox {
                return profile.wholeMatch(of: #/[a-z0-9]{8}\.[A-Za-z0-9][A-Za-z0-9._ -]*/#) != nil
            }
            return profile == "Default" || profile.wholeMatch(of: #/Profile [1-9][0-9]*/#) != nil
        }

        func running(_ activity: Liveness) -> Bool {
            var names: Set<String> = [owner]
            if folder.hasPrefix("Google/Chrome") { names.insert("Google Chrome") }
            if firefox { names.formUnion(["firefox", "firefox-bin", "plugin-container"]) }
            return activity.running(names)
                || activity.programs.contains { program in
                    names.contains { program.hasPrefix($0 + " Helper") }
                }
        }
    }

    private static let browsers: [Browser] = [
        .init(folder: "Google/Chrome", owner: "Google Chrome"),
        .init(folder: "Google/Chrome Beta", owner: "Google Chrome Beta"),
        .init(folder: "Google/Chrome Canary", owner: "Google Chrome Canary"),
        .init(folder: "Google/Chrome Dev", owner: "Google Chrome Dev"),
        .init(folder: "BraveSoftware/Brave-Browser", owner: "Brave Browser"),
        .init(folder: "Microsoft Edge", owner: "Microsoft Edge"),
        .init(folder: "com.microsoft.edgemac", owner: "Microsoft Edge"),
        .init(folder: "Chromium", owner: "Chromium"),
        .init(folder: "Vivaldi", owner: "Vivaldi"),
        .init(folder: "company.thebrowser.Browser", owner: "Arc"),
        .init(folder: "Arc/User Data", owner: "Arc"),
        .init(folder: "Firefox/Profiles", owner: "Firefox"),
    ]

    private enum Kind: String {
        case web = "Cache", code = "Code Cache", firefox = "cache2"
    }

    private let browser: Browser
    private let profile: String
    private let kind: Kind
    private var path: String { "Library/Caches/\(browser.folder)/\(profile)/\(kind.rawValue)" }

    var detail: String {
        kind == .code
            ? "The browser recompiles cached JavaScript and WebAssembly as sites load."
            : "The browser downloads cached web assets again. Cookies, site data and history stay in place."
    }

    func url(in context: TidyContext) -> URL {
        context.home.appending(path: path, directoryHint: .isDirectory)
    }

    /// Also used for recovery receipts after the directory has moved. Acting additionally checks the exact home.
    static func match(_ path: String) -> Self? {
        let parts = path.split(separator: "/").suffix(2)
        guard let leaf = parts.last, let kind = Kind(rawValue: String(leaf)),
            let name = parts.dropLast().first
        else { return nil }
        let profile = String(name)
        for browser in browsers where browser.firefox == (kind == .firefox) {
            let cache = Self(browser: browser, profile: profile, kind: kind)
            if path.hasSuffix("/" + cache.path), browser.accepts(profile) { return cache }
        }
        return nil
    }

    static func candidates(in context: TidyContext) -> [Self] {
        guard let home = Toolchain.info(context.home) else { return [] }
        var result = [Self]()
        for browser in browsers {
            if Task.isCancelled { break }
            let root = context.home.appending(
                path: "Library/Caches/" + browser.folder, directoryHint: .isDirectory)
            guard let info = Toolchain.info(root), info.st_dev == home.st_dev, AgentRule.isDirectory(info),
                AgentRule.isPlain(info), info.st_uid == geteuid(), !browser.running(context.liveness)
            else { continue }
            let profiles = Toolchain.list(root, untilCancelled: true) { name, _ in browser.accepts(name) }
            for profile in profiles
            where profile.isDirectory && AgentRule.isPlain(profile.info)
                && profile.info.st_uid == geteuid()
            {
                let kinds: [Kind] = browser.firefox ? [.firefox] : [.web, .code]
                for kind in kinds {
                    let cache = Self(browser: browser, profile: profile.name, kind: kind)
                    if Toolchain.isDirectory(cache.url(in: context)) { result.append(cache) }
                }
            }
        }
        return result
    }

    func inspect(in context: TidyContext, rule: BrowserCacheRule, reader: DirectoryReader) throws
        -> TidyFinding
    {
        let target = url(in: context)
        let profileRoot = target.deletingLastPathComponent()
        guard !browser.running(context.liveness), context.liveness.holder(of: profileRoot) == nil,
            !context.policy.fresh().protects(target)
        else { throw Failure("This browser profile is active or protected.") }
        try Toolchain.check(target, context)
        let failure = Failure("The browser cache changed or contains files MUTX couldn’t verify.")
        guard let home = Toolchain.info(context.home), let info = Toolchain.info(target),
            info.st_dev == home.st_dev, AgentRule.isDirectory(info), AgentRule.isPlain(info)
        else { throw failure }
        let fingerprint = try Fingerprint.of(target)
        let deadline = Date().addingTimeInterval(20)
        let cutoff = Toolchain.cutoff(rule, context)
        var evidence = OutputEvidence(device: info.st_dev)
        evidence.record(info)
        var payload = false
        var pending = [("", PathIdentity(info))]
        while let (folder, identity) = pending.popLast() {
            try Task.checkCancellation()
            guard evidence.latest <= cutoff, Date() < deadline else { throw failure }
            let directory = folder.isEmpty ? target.path : target.path + "/" + folder
            let fd = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { throw failure }
            defer { close(fd) }
            var opened = stat()
            guard fstat(fd, &opened) == 0, PathIdentity(opened) == identity else { throw failure }
            let status = try reader.read(fd) { entry in
                guard entry.error == 0, let name = entry.name, !TidyPolicy.keeps(name),
                    !entry.isMountPoint, entry.info.st_dev == info.st_dev, entry.info.st_uid == geteuid(),
                    AgentRule.isPlain(entry.info)
                else { throw failure }
                if entry.type == S_IFDIR {
                    let subfolder = folder.isEmpty ? name : folder + "/" + name
                    guard allows(subfolder) else { throw failure }
                    pending.append((subfolder, PathIdentity(entry.info)))
                } else {
                    switch file(name, in: folder) {
                    case .payload: payload = true
                    case .support: break
                    case nil: throw failure
                    }
                    evidence.bytes += Int64(entry.info.st_blocks) * 512
                }
                evidence.record(entry.info)
                if evidence.count & 1023 == 0 {
                    try Task.checkCancellation()
                    guard evidence.latest <= cutoff, Date() < deadline else { throw failure }
                }
            }
            guard status == 0, PathIdentity.of(directory) == identity else { throw failure }
        }
        guard payload, evidence.bytes > 0, evidence.latest <= cutoff, Date() < deadline else { throw failure }
        try Fingerprint.verify(target, fingerprint)
        return TidyFinding(
            rule: rule.id, path: target.path, title: "\(browser.owner) · \(profile) · \(kind.rawValue)",
            detail: detail, bytes: evidence.bytes, lastActivity: evidence.latest, owner: browser.owner,
            action: TidyAction(.trash, [evidence.digest(nil, scope: path)]), fingerprint: fingerprint)
    }

    private func allows(_ folder: String) -> Bool {
        switch kind {
        case .web: ["Cache_Data", "Cache_Data/index-dir", "No_Vary_Search"].contains(folder)
        case .code: ["js", "wasm", "js/index-dir", "wasm/index-dir"].contains(folder)
        case .firefox: ["entries", "doomed"].contains(folder)
        }
    }

    private enum FileKind { case payload, support }

    /// A named folder or an index alone isn't evidence of cached assets. Unexpected files keep the entire cache.
    private func file(_ name: String, in folder: String) -> FileKind? {
        if kind == .firefox {
            if folder.isEmpty && ["index", "index.log", "index.tmp"].contains(name) { return .support }
            return folder == "entries" && name.wholeMatch(of: #/[0-9A-F]{40}/#) != nil ? .payload : nil
        }
        if folder == "No_Vary_Search" {
            return ["journal.baj", "snapshot.baf"].contains(name) ? .support : nil
        }
        if folder.hasSuffix("/index-dir") { return name == "the-real-index" ? .support : nil }
        guard !folder.isEmpty else { return nil }
        if name == "index" { return .support }
        return name.wholeMatch(of: #/[0-9a-f]{16}_[01s]/#) != nil ? .payload : nil
    }
}
