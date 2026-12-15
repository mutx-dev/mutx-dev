import AppKit
import MUTXCore
import ServiceManagement
import SwiftUI
import UserNotifications

private extension StorageGroup {
    var explanation: String {
        switch self {
        case .codex: "Sessions, databases, worktrees and generated files"
        case .claude: "Project sessions, file history, logs and plugins"
        case .captures: "~/Pictures/Screenshots"
        case .temporary: "Your files in macOS temp folders and /tmp"
        case .builds: "Xcode, Swift, Playwright, npm and Cargo"
        case .folders: "Folders you choose"
        }
    }
}

private struct SourceSelection: View {
    @Binding var options: MonitorOptions
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(StorageGroup.allCases.filter { $0 != .folders }, id: \.self) { source in
                Toggle(
                    isOn: Binding(
                        get: { options.groups.contains(source) },
                        set: { enabled in
                            if enabled { options.groups.insert(source) } else { options.groups.remove(source) }
                        })
                ) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.label).font(.system(size: 13, weight: .medium))
                        Text(source.explanation).font(.system(size: 12)).foregroundStyle(Ink.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .toggleStyle(.checkbox)
    }
}

private struct UsagePermission: View {
    @Binding var enabled: Bool

    var body: some View {
        Toggle(isOn: $enabled) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Token usage and API estimates").fontWeight(.medium)
                Text(
                    "Read local Codex and Claude Code usage. MUTX never saves or sends messages."
                )
                .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            }
        }.toggleStyle(.checkbox)
    }
}

struct MonitorPreferences: View {
    @Environment(Monitor.self) private var monitor
    @Environment(TidyModel.self) private var tidy
    @Environment(Permissions.self) private var permissions
    @Environment(\.dismiss) private var dismiss
    @State private var draft = MonitorOptions()
    @State private var confirmingReset = false
    @State private var choosingStorage = false
    @State private var failure: String?
    @AppStorage("app.dock") private var dock = true
    @AppStorage("menubar.free") private var freeInMenuBar = true
    @AppStorage("tidy.onboarded") private var onboarded = false
    @State private var saving = false
    @State private var loaded = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Sources") {
                    DisclosureGroup(isExpanded: $choosingStorage) {
                        SourceSelection(options: $draft).padding(.vertical, 5)
                        ForEach(draft.folders, id: \.self) { folder in
                            HStack {
                                Text(folder.shortPath).lineLimit(1).truncationMode(.middle).help(folder.path)
                                Spacer()
                                Button {
                                    draft.folders.removeAll { $0 == folder }
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.plain).accessibilityLabel("Remove \(folder.lastPathComponent)")
                            }
                        }
                        Button("Add folders…") { chooseFolders() }
                        Text(
                            "For measurement only. Changing these locations restarts storage history."
                        )
                        .font(.callout).foregroundStyle(.secondary)
                    } label: {
                        HStack {
                            Text("Storage locations")
                            Spacer()
                            let count = draft.groups.count + draft.folders.count
                            Text(count == 0 ? "None" : "\(count) selected")
                                .foregroundStyle(Ink.muted).monospacedDigit()
                        }
                    }
                    UsagePermission(enabled: $draft.usage)
                    Toggle(isOn: $draft.bollard) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Protect active folders with Bollard").fontWeight(.medium)
                            Text("Bollard shows what’s running. MUTX skips the folders it reports as active.")
                                .font(.system(size: 12)).foregroundStyle(Ink.muted)
                            Link(
                                "About Bollard",
                                destination: URL(string: "https://github.com/fortunexbt/bollard")!
                            )
                            .buttonStyle(.plain).foregroundStyle(Ink.orange).font(.system(size: 12))
                        }
                    }.toggleStyle(.checkbox)
                }
                Section("Display and alerts") {
                    Toggle("Stay in the menu bar when the window closes", isOn: $draft.menuBar)
                    Toggle("Show free space in the menu bar", isOn: $freeInMenuBar).disabled(!draft.menuBar)
                    Toggle("Show MUTX in the Dock", isOn: $dock).disabled(!draft.menuBar)
                        .onChange(of: dock) { _, shown in
                            NSApp.setActivationPolicy(shown ? .regular : .accessory)
                        }
                    Picker("Refresh while MUTX is open", selection: $draft.minutes) {
                        Text("Manually").tag(0)
                        ForEach([10, 30, 60], id: \.self) { Text("Every \($0) minutes").tag($0) }
                    }
                    Toggle("Warn me about disk space", isOn: $draft.alerts)
                    if draft.alerts {
                        Stepper("Less than \(draft.freeGB) GB free", value: $draft.freeGB, in: 1...500)
                        Stepper(
                            "Watched folders grow by \(draft.growthGB) GB in 24 hours", value: $draft.growthGB,
                            in: 1...500)
                        Text(
                            draft.minutes == 0
                                ? "Alerts are checked on manual refresh."
                                : "Free space is checked every minute. Folder growth is checked on each scan."
                        )
                        .font(.callout).foregroundStyle(.secondary)
                    }
                }
                if monitor.options != nil {
                    Section {
                        Button("Stop MUTX and clear local history…") { confirmingReset = true }
                            .disabled(monitor.moving)
                    }
                }
            }.formStyle(.grouped).tint(Ink.accent)
            Divider()
            HStack {
                if let failure {
                    Text(failure).foregroundStyle(Ink.negative).font(.callout).textSelection(.enabled)
                }
                Spacer()
                Button("Save & Scan") { Task { await save() } }
                    .buttonStyle(PrimaryAction(emphasized: true))
                    .disabled(!draft.canScan || monitor.moving || saving).keyboardShortcut(.defaultAction)
            }.padding(16)
        }
        .onAppear { load() }
        .onChange(of: monitor.options) { _, _ in load() }
        .alert("Stop MUTX and clear local data?", isPresented: $confirmingReset) {
            Button("Cancel", role: .cancel) {}
            Button("Stop & Clear", role: .destructive) {
                Task {
                    do {
                        // Stopping MUTX must stop unattended tidying first, not only the window's measurements.
                        guard tidy.update({ $0.automatic = false }) else {
                            throw Failure(tidy.notice ?? "Couldn’t turn off automatic tidying.")
                        }
                        await permissions.setBackground(false)
                        if let problem = permissions.problem { throw Failure(problem) }
                        await permissions.setLogin(false)
                        if let problem = permissions.problem { throw Failure(problem) }
                        try await monitor.forget()
                        onboarded = false
                        load()
                        dismiss()
                    } catch { failure = error.localizedDescription }
                }
            }
        } message: {
            Text(
                "Turns off automatic and scheduled tidying and Open at Login, and clears local storage measurements, monitored locations and custom rates. Your files, developer folders, protections, cleanup history and Undo stay in place."
            )
        }
    }

    private func load() {
        draft = monitor.options ?? MonitorOptions()
        loaded = true
    }

    private func chooseFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        guard panel.runModal() == .OK else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        for url in panel.urls where !draft.folders.contains(url) {
            guard url.pathComponents.count > 2, !home.pathComponents.starts(with: url.pathComponents) else {
                failure = "Choose a project folder inside your home folder or on another drive."
                continue
            }
            draft.folders.append(url)
        }
    }

    private func save() async {
        guard loaded else { return }
        failure = nil
        saving = true
        defer { saving = false }
        do {
            if draft.alerts {
                let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [
                    .alert, .sound,
                ])
                guard allowed else {
                    throw Failure("Allow MUTX notifications in System Settings or turn off warnings.")
                }
            }
            monitor.configure(draft)
            dismiss()
        } catch { failure = error.localizedDescription }
    }
}

/// Settings tab for everything MUTX may access, read live while it's open.
struct AccessPreferences: View {
    @Environment(Permissions.self) private var permissions

    var body: some View {
        Form {
            Section {
                PermissionRow(
                    icon: "externaldrive.badge.checkmark", title: "Full Disk Access",
                    detail: "Measures other apps’ caches and lets scheduled tidying run without prompts.",
                    without: "Without it, those areas count as unreadable.",
                    state: permissions.fullDisk == .granted ? .done("Allowed") : .action("Open Settings")
                ) { FullDiskAccess.openSettings() }
                PermissionRow(
                    icon: "bell.badge", title: "Notifications",
                    detail: "See low-space alerts and scheduled cleanup results.",
                    without: "Without them, check the menu bar.",
                    state: permissions.notificationsAllowed
                        ? .done("Allowed")
                        : .action(permissions.notifications == .denied ? "Open Settings" : "Allow")
                ) { Task { await permissions.requestNotifications() } }
                PermissionRow(
                    icon: "clock.arrow.circlepath", title: "Hourly cleanup",
                    detail: "Runs the rules in the background, even when MUTX is closed.",
                    without: "Leave this off to skip scheduled runs.",
                    state: serviceState(permissions.background) { await permissions.setBackground($0) }
                ) { SMAppService.openSystemSettingsLoginItems() }
                PermissionRow(
                    icon: "power", title: "Open at login",
                    detail: "Show free space and recent cleanups in the menu bar.",
                    without: "Without it, open MUTX yourself after a restart.",
                    state: serviceState(permissions.login) { await permissions.setLogin($0) }
                ) { SMAppService.openSystemSettingsLoginItems() }
            } footer: {
                Text(permissions.problem ?? "You can change these permissions at any time.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section { SystemAccessRows() }
        }
        .formStyle(.grouped)
        .task { await permissions.watch() }
    }

    private func serviceState(_ status: SMAppService.Status, set: @escaping (Bool) async -> Void)
        -> PermissionRow.State
    {
        switch status {
        case .requiresApproval: .action("Approve in Login Items")
        default: .toggle(Binding(get: { status == .enabled }, set: { on in Task { await set(on) } }))
        }
    }
}
