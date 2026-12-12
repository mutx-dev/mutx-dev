import Darwin
import Foundation

struct XcodeDerivedDataRule: TidyRule {
    let id = "xcode-derived-data"
    let title = "Xcode DerivedData"
    let summary = "Per-project build products in Xcode’s DerivedData that no build touched for two weeks."
    let group = TidyGroup.caches
    let safety = TidySafety.regenerable
    let defaultHours = 336

    func root(_ context: TidyContext) -> URL {
        context.home.appending(path: "Library/Developer/Xcode/DerivedData", directoryHint: .isDirectory)
    }

    func territory(in context: TidyContext) -> [URL] { [root(context)] }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        // A running xcodebuild may write to any project's folder before it opens files there.
        guard !context.liveness.running(["xcodebuild"]) else { return [] }
        var findings = [TidyFinding]()
        for entry in Toolchain.list(root(context)) where entry.isDirectory {
            try Task.checkCancellation()
            if let finding = try? evaluate(entry.url, context: context) { findings.append(finding) }
        }
        return findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let url = finding.url else {
            throw Failure("This finding belongs to another rule.")
        }
        guard !context.liveness.running(["xcodebuild"]) else { throw Failure("xcodebuild is running.") }
        try Toolchain.confirm(try evaluate(url, context: context), matches: finding)
    }

    func evaluate(_ url: URL, context: TidyContext) throws -> TidyFinding {
        let name = url.lastPathComponent
        guard url.deletingLastPathComponent().path == root(context).path,
            let match = name.wholeMatch(of: /(.+)-[a-z]{28}/)
        else { throw Failure("It isn’t a project folder in DerivedData.") }
        return try Toolchain.idleFolder(
            url, rule: self, context: context, title: "DerivedData for \(match.1)",
            detail:
                "Xcode rebuilds it on the next build. Nothing inside changed for \(context.hours(for: self) / 24) days.",
            owner: "Xcode")
    }
}

struct XcodeDeviceSupportRule: TidyRule {
    let id = "xcode-device-support"
    let title = "Old device support files"
    let summary = "Symbols Xcode copied from older OS versions, keeping the two most recent per platform."
    let group = TidyGroup.simulators
    let safety = TidySafety.recoverable
    let defaultHours = 720
    static let keep = 2

    func platforms(_ context: TidyContext) -> [URL] {
        Toolchain.list(context.home.appending(path: "Library/Developer/Xcode", directoryHint: .isDirectory))
            .filter { $0.isDirectory && $0.name.hasSuffix("DeviceSupport") }.map(\.url)
    }

    func territory(in context: TidyContext) -> [URL] { platforms(context) }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        var findings = [TidyFinding]()
        for platform in platforms(context) {
            for url in older(in: platform) {
                try Task.checkCancellation()
                if let finding = try? evaluate(url, context: context) { findings.append(finding) }
            }
        }
        return findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let url = finding.url else {
            throw Failure("This finding belongs to another rule.")
        }
        let platform = url.deletingLastPathComponent()
        guard platforms(context).contains(where: { $0.path == platform.path }),
            older(in: platform).contains(where: { $0.path == url.path })
        else { throw Failure("It’s now one of the two most recent versions.") }
        try Toolchain.confirm(try evaluate(url, context: context), matches: finding)
    }

    /// Every version folder except the two most recently written. Nothing when any of them can't be fully read.
    func older(in platform: URL) -> [URL] {
        var ranked = [(url: URL, newest: Date)]()
        for entry in Toolchain.list(platform) where entry.isDirectory {
            let stats = TreeStats.measure(entry.url, deadline: Date().addingTimeInterval(20))
            guard stats.complete, let newest = stats.newest else { return [] }
            ranked.append((entry.url, newest))
        }
        ranked.sort { $0.newest == $1.newest ? $0.url.path > $1.url.path : $0.newest > $1.newest }
        return ranked.dropFirst(Self.keep).map(\.url)
    }

    func evaluate(_ url: URL, context: TidyContext) throws -> TidyFinding {
        let platform = url.deletingLastPathComponent().lastPathComponent
        return try Toolchain.idleFolder(
            url, rule: self, context: context, title: "\(platform) \(url.lastPathComponent)",
            detail: "Two newer versions remain. Xcode copies it again if a device with this version connects.",
            owner: "Xcode")
    }
}
