import Darwin
import Foundation

/// One simulator runtime from `simctl runtime list -j`.
struct SimulatorRuntime: Sendable, Hashable {
    let identifier: String
    /// Such as `com.apple.CoreSimulator.SimRuntime.iOS-27-0`, the key devices are listed under.
    let runtime: String
    let version: String
    let build: String
    let bytes: Int64
    let deletable: Bool
    let lastUsed: Date?

    var platform: String {
        runtime.split(separator: ".").last.map { String($0.split(separator: "-").first ?? $0) } ?? "Simulator"
    }

    static func parse(_ data: Data) throws -> [Self] {
        struct Raw: Decodable {
            let identifier: String
            let runtimeIdentifier: String
            let version: String?
            let build: String?
            let sizeBytes: Int64?
            let deletable: Bool?
            let lastUsedAt: String?
        }
        return try JSONDecoder().decode([String: Raw].self, from: data).values.compactMap { raw -> Self? in
            guard SimulatorDevice.isUDID(raw.identifier) else { return nil }
            // An unreadable date must not look like "never used".
            let used = raw.lastUsedAt.map(SimulatorDevice.date)
            if used == .some(nil) { return nil }
            return Self(
                identifier: raw.identifier, runtime: raw.runtimeIdentifier, version: raw.version ?? "",
                build: raw.build ?? "", bytes: raw.sizeBytes ?? 0, deletable: raw.deletable ?? false,
                lastUsed: used ?? nil)
        }.sorted { $0.identifier < $1.identifier }
    }

    /// Runtime identifiers that have at least one simulator, from `simctl list devices -j`.
    static func used(_ devices: Data) throws -> Set<String> {
        struct List: Decodable { let devices: [String: [SimulatorDeviceStub]] }
        struct SimulatorDeviceStub: Decodable { let udid: String }
        return Set(try JSONDecoder().decode(List.self, from: devices).devices.filter { !$0.value.isEmpty }.keys)
    }
}

/// Downloaded simulator runtimes no simulator uses. macOS keeps them in system storage that only simctl and Xcode
/// remove, so MUTX acts through `simctl runtime delete`.
struct SimulatorRuntimesRule: TidyRule, TidyActionKinds {
    var runtimes: @Sendable () async -> Data? = {
        await SimulatorRuntimesRule.simctl(["runtime", "list", "-j"])
    }
    var devices: @Sendable () async -> Data? = {
        await SimulatorRuntimesRule.simctl(["list", "devices", "-j"])
    }

    let id = "simulator-runtimes"
    let title = "Unused simulator runtimes"
    let summary =
        "Downloaded simulator runtimes that no simulator uses and nothing ran for a month. Xcode downloads one again when you need it."
    let group = TidyGroup.simulators
    let safety = TidySafety.recoverable
    let defaultHours = 720
    let actions: Set<TidyAction.Kind> = [.command]

    static func simctl(_ arguments: [String]) async -> Data? {
        guard FileManager.default.isExecutableFile(atPath: Toolchain.xcrun),
            let result = try? await Command.run(
                Toolchain.xcrun, ["simctl"] + arguments, in: URL(filePath: "/"),
                environment: Toolchain.environment, timeout: 20),
            result.status == 0, !result.truncated
        else { return nil }
        return result.out
    }

    func territory(in context: TidyContext) -> [URL] { [] }

    /// Deletable runtimes that no simulator uses and that last ran before the rule's cutoff.
    private func unused(in context: TidyContext) async throws -> [SimulatorRuntime]? {
        guard let list = await runtimes(), let devices = await devices() else { return nil }
        let used = try SimulatorRuntime.used(devices)
        let cutoff = Toolchain.cutoff(self, context)
        return try SimulatorRuntime.parse(list).filter {
            $0.deletable && !used.contains($0.runtime) && ($0.lastUsed.map { $0 <= cutoff } ?? true)
        }
    }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        try await (unused(in: context) ?? []).map { runtime in
            TidyFinding(
                rule: id, path: nil, title: "\(runtime.platform) \(runtime.version) (\(runtime.build))",
                detail:
                    "No simulator uses this runtime\(runtime.lastUsed.map { " and it last ran \(Toolchain.days(since: $0, context)) days ago" } ?? ""). MUTX removes it with simctl runtime delete; Xcode downloads it again when you need it.",
                bytes: runtime.bytes, lastActivity: runtime.lastUsed, owner: "Simulator",
                action: TidyAction(
                    .command, [Toolchain.xcrun, "simctl", "runtime", "delete", runtime.identifier]),
                fingerprint: runtime.identifier)
        }
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard let runtimes = try await unused(in: context) else {
            throw Failure("Couldn’t list simulator runtimes.")
        }
        guard runtimes.contains(where: { $0.identifier == finding.fingerprint }) else {
            throw Failure("A simulator uses this runtime now, or it ran recently.")
        }
    }
}

extension AgentRule {
    /// Xcode archives: builds someone archived to ship. Their dSYMs symbolicate that build's crash reports.
    static let xcodeArchives = AgentRule(
        id: "xcode-archives", title: "Old Xcode archives",
        summary:
            "Archived builds in Xcode’s Organizer not touched for 90 days. Keep the ones for builds you still ship.",
        group: .simulators, safety: .irreplaceable, hours: 2160, roots: { [archiveFolder($0)] },
        scan: { context in
            children(of: archiveFolder(context)) { !$0.hasPrefix(".") }.flatMap {
                children(of: $0) { $0.hasSuffix(".xcarchive") }
            }
        },
        evidence: { url, context in
            let day = url.deletingLastPathComponent()
            guard url.lastPathComponent.hasSuffix(".xcarchive"), isChild(day, of: archiveFolder(context)),
                let item = info(url), isDirectory(item)
            else { return nil }
            return AgentEvidence(
                owner: "Xcode",
                reason:
                    "An archived build from \(day.lastPathComponent). Its debug symbols are the only way to read crash reports from that build."
            )
        })

    static func archiveFolder(_ context: TidyContext) -> URL {
        context.home.appending(path: "Library/Developer/Xcode/Archives")
    }

    /// Finder's local device backups. Often the only copy of a phone's data, so only ever suggested.
    static let deviceBackups = AgentRule(
        id: "ios-backups", title: "Old device backups",
        summary: "Local iPhone and iPad backups not updated for 90 days. Finder can also list and delete them.",
        group: .system, safety: .irreplaceable, hours: 2160, roots: { [backupFolder($0)] },
        scan: { context in children(of: backupFolder(context)) { !$0.hasPrefix(".") } },
        evidence: { url, context in
            guard isChild(url, of: backupFolder(context)), let item = info(url), isDirectory(item),
                ["Info.plist", "Manifest.plist"].contains(where: { info(url.appending(path: $0)) != nil })
            else { return nil }
            let device = backupDevice(url).map { "A backup of \($0)." } ?? "A device backup."
            return AgentEvidence(
                owner: "Finder",
                reason: device
                    + " It may be the only copy of that device’s data. Finder’s Manage Backups lists it too.")
        })

    static func backupFolder(_ context: TidyContext) -> URL {
        context.home.appending(path: "Library/Application Support/MobileSync/Backup")
    }

    /// The device name the backup's Info.plist records, if it's small enough to read.
    static func backupDevice(_ backup: URL) -> String? {
        let file = backup.appending(path: "Info.plist")
        guard let item = info(file), isFile(item), item.st_size < 1 << 20,
            let data = try? Data(contentsOf: file),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return plist["Device Name"] as? String
    }
}

/// Xcode copies other than the selected one, older than another Xcode present. Never one from the App Store,
/// which belongs to root.
struct OldXcodeAppsRule: TidyRule {
    var folders: @Sendable (TidyContext) -> [URL] = {
        [URL(filePath: "/Applications"), $0.home.appending(path: "Applications")]
    }
    /// The active developer folder, as `xcode-select -p` prints it.
    var selected: @Sendable () async -> String? = {
        guard
            let result = try? await Command.run(
                "/usr/bin/xcode-select", ["-p"], in: URL(filePath: "/"), environment: Toolchain.environment,
                timeout: 5),
            result.status == 0
        else { return nil }
        return String(decoding: result.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var programs: @Sendable () -> [String]? = AgentPrograms.running

    let id = "old-xcode-apps"
    let title = "Old Xcode copies"
    let summary =
        "Copies of Xcode older than another one installed, not selected with xcode-select and unused for a month."
    let group = TidyGroup.simulators
    let safety = TidySafety.recoverable
    let defaultHours = 720

    /// An Xcode app and its version, such as `26.1 17B55`.
    struct App: Sendable {
        let url: URL
        let version: String
    }

    func apps(_ context: TidyContext) -> [App] {
        folders(context).flatMap { folder in
            Toolchain.list(folder) { name, type in
                type == DT_DIR && name.hasPrefix("Xcode") && name.hasSuffix(".app")
            }
        }.compactMap { entry -> App? in
            guard entry.isDirectory, let version = Self.version(entry.url) else { return nil }
            return App(url: entry.url, version: version)
        }
    }

    static func version(_ app: URL) -> String? {
        let file = app.appending(path: "Contents/version.plist")
        guard let info = Toolchain.info(file), info.st_mode & S_IFMT == S_IFREG, info.st_size < 65_536,
            let data = try? Data(contentsOf: file),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let short = plist["CFBundleShortVersionString"] as? String
        else { return nil }
        return [short, plist["ProductBuildVersion"] as? String].compactMap { $0 }.joined(separator: " ")
    }

    func territory(in context: TidyContext) -> [URL] { apps(context).map(\.url) }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        var findings = [TidyFinding]()
        for app in try await older(context) {
            try Task.checkCancellation()
            if let finding = try? evaluate(app, context: context) { findings.append(finding) }
        }
        return findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let url = finding.url,
            let app = try await older(context).first(where: { $0.url.path == url.path })
        else { throw Failure("It’s now the selected or newest Xcode.") }
        try Toolchain.confirm(try evaluate(app, context: context), matches: finding)
    }

    /// Every Xcode except the newest and the selected one. None when the selection or running programs are unknown.
    func older(_ context: TidyContext) async throws -> [App] {
        let apps = apps(context)
        guard apps.count > 1, let developer = await selected(), developer.hasPrefix("/") else { return [] }
        guard let running = programs() else { throw Failure("MUTX couldn’t read every running program.") }
        let newest = apps.map(\.version).max { Toolchain.newer($1, $0) }
        return apps.filter { app in
            app.version != newest && !(developer + "/").hasPrefix(app.url.path + "/")
                && !running.contains { $0.hasPrefix(app.url.path + "/") }
        }
    }

    func evaluate(_ app: App, context: TidyContext) throws -> TidyFinding {
        try Toolchain.check(app.url, context)
        let fingerprint = try Fingerprint.of(app.url)
        // Xcode holds hundreds of thousands of files, so it gets longer than other folders.
        let stats = TreeStats.measure(app.url, deadline: Date().addingTimeInterval(120))
        guard stats.complete, let newest = stats.newest else {
            throw Failure("MUTX couldn’t read everything inside it.")
        }
        guard newest <= Toolchain.cutoff(self, context) else {
            throw Failure("Something inside it changed in the last \(context.hours(for: self)) hours.")
        }
        return TidyFinding(
            rule: id, path: app.url.path, title: "Xcode \(app.version)",
            detail:
                "A newer Xcode is installed and this one isn’t selected with xcode-select. Apple’s developer downloads have it again.",
            bytes: stats.bytes, lastActivity: newest, owner: "Xcode", action: .trash, fingerprint: fingerprint)
    }
}

extension IdleCacheRule {
    /// Simulator, preview, test and module caches that Xcode and its simulators recreate.
    static let xcodeCaches = IdleCacheRule(
        id: "xcode-caches", title: "Xcode and simulator caches",
        summary:
            "Simulator caches, test device clones, preview simulators and module caches that nothing used for a week while Xcode was closed.",
        safety: .regenerable, defaultHours: 168,
        areas: [
            CacheArea(
                path: "Library/Developer/CoreSimulator/Caches", owner: "Simulator",
                apps: ["Simulator", "launchd_sim"],
                detail: "Simulator caches such as dyld shared caches. Simulators rebuild them on the next boot."
            ),
            CacheArea(
                path: "Library/Developer/CoreSimulator/Temp", owner: "Simulator",
                apps: ["Simulator", "launchd_sim"],
                detail: "Simulator scratch files. Simulators make new ones."),
            CacheArea(
                path: "Library/Developer/XCTestDevices", owner: "Xcode",
                apps: XcodeDerivedDataRule.builders.union(["Xcode", "launchd_sim"]),
                detail: "Simulator clones xcodebuild made for parallel tests. It makes new ones."),
            CacheArea(
                path: "Library/Developer/Xcode/UserData/Previews", owner: "Xcode",
                apps: ["Xcode", "launchd_sim"],
                detail: "SwiftUI preview simulators and builds. Xcode makes them again."),
            CacheArea(
                path: "Library/Developer/Xcode/DocumentationCache", owner: "Xcode", apps: ["Xcode"],
                detail: "Xcode’s documentation cache. Xcode rebuilds it."),
            CacheArea(
                path: "Library/Developer/Xcode/DerivedData/ModuleCache.noindex", owner: "Xcode",
                apps: XcodeDerivedDataRule.builders.union(["Xcode"]),
                detail: "Clang and Swift modules shared by builds. The next build recreates them."),
            CacheArea(
                path: "Library/Caches/com.apple.dt.Xcode", owner: "Xcode", apps: ["Xcode"],
                detail: "Xcode’s own cache. Xcode rebuilds it."),
        ])
}
