import Foundation
import ServiceManagement

/// The hourly LaunchAgent that runs `MUTX --tidy --trigger scheduled`, even when the app is closed.
/// Its plist ships in `Contents/Library/LaunchAgents`; macOS asks the user to allow it in Login Items.
enum TidySchedule {
    static let plistName = "dev.mutx.desktop.tidy.plist"
    static let label = "dev.mutx.desktop.tidy"

    static var service: SMAppService { .agent(plistName: plistName) }
    static var status: SMAppService.Status { service.status }

    static func register() throws { try service.register() }
    static func unregister() async throws { try await service.unregister() }

    static func describe(_ status: SMAppService.Status) -> String {
        switch status {
        case .enabled: "on"
        case .requiresApproval: "waiting for approval in Login Items"
        case .notRegistered: "off"
        case .notFound: "not installed"
        @unknown default: "unknown"
        }
    }

    /// The agent's launchd properties. Background priority and no KeepAlive: a run that finds nothing simply exits.
    static func plist(label: String = label) -> [String: Any] {
        [
            "Label": label,
            "BundleProgram": "Contents/MacOS/MUTX",
            "ProgramArguments": ["MUTX", "--tidy", "--trigger", "scheduled"],
            "StartInterval": 3600,
            "RunAtLoad": false,
            "ProcessType": "Background",
            "LowPriorityIO": true,
            "Nice": 10,
        ]
    }

    static func render(label: String = label) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: plist(label: label), format: .xml, options: 0)
    }
}
