import AppKit
import Foundation
import MUTXCore
import Observation
import ServiceManagement
import UserNotifications

typealias Access = DiskAccess

enum FullDiskAccess {
    static func check(_ paths: [String]) -> Access { DiskAccess.check(paths) }

    static func openSettings() {
        let pane = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles"
        let legacy = "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
        if let url = URL(string: pane), NSWorkspace.shared.open(url) { return }
        if let url = URL(string: legacy) { NSWorkspace.shared.open(url) }
    }
}

/// What MUTX may do on this Mac, read live so a change in System Settings shows up without a restart.
@Observable @MainActor
final class Permissions {
    /// The hourly LaunchAgent that runs `MUTX --tidy --trigger scheduled`.
    nonisolated static var agent: SMAppService { SMAppService.agent(plistName: "dev.mutx.desktop.tidy.plist") }

    private(set) var fullDisk = Access.unknown
    private(set) var notifications = UNAuthorizationStatus.notDetermined
    private(set) var background = SMAppService.Status.notRegistered
    private(set) var login = SMAppService.Status.notRegistered
    var problem: String?

    var notificationsAllowed: Bool { notifications == .authorized || notifications == .provisional }

    func refresh() async {
        fullDisk = await Task.detached(priority: .utility) { DiskAccess.current() }.value
        notifications = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        // Each status read is a synchronous XPC call; polling them on the main actor would stutter the UI.
        (background, login) = await Task.detached(priority: .utility) {
            (Self.agent.status, SMAppService.mainApp.status)
        }.value
    }

    /// Re-reads every 2 seconds for as long as the calling view's task lives.
    func watch() async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    @discardableResult
    func requestNotifications() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let allowed = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        // `id` opens this app's own page in Notifications settings.
        let pane = "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id="
        if !allowed, notifications == .denied,
            let url = URL(string: pane + (Bundle.main.bundleIdentifier ?? ""))
        {
            NSWorkspace.shared.open(url)
        }
        await refresh()
        return allowed
    }

    func setBackground(_ enabled: Bool) async {
        await set(Self.agent, enabled, name: "Scheduled tidy")
        background = Self.agent.status
    }

    func setLogin(_ enabled: Bool) async {
        await set(.mainApp, enabled, name: "Open at login")
        login = SMAppService.mainApp.status
    }

    private func set(_ service: SMAppService, _ enabled: Bool, name: String) async {
        problem = nil
        do {
            if enabled {
                if service.status != .enabled && service.status != .requiresApproval { try service.register() }
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            } else if service.status.registered {
                try await service.unregister()
            }
        } catch {
            problem = "\(name): \(error.localizedDescription)"
        }
    }
}

extension SMAppService.Status {
    /// macOS reports `.notFound`, not `.notRegistered`, for a bundled service that was never registered, so
    /// neither means the build lacks it: `register()` is what finds out, and its error is what to show.
    var registered: Bool { self == .enabled || self == .requiresApproval }
}
