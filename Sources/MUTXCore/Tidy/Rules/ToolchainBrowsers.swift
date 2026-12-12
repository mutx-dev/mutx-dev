import Darwin
import Foundation

/// Installed copies of an npm package, for censuses of what they still need.
/// The census follows links (pnpm links packages): reading more installs only keeps more.
enum NodeInstalls {
    static func children(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }

    /// Global package folders: Homebrew's and /usr/local's npm, bun, pnpm, nvm and Volta.
    static func globals(home: URL) -> [URL] {
        let versioned = [
            ("Library/pnpm/global", "node_modules"), (".local/share/pnpm/global", "node_modules"),
            (".nvm/versions/node", "lib/node_modules"), (".volta/tools/image/node", "lib/node_modules"),
            (".volta/tools/image/packages", "lib/node_modules"),
        ]
        return ["/opt/homebrew/lib/node_modules", "/usr/local/lib/node_modules"].map { URL(filePath: $0) }
            + [home.appending(path: ".bun/install/global/node_modules")]
            + versioned.flatMap { parent, inner in
                children(home.appending(path: parent)).map { home.appending(path: "\(parent)/\($0)/\(inner)") }
            }
    }

    static func find(_ package: String, roots: [URL], context: TidyContext) async throws -> [URL] {
        let npx = context.home.appending(path: ".npm/_npx", directoryHint: .isDirectory)
        let modules =
            try await DependencyScan.discover(roots, context: context).folders.filter {
                $0.lastPathComponent == "node_modules"
            }
            + children(npx).map { npx.appending(path: "\($0)/node_modules", directoryHint: .isDirectory) }
            + globals(home: context.home)
        var installs = [URL]()
        for folder in modules {
            installs.append(folder.appending(path: package))
            for child in children(folder) {
                let packages =
                    child.hasPrefix("@")
                    ? children(folder.appending(path: child)).map { "\(child)/\($0)" } : [child]
                installs += packages.map { folder.appending(path: "\($0)/node_modules/\(package)") }
            }
            let pnpm = folder.appending(path: ".pnpm")
            for entry in children(pnpm) where entry.hasPrefix(package + "@") {
                installs.append(pnpm.appending(path: "\(entry)/node_modules/\(package)"))
            }
        }
        return installs.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// The file's contents, or a `Failure` so an unreadable install never looks like one that needs nothing.
    static func read(_ url: URL) throws -> Data {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= 1024 * 1024 else {
            throw Failure("MUTX couldn’t read \(url.path), so it can’t tell which browsers are still needed.")
        }
        return data
    }

    /// Keep every referenced `browser/version` and the newest version of each browser.
    static func unused(_ versions: [(browser: String, version: String, url: URL)], referenced: Set<String>)
        -> [URL]
    {
        let newest = Dictionary(grouping: versions, by: \.browser).compactMapValues { group in
            group.map(\.version).max { Toolchain.newer($1, $0) }
        }
        return versions.filter {
            newest[$0.browser] != $0.version && !referenced.contains("\($0.browser)/\($0.version)")
        }
        .map(\.url)
    }
}

struct PlaywrightBrowsersRule: TidyRule {
    var roots: @Sendable (TidyContext) -> [URL] = { DependencyScan.defaultRoots($0) }
    static let census = SurveyMemo<Set<String>>()

    let id = "playwright-browsers"
    let title = "Unused Playwright browsers"
    let summary = "Browser revisions no installed Playwright needs, always keeping the newest of each browser."
    let group = TidyGroup.caches
    let safety = TidySafety.recoverable
    let defaultHours = 336

    func cache(_ context: TidyContext) -> URL {
        context.home.appending(path: "Library/Caches/ms-playwright", directoryHint: .isDirectory)
    }

    func territory(in context: TidyContext) -> [URL] { [cache(context)] }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        var findings = [TidyFinding]()
        for url in try await unused(context) {
            try Task.checkCancellation()
            if let finding = try? evaluate(url, context: context) { findings.append(finding) }
        }
        return findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let url = finding.url,
            try await unused(context).contains(where: { $0.path == url.path })
        else { throw Failure("A Playwright install needs it now, or it’s the newest revision.") }
        try Toolchain.confirm(try evaluate(url, context: context), matches: finding)
    }

    func unused(_ context: TidyContext) async throws -> [URL] {
        let versions = Toolchain.list(cache(context)).compactMap { entry -> (String, String, URL)? in
            guard entry.isDirectory, let match = entry.name.wholeMatch(of: /([a-z_]+)-([0-9]+)/) else {
                return nil
            }
            return (String(match.1), String(match.2), entry.url)
        }
        guard !versions.isEmpty else { return [] }
        let referenced = try await Self.census.value(Toolchain.key(roots(context), context)) {
            try await referenced(context)
        }
        return NodeInstalls.unused(versions, referenced: referenced)
    }

    /// `browser/revision` pairs (`chromium_headless_shell/1248`, named as cache folders) any installed playwright-core lists.
    func referenced(_ context: TidyContext) async throws -> Set<String> {
        var installs = try await NodeInstalls.find("playwright-core", roots: roots(context), context: context)
        // Each Playwright that installs browsers leaves a link file naming its package folder.
        for link in Toolchain.list(cache(context).appending(path: ".links")) where link.isFile {
            let text = String(decoding: try NodeInstalls.read(link.url), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("/"), !text.contains("\0"), FileManager.default.fileExists(atPath: text) {
                installs.append(URL(filePath: text, directoryHint: .isDirectory))
            }
        }
        struct Manifest: Decodable {
            struct Browser: Decodable {
                let name: String
                let revision: String
                let revisionOverrides: [String: String]?
            }
            let browsers: [Browser]
        }
        var names = Set<String>()
        for install in installs {
            let file = install.appending(path: "browsers.json")
            guard let manifest = try? JSONDecoder().decode(Manifest.self, from: try NodeInstalls.read(file))
            else {
                throw Failure(
                    "MUTX couldn’t read \(file.path), so it can’t tell which browsers are still needed.")
            }
            for browser in manifest.browsers {
                let folder = browser.name.replacingOccurrences(of: "-", with: "_")
                for revision in [browser.revision] + (browser.revisionOverrides ?? [:]).values {
                    names.insert("\(folder)/\(revision)")
                }
            }
        }
        return names
    }

    func evaluate(_ url: URL, context: TidyContext) throws -> TidyFinding {
        guard url.deletingLastPathComponent().path == cache(context).path else {
            throw Failure("It isn’t in Playwright’s browser cache.")
        }
        return try Toolchain.idleFolder(
            url, rule: self, context: context, title: "Playwright \(url.lastPathComponent)",
            detail:
                "No installed Playwright lists this revision and a newer one is present. npx playwright install downloads it again.",
            owner: "Playwright")
    }
}

struct PuppeteerBrowsersRule: TidyRule {
    var roots: @Sendable (TidyContext) -> [URL] = { DependencyScan.defaultRoots($0) }
    static let census = SurveyMemo<Set<String>>()

    let id = "puppeteer-browsers"
    let title = "Unused Puppeteer browsers"
    let summary = "Browser builds no installed Puppeteer pins, always keeping the newest of each browser."
    let group = TidyGroup.caches
    let safety = TidySafety.recoverable
    let defaultHours = 336

    func cache(_ context: TidyContext) -> URL {
        context.home.appending(path: ".cache/puppeteer", directoryHint: .isDirectory)
    }

    func territory(in context: TidyContext) -> [URL] { [cache(context)] }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        var findings = [TidyFinding]()
        for url in try await unused(context) {
            try Task.checkCancellation()
            if let finding = try? evaluate(url, context: context) { findings.append(finding) }
        }
        return findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let url = finding.url,
            try await unused(context).contains(where: { $0.path == url.path })
        else { throw Failure("A Puppeteer install needs it now, or it’s the newest build.") }
        try Toolchain.confirm(try evaluate(url, context: context), matches: finding)
    }

    /// Cache layout: `<browser>/<platform>-<buildId>`.
    func unused(_ context: TidyContext) async throws -> [URL] {
        var versions = [(browser: String, version: String, url: URL)]()
        for browser in Toolchain.list(cache(context)) where browser.isDirectory {
            for entry in Toolchain.list(browser.url) where entry.isDirectory {
                guard let dash = entry.name.firstIndex(of: "-") else { continue }
                versions.append((browser.name, String(entry.name[entry.name.index(after: dash)...]), entry.url))
            }
        }
        guard !versions.isEmpty else { return [] }
        let referenced = try await Self.census.value(Toolchain.key(roots(context), context)) {
            try await referenced(context)
        }
        return NodeInstalls.unused(versions, referenced: referenced)
    }

    /// `browser/buildId` pairs from every installed puppeteer-core's PUPPETEER_REVISIONS.
    func referenced(_ context: TidyContext) async throws -> Set<String> {
        var pins = Set<String>()
        for install in try await NodeInstalls.find("puppeteer-core", roots: roots(context), context: context) {
            let file = install.appending(path: "lib/cjs/puppeteer/revisions.js")
            let text = String(decoding: try NodeInstalls.read(file), as: UTF8.self)
            guard let start = text.range(of: "PUPPETEER_REVISIONS"),
                let end = text[start.upperBound...].firstIndex(of: "}")
            else { throw Failure("MUTX couldn’t read the pinned browsers in \(file.path).") }
            let found = text[start.upperBound..<end].matches(of: /['"]?([a-z-]+)['"]?\s*:\s*['"]([^'"\s]+)['"]/)
            guard !found.isEmpty else {
                throw Failure("MUTX couldn’t read the pinned browsers in \(file.path).")
            }
            for match in found { pins.insert("\(match.1)/\(match.2)") }
        }
        return pins
    }

    func evaluate(_ url: URL, context: TidyContext) throws -> TidyFinding {
        let browser = url.deletingLastPathComponent()
        guard browser.deletingLastPathComponent().path == cache(context).path else {
            throw Failure("It isn’t in Puppeteer’s browser cache.")
        }
        return try Toolchain.idleFolder(
            url, rule: self, context: context,
            title: "Puppeteer \(browser.lastPathComponent) \(url.lastPathComponent)",
            detail:
                "No installed Puppeteer pins this build and a newer one is present. npx puppeteer browsers install downloads it again.",
            owner: "Puppeteer")
    }
}
