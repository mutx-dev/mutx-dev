import Foundation

extension DeveloperSweep {
    package static func cacheRecovery(_ path: String) -> String? {
        IdleCacheRule.developer.areas.first { path.hasSuffix("/" + $0.path) }?.detail
            ?? BrowserCache.match(path)?.detail
    }
}

extension IdleCacheRule {
    /// Only tool-owned caches. Keep configuration, working copies, databases, offline installs and profiles.
    static let developer = IdleCacheRule(
        id: "developer-caches", title: "Developer caches",
        summary: "Rebuildable downloads and compiler caches of idle tools.",
        safety: .recoverable, defaultHours: 24,
        areas: [
            CacheArea(
                path: ".npm/_cacache", owner: "npm", apps: ["npm", "npx", "node"],
                detail: "npm downloads these package blobs on demand. Offline installs may need a connection."),
            CacheArea(
                path: "Library/Caches/pip/http-v2", owner: "pip", apps: ["pip", "pip3"],
                detail: "pip can fetch these HTTP responses again when installing packages."),
            CacheArea(
                path: ".cache/pip/http-v2", owner: "pip", apps: ["pip", "pip3"],
                detail: "pip repopulates its HTTP cache on the next download."),
            CacheArea(
                path: "Library/Caches/Yarn/v6", owner: "Yarn", apps: ["yarn", "node"],
                detail: "Yarn Classic downloads these packages again during installation."),
            CacheArea(
                path: "Library/Caches/go-build", owner: "Go", apps: ["go", "compile", "gopls"],
                detail: "The Go compiler recreates these build results."),
            CacheArea(
                path: ".cache/go-build", owner: "Go", apps: ["go", "compile", "gopls"],
                detail: "Go rebuilds cached objects next time it compiles."),
            CacheArea(
                path: "Library/Caches/org.swift.swiftpm/manifests", owner: "SwiftPM",
                apps: ["swift-build", "swift-package", "swift-test", "xcodebuild", "Xcode"],
                detail: "SwiftPM reads the package manifests again on the next build."),
            CacheArea(
                path: "Library/Caches/clang/ModuleCache", owner: "Clang",
                apps: ["clang", "clangd", "Xcode", "xcodebuild"],
                detail: "Clang recompiles the modules it needs."),
            CacheArea(
                path: "Library/Caches/ccache", owner: "ccache", apps: ["ccache", "clang", "make"],
                detail: "Compilers write fresh objects as projects rebuild."),
            CacheArea(
                path: "Library/Caches/Mozilla/Firefox/updates", owner: "Firefox", apps: ["firefox", "Firefox"],
                detail: "Firefox can fetch pending updates again."),
            CacheArea(
                path: ".cache/ruff", owner: "Ruff", apps: ["ruff"],
                detail: "Ruff rebuilds lint results when it checks a project."),
            CacheArea(
                path: ".cache/zig", owner: "Zig", apps: ["zig", "zls"],
                detail: "Zig recompiles cached dependencies and outputs on the next build."),
            CacheArea(
                path: "Library/Caches/sccache", owner: "sccache", apps: ["sccache", "cargo", "rustc"],
                detail: "The next build recompiles missing objects."),
            CacheArea(
                path: "Library/Caches/com.apple.dt.Xcode/Downloads", owner: "Xcode",
                apps: ["Xcode", "xcodebuild", "softwareupdated"], detail: "Xcode can download components again."
            ),
            CacheArea(
                path: "Library/Caches/JetBrains/RemoteDev/dist", owner: "JetBrains Remote Development",
                apps: AgentRule.jetBrainsIDEs, detail: "The IDE can download remote development runtimes again."
            ),
        ])

}

/// Browser cache data always requires selection, including on machines with automatic cleanup enabled.
struct BrowserCacheRule: TidyRule {
    let id = "browser-caches"
    let title = "Browser caches"
    let summary =
        "Idle page assets and compiled scripts from closed browsers. Browsing history and logins stay put."
    let group: TidyGroup = .caches
    let safety: TidySafety = .recoverable
    let defaultHours = 24

    func territory(in context: TidyContext) -> [URL] {
        BrowserCache.candidates(in: context).map { $0.url(in: context) }
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        guard context.policy.mode(for: self) != .off, context.liveness.summary.complete,
            context.liveness.summary.bollardProblem == nil
        else { return [] }
        var result = [TidyFinding]()
        let reader = DirectoryReader()
        for cache in BrowserCache.candidates(in: context) {
            try Task.checkCancellation()
            if let item = try? cache.inspect(in: context, rule: self, reader: reader) { result.append(item) }
        }
        try Task.checkCancellation()
        return result
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let path = finding.path, context.policy.mode(for: self) != .off,
            context.liveness.summary.complete, context.liveness.summary.bollardProblem == nil
        else { throw Failure("MUTX couldn’t verify this cache.") }
        guard let cache = BrowserCache.match(path), cache.url(in: context).path == path else {
            throw Failure("This folder is outside the browser cache locations.")
        }
        let fresh = try cache.inspect(in: context, rule: self, reader: DirectoryReader())
        try Toolchain.confirm(fresh, matches: finding)
    }
}
