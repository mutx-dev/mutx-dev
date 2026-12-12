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

struct StartMonitoring: View {
    @Environment(Studio.self) private var studio
    @Environment(Monitor.self) private var monitor
    @State private var draft = MonitorOptions()

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 9) {
                        Brand(size: 31)
                        Text("MUTX").font(.system(size: 22, weight: .bold)).tracking(1.5)
                    }
                    Spacer()
                    Text("Where did the\ndisk space go?")
                        .font(.system(size: min(geo.size.width * 0.051, 72), weight: .semibold))
                        .lineSpacing(-5).tracking(-2.2).minimumScaleFactor(0.65)
                    Text("See what’s growing while you work. Review files before moving anything to Trash.")
                        .foregroundStyle(Color(rgb: 0xC6C6C3)).font(.system(size: 16)).lineSpacing(4)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 350, alignment: .leading)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, min(geo.size.width * 0.045, 65)).padding(.vertical, 56)
                .frame(width: geo.size.width * 0.46, height: geo.size.height, alignment: .leading)
                .background { WelcomeArt() }.clipped()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Choose what to measure").font(.system(size: 25, weight: .semibold)).tracking(
                                -0.7)
                            Text("Storage uses file sizes and dates. Everything stays on your Mac.")
                                .foregroundStyle(Ink.muted).lineSpacing(2).fixedSize(
                                    horizontal: false, vertical: true)
                        }
                        SourceSelection(options: $draft)
                        Divider()
                        UsagePermission(enabled: $draft.usage)
                        Toggle("Keep MUTX in the menu bar when I close the window", isOn: $draft.menuBar)
                            .toggleStyle(.checkbox)
                        HStack(spacing: 20) {
                            Button("Start measuring") {
                                studio.section = draft.selected.isEmpty ? .usage : .storage
                                monitor.configure(draft)
                            }.buttonStyle(PrimaryAction(emphasized: true)).disabled(!draft.canScan)
                                .keyboardShortcut(.defaultAction)
                            Button("Open Git projects") { studio.section = .projects }
                                .buttonStyle(.plain).foregroundStyle(Ink.muted)
                        }.padding(.top, 5)
                    }
                    .tint(Ink.orange).frame(maxWidth: 390, alignment: .leading)
                    .padding(.horizontal, 34).padding(.vertical, 38)
                    .frame(maxWidth: .infinity, minHeight: geo.size.height)
                }
            }.background(Ink.paper)
        }
    }
}

private struct UsagePermission: View {
    @Binding var enabled: Bool

    var body: some View {
        Toggle(isOn: $enabled) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Show token usage and API estimates").fontWeight(.medium)
                Text(
                    "Reads usage records in local Codex and Claude Code session files. Messages are never saved or sent by MUTX."
                )
                .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            }
        }.toggleStyle(.checkbox)
    }
}

struct MonitorPreferences: View {
    @Environment(Monitor.self) private var monitor
    @Environment(\.dismiss) private var dismiss
    @State private var draft = MonitorOptions()
    @State private var confirmingReset = false
    @State private var failure: String?
    @State private var login = false
    @State private var saving = false
    @State private var loaded = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Storage") {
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
                        "Add code folders to measure their build products, or a Screenshots folder to review old images. Changing the folder list restarts storage history."
                    )
                    .font(.callout).foregroundStyle(.secondary)
                }
                Section("Usage") { UsagePermission(enabled: $draft.usage) }
                Section("Background") {
                    Toggle("Stay in the menu bar when the window closes", isOn: $draft.menuBar)
                    Toggle("Open at login", isOn: $login)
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
                Section("Bollard") {
                    Toggle("Flag active project folders", isOn: $draft.bollard)
                    Text(
                        "Uses the signed Bollard app in Applications. MUTX reads working directories to flag running projects and exclude them from cleanup."
                    )
                    .font(.callout).foregroundStyle(.secondary)
                    Link("About Bollard", destination: URL(string: "https://github.com/fortunexbt/bollard")!)
                }
                if monitor.options != nil {
                    Section {
                        Button("Stop monitoring and clear local history…") { confirmingReset = true }
                            .disabled(monitor.moving)
                    }
                }
            }.formStyle(.grouped)
            Divider()
            HStack {
                if let failure {
                    Text(failure).foregroundStyle(Ink.negative).font(.callout).textSelection(.enabled)
                }
                Spacer()
                Button("Save & Scan") { Task { await save() } }
                    .disabled(!draft.canScan || monitor.moving || saving).keyboardShortcut(.defaultAction)
            }.padding(16)
        }
        .onAppear { load() }
        .onChange(of: monitor.options) { _, _ in load() }
        .alert("Clear monitoring data?", isPresented: $confirmingReset) {
            Button("Cancel", role: .cancel) {}
            Button("Stop & Clear", role: .destructive) {
                Task {
                    do {
                        try await monitor.forget()
                        if SMAppService.mainApp.status == .enabled {
                            try await SMAppService.mainApp.unregister()
                        }
                        load()
                        dismiss()
                    } catch { failure = error.localizedDescription }
                }
            }
        } message: {
            Text(
                "Deletes MUTX’s local storage measurements, folder list and custom rates. This leaves your files, agent history and Git workspace alone."
            )
        }
    }

    private func load() {
        draft = monitor.options ?? MonitorOptions()
        login = SMAppService.mainApp.status == .enabled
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
            let service = SMAppService.mainApp
            if login && service.status != .enabled {
                if service.status != .requiresApproval { try service.register() }
                if service.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                    throw Failure("Approve MUTX in Login Items, then save again.")
                }
            } else if !login && service.status == .enabled {
                try await service.unregister()
            }
            monitor.configure(draft)
            dismiss()
        } catch { failure = error.localizedDescription }
    }
}
