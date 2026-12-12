import Darwin
import Foundation

/// Formula versions a newer installed version replaced: the kegs `brew cleanup` removes. Homebrew points
/// `opt/<formula>` at the version in use, so the rule needs that to be the newest one present.
struct HomebrewOldVersionsRule: TidyRule {
    var prefixes = [URL(filePath: "/opt/homebrew"), URL(filePath: "/usr/local")]

    let id = "homebrew-old-versions"
    let title = "Old Homebrew versions"
    let summary =
        "Formula versions a newer installed version replaced, as brew cleanup would remove. Never the version in use, a linked or pinned one."
    let group = TidyGroup.caches
    let safety = TidySafety.recoverable
    let defaultHours = 168

    func cellars() -> [URL] {
        prefixes.map { $0.appending(path: "Cellar", directoryHint: .isDirectory) }.filter(Toolchain.isDirectory)
    }

    func territory(in context: TidyContext) -> [URL] { cellars() }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        guard !context.liveness.running(["brew", "ruby"]) else { return [] }
        var findings = [TidyFinding]()
        for cellar in cellars() {
            for formula in Toolchain.list(cellar) where formula.isDirectory && !formula.name.hasPrefix(".") {
                for keg in old(formula.url) {
                    try Task.checkCancellation()
                    if let finding = try? evaluate(keg, context: context) { findings.append(finding) }
                }
            }
        }
        return findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let url = finding.url else {
            throw Failure("This finding belongs to another rule.")
        }
        guard !context.liveness.running(["brew", "ruby"]) else { throw Failure("Homebrew is running.") }
        try Toolchain.confirm(try evaluate(url, context: context), matches: finding)
    }

    /// The version a link in the prefix points to, when it points into this formula's Cellar folder.
    static func version(linked link: URL, formula: URL) -> String? {
        guard let info = Toolchain.info(link), info.st_mode & S_IFMT == S_IFLNK,
            let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)
        else { return nil }
        let parts = target.split(separator: "/")
        guard parts.count >= 3, parts[parts.count - 2] == formula.lastPathComponent,
            parts[parts.count - 3] == "Cellar"
        else { return nil }
        return String(parts[parts.count - 1])
    }

    /// Versions of `formula` that are safe to drop, or none when MUTX can't tell which one Homebrew uses.
    func old(_ formula: URL) -> [URL] {
        let name = formula.lastPathComponent
        let prefix = formula.deletingLastPathComponent().deletingLastPathComponent()
        let versions = Toolchain.list(formula).filter { $0.isDirectory && !$0.name.hasPrefix(".") }
        guard versions.count > 1, !versions.contains(where: { $0.name.hasPrefix("HEAD") }),
            Toolchain.info(prefix.appending(path: "var/homebrew/pinned/\(name)")) == nil,
            let current = Self.version(linked: prefix.appending(path: "opt/\(name)"), formula: formula),
            let newest = versions.map(\.name).max(by: { Toolchain.newer($1, $0) }), current == newest
        else { return [] }
        let linked = Self.version(
            linked: prefix.appending(path: "var/homebrew/linked/\(name)"), formula: formula)
        // Homebrew leaves `.keepme` in a keg something else refers to by its versioned path.
        return versions.filter {
            $0.name != current && $0.name != linked && Toolchain.info($0.url.appending(path: ".keepme")) == nil
        }.map(\.url)
    }

    func evaluate(_ url: URL, context: TidyContext) throws -> TidyFinding {
        let formula = url.deletingLastPathComponent()
        guard cellars().contains(where: { $0.path == formula.deletingLastPathComponent().path }),
            old(formula).contains(where: { $0.path == url.path })
        else { throw Failure("Homebrew uses this version, or it’s linked or pinned.") }
        let name = formula.lastPathComponent
        let current =
            Self.version(
                linked: formula.deletingLastPathComponent().deletingLastPathComponent().appending(
                    path: "opt/\(name)"), formula: formula) ?? "a newer version"
        return try Toolchain.idleFolder(
            url, rule: self, context: context, title: "\(name) \(url.lastPathComponent)",
            detail:
                "Homebrew uses \(name) \(current) now, and brew cleanup would remove this version. Reinstalling an old version later may not be possible.",
            owner: "Homebrew")
    }
}
