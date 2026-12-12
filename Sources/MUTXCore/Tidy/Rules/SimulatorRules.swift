import Foundation

/// One device from `simctl list devices -j`.
struct SimulatorDevice: Sendable, Hashable {
    let udid: String
    let name: String
    let runtime: String
    let state: String
    let available: Bool
    /// The later of `lastBootedAt` and `lastUsedAt`. Nil when the device never booted.
    let lastUsed: Date?

    static func isUDID(_ text: String) -> Bool {
        text.wholeMatch(of: /[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}/) != nil
    }

    static func date(_ text: String) -> Date? {
        (try? Date(text, strategy: .iso8601))
            ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }

    /// Devices with a well-formed UDID and an explicit availability, sorted by UDID.
    static func parse(_ data: Data) throws -> [Self] {
        struct Raw: Decodable {
            let udid: String
            let name: String
            let state: String
            let isAvailable: Bool?
            let lastBootedAt: String?
            let lastUsedAt: String?
        }
        struct List: Decodable { let devices: [String: [Raw]] }
        let list = try JSONDecoder().decode(List.self, from: data)
        return list.devices.flatMap { runtime, devices in
            devices.compactMap { raw -> Self? in
                guard isUDID(raw.udid), let available = raw.isAvailable else { return nil }
                // A date that is present but unreadable must not look like "never booted".
                let texts = [raw.lastBootedAt, raw.lastUsedAt].compactMap { $0 }
                let dates = texts.compactMap(date)
                guard dates.count == texts.count else { return nil }
                return Self(
                    udid: raw.udid, name: raw.name, runtime: runtime, state: raw.state, available: available,
                    lastUsed: dates.max())
            }
        }.sorted { $0.udid < $1.udid }
    }
}

/// Shut-down simulators. Unavailable ones (their runtime is gone) are regenerable; unused ones are a review.
struct SimulatorRule: TidyRule, TidyActionKinds {
    let actions: Set<TidyAction.Kind> = [.command]
    let unavailable: Bool
    var list: @Sendable (URL) async throws -> Data? = { try await SimulatorRule.simctl(home: $0) }

    var id: String { unavailable ? "unavailable-simulators" : "simulators" }
    var title: String { unavailable ? "Unavailable simulators" : "Unused simulators" }
    var summary: String {
        unavailable
            ? "Shut-down simulators whose runtime is no longer installed, so they can’t boot."
            : "Shut-down simulators not booted for a month, including ones never booted."
    }
    let group = TidyGroup.simulators
    var safety: TidySafety { unavailable ? .regenerable : .recoverable }
    var defaultHours: Int { unavailable ? 24 : 720 }

    static func devices(_ home: URL) -> URL {
        home.appending(path: "Library/Developer/CoreSimulator/Devices", directoryHint: .isDirectory)
    }

    /// Read-only. Nil when Xcode's simulator tools aren't installed, so no findings rather than an error.
    static func simctl(home: URL) async throws -> Data? {
        guard FileManager.default.isExecutableFile(atPath: Toolchain.xcrun),
            Toolchain.isDirectory(devices(home))
        else { return nil }
        let result = try await Command.run(
            Toolchain.xcrun, ["simctl", "list", "devices", "-j"], in: URL(filePath: "/"),
            environment: Toolchain.environment, timeout: 20)
        guard result.status == 0, !result.truncated else { return nil }
        return result.out
    }

    func qualifies(_ device: SimulatorDevice, cutoff: Date) -> Bool {
        device.state == "Shutdown" && device.available != unavailable
            && (unavailable || device.lastUsed.map { $0 <= cutoff } ?? true)
    }

    func territory(in context: TidyContext) -> [URL] { [Self.devices(context.home)] }

    func findings(in context: TidyContext) async throws -> [TidyFinding] {
        guard let data = try await list(context.home) else { return [] }
        let cutoff = Toolchain.cutoff(self, context)
        var findings = [TidyFinding]()
        for device in try SimulatorDevice.parse(data) where qualifies(device, cutoff: cutoff) {
            try Task.checkCancellation()
            if let finding = try? evaluate(device, context: context) { findings.append(finding) }
        }
        return findings
    }

    func revalidate(_ finding: TidyFinding, in context: TidyContext) async throws {
        guard finding.rule == id, let udid = finding.action.arguments.last,
            let data = try await list(context.home),
            let device = try SimulatorDevice.parse(data).first(where: { $0.udid == udid }),
            qualifies(device, cutoff: Toolchain.cutoff(self, context))
        else { throw Failure("The simulator is gone, booted or used recently.") }
        try Toolchain.confirm(try evaluate(device, context: context), matches: finding)
    }

    func evaluate(_ device: SimulatorDevice, context: TidyContext) throws -> TidyFinding {
        let used =
            device.lastUsed.map { "Last used \(Toolchain.days(since: $0, context)) days ago." }
            ?? "Never booted."
        return try Toolchain.idleFolder(
            Self.devices(context.home).appending(path: device.udid, directoryHint: .isDirectory), rule: self,
            context: context, title: "\(device.name) (\(device.runtime.split(separator: ".").last ?? ""))",
            detail: unavailable
                ? "Its runtime is no longer installed, so it can’t boot. simctl deletes it with its apps and data, which bypasses the Trash and can’t be undone."
                : "\(used) simctl deletes it with its apps and data, which bypasses the Trash and can’t be undone. Xcode can create an empty one again.",
            owner: "Simulator",
            action: TidyAction(.command, [Toolchain.xcrun, "simctl", "delete", device.udid]))
    }
}
