import AppKit
import Foundation
import Observation
import ServiceManagement
import UserNotifications

enum Access: Equatable, Sendable { case granted, denied, unknown }

enum FullDiskAccess {
    /// Files only Full Disk Access can read. Opening them fails silently without it. Other apps' containers are
    /// avoided on purpose: touching those shows an "access data from other apps" prompt.
    static func probes(home: URL) -> [String] {
        [
            home.appending(path: "Library/Safari/Bookmarks.plist").path,
            home.appending(path: "Library/Messages/chat.db").path,
            "/Library/Application Support/com.apple.TCC/TCC.db",
        ]
    }

    /// The first probe that exists decides. A missing probe says nothing, so the next one is tried.
    static func check(_ paths: [String]) -> Access {
        for path in paths {
            let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            if fd >= 0 {
                close(fd)
                return .granted
            }
            if errno == EPERM || errno == EACCES { return .denied }
        }
        return .unknown
    }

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
        let paths = FullDiskAccess.probes(home: FileManager.default.homeDirectoryForCurrentUser)
        fullDisk = await Task.detached(priority: .utility) { FullDiskAccess.check(paths) }.value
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
        if !allowed, notifications == .denied,
            let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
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
            } else if service.status != .notRegistered {
                try await service.unregister()
            }
        } catch {
            problem = "\(name): \(error.localizedDescription)"
        }
    }
}
