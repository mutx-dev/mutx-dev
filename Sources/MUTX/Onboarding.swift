import AppKit
import MUTXCore
import ServiceManagement
import SwiftUI

/// Selection only. Save this separately from active cleanup scope until setup finishes.
struct SetupSelection: Codable, Equatable {
    var folders: [URL] = []
    var bollard = false
    var login = false

    static func resume(
        saved: Data?, existing: [URL]?, found: Discovery, previouslyPaired: Bool? = nil
    ) -> Self {
        if let saved, var selection = try? JSONDecoder().decode(Self.self, from: saved) {
            selection.folders = Discovery.cleanupFolders(selection.folders)
            selection.bollard = selection.bollard && found.bollard
            return selection
        }
        return Self(
            folders: Discovery.cleanupFolders(existing ?? found.projectFolders),
            bollard: found.bollard && (previouslyPaired ?? true))
    }

    /// An old opt-in must not override an unchecked box after Stop & Clear.
    static func setWorktrees(_ enabled: Bool, in policy: inout TidyPolicy) {
        for id in ["landed-agent-worktrees", "abandoned-agent-worktrees"] {
            if enabled {
                policy.modes[id] = .automatic
            } else if policy.modes[id] == .automatic {
                policy.modes[id] = .review
            }
        }
    }
}

struct Onboarding: View {
    @Environment(CleanupSession.self) private var session
    @Environment(Monitor.self) private var monitor
    @Environment(TidyModel.self) private var tidy
    @Environment(Permissions.self) private var permissions
    @AppStorage("tidy.onboarded") private var onboarded = false
    /// Saved, so onboarding resumes at Access when System Settings quits and reopens MUTX for Full Disk Access.
    @AppStorage("onboarding.step") private var step = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var began = false
    @State private var discovery: Discovery?
    @AppStorage("onboarding.selection") private var savedSelection: Data?
    @State private var selection = SetupSelection()
    @State private var finishing = false
    @State private var folderWarning = false
    @State private var problem: String?
    @State private var background = false
    @State private var automatic = false
    /// Finished agent worktrees are recoverable, so they run on their own only when the person turns this on.
    @State private var worktrees = false
    @State private var grace = 72
    @State private var showApps = false
    @State private var showSystemAccess = false
    @State private var showRules = false

    private static let headlines = [
        (
            "Make room\nto build.",
            "Check what’s taking up space. Clear everyday clutter, old builds and unused projects."
        ),
        (
            "Choose your\naccess.",
            "Every permission is optional. You can change these choices later in Settings."
        ),
        (
            "Set your\nroutine.",
            "Run cleanups yourself or let MUTX handle a few routine tasks. Restore items from History while they’re in Trash."
        ),
    ]

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                art(width: geo.size.width * 0.42, height: geo.size.height)
                VStack(alignment: .leading, spacing: 0) {
                    ScrollView {
                        Group {
                            switch step {
                            case 0: found
                            case 1: access
                            default: automation
                            }
                        }
                        .frame(maxWidth: 620, alignment: .leading)
                        .padding(.horizontal, 44).padding(.top, 52).padding(.bottom, 24)
                        .frame(maxWidth: .infinity)
                    }
                    .id(step)
                    Line()
                    footer.frame(maxWidth: 620).padding(.horizontal, 44).frame(maxWidth: .infinity).frame(
                        height: 68)
                }
                .background(Ink.dashboard)
            }
        }
        .tint(Ink.orange)
        .alert(
            "Setup couldn’t finish",
            isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
        .task { begin() }
        .task(id: step) { if step > 0 { await permissions.watch() } }
        .onChange(of: selection) {
            if discovery != nil && !onboarded { savedSelection = try? JSONEncoder().encode(selection) }
        }
    }

    // MARK: Art and live readout

    private func art(width: CGFloat, height: CGFloat) -> some View {
        let (title, detail) = Self.headlines[min(max(step, 0), 2)]
        return VStack(alignment: .leading, spacing: 18) {
            MUTXSignature(size: 30)
            Spacer()
            Text(title).font(.system(size: min(width * 0.1, 54), weight: .semibold)).tracking(-1.6)
                .lineSpacing(-4).minimumScaleFactor(0.6)
            Text(detail).font(.system(size: 14)).lineSpacing(3).foregroundStyle(Color(rgb: 0xC6C6C3))
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 340, alignment: .leading)
            live.padding(.top, 14)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, min(width * 0.1, 52)).padding(.top, 52).padding(.bottom, 40)
        .frame(width: width, height: height, alignment: .leading)
        .background {
            ZStack(alignment: .topTrailing) {
                Color(rgb: 0x18181A)
                Vortex(power: Double(min(step, 2) + 1), ticks: false)
                    .frame(width: width * 1.07, height: width * 1.07)
                    .offset(x: width * 0.45, y: -width * 0.40)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.48), value: step)
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: Color(rgb: 0x18181A).opacity(0.14), location: 0.36),
                        .init(color: Color(rgb: 0x18181A), location: 0.56),
                    ], startPoint: .top, endPoint: .bottom)
            }.frame(width: width, height: height, alignment: .topTrailing)
        }.clipped()
    }

    /// The first measurement, filling in while the person reads.
    private var live: some View {
        let overview = tidy.overview
        return VStack(alignment: .leading, spacing: 9) {
            liveRow("Free on this Mac", tidy.free.map(Readout.size), busy: tidy.free == nil)
            liveRow(
                tidy.busy ? "Found so far" : "Quick estimate",
                tidy.survey == nil ? nil : Readout.size(overview.total), busy: tidy.busy)
            if let phase = tidy.phase {
                let count = tidy.progress.map { " · \($0.completed) of \($0.total)" } ?? ""
                Text(phase + "…" + count).font(.system(size: 11)).foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1).truncationMode(.middle).monospacedDigit()
            }
        }
        .padding(.top, 16).frame(maxWidth: 340, alignment: .leading)
        .overlay(alignment: .top) { Rectangle().fill(.white.opacity(0.16)).frame(height: 1) }
    }

    private func liveRow(_ title: String, _ value: String?, busy: Bool) -> some View {
        HStack {
            Text(title).foregroundStyle(.white.opacity(0.7))
            Spacer()
            if let value {
                // Changes several times a second while measuring, faster than any transition can finish, and an
                // interrupted one draws old and new figures over each other. So the figure simply changes.
                Text(value).monospacedDigit().fontWeight(.medium).transaction { $0.animation = nil }
            } else if busy {
                ProgressView().controlSize(.mini).tint(.white)
            } else {
                Text("—").foregroundStyle(.white.opacity(0.5))
            }
        }.font(.system(size: 13))
    }

    // MARK: Step 1

    private var found: some View {
        VStack(alignment: .leading, spacing: 26) {
            heading(
                "Where to look",
                "Scan app storage and developer folders for caches, logs and temporary files. Nothing moves during a scan."
            )
            if let discovery {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        SectionLabel("DEVELOPER FOLDERS · \(selection.folders.count)")
                        Spacer()
                        Button {
                            addFolders()
                        } label: {
                            Label("Add folder…", systemImage: "plus")
                        }
                        .buttonStyle(.plain).foregroundStyle(Ink.orange)
                    }
                    VStack(spacing: 0) {
                        ForEach(selection.folders, id: \.self) { folder in
                            HStack(spacing: 11) {
                                Image(systemName: "folder").foregroundStyle(Ink.muted)
                                Text(folder.shortPath).lineLimit(1).truncationMode(.middle).help(folder.path)
                                Spacer()
                                Button {
                                    selection.folders.removeAll { $0 == folder }
                                } label: {
                                    Image(systemName: "minus.circle").foregroundStyle(Ink.muted)
                                }.buttonStyle(.plain).accessibilityLabel("Remove \(folder.lastPathComponent)")
                            }.frame(height: 34)
                        }
                        if selection.folders.isEmpty {
                            Text("Add a folder to include builds and worktrees.").foregroundStyle(Ink.muted)
                                .frame(maxWidth: .infinity, alignment: .leading).frame(height: 34)
                        }
                    }
                    if folderWarning {
                        Text("Choose a developer folder inside your home or drive.").font(.callout)
                            .foregroundStyle(Ink.warning)
                    }
                }
                let installed = discovery.harnesses.filter(\.found)
                if !installed.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        Line()
                        DisclosureGroup(isExpanded: $showApps) {
                            ForEach(installed) { app in
                                HStack(spacing: 10) {
                                    Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(Ink.orange)
                                    Text(app.name).fontWeight(.medium)
                                    Text(app.folder.shortPath).font(.system(size: 12)).foregroundStyle(
                                        Ink.muted)
                                    Spacer()
                                    if let size = harnessSize(app) { Text(size).monospacedDigit() }
                                }.frame(height: 32)
                            }
                        } label: {
                            HStack {
                                SectionLabel("APP STORAGE")
                                Spacer()
                                Text(installed.map(\.name).joined(separator: ", "))
                                    .lineLimit(1).truncationMode(.tail).foregroundStyle(Ink.muted)
                            }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 10) {
                    Line()
                    SectionLabel("BOLLARD · OPTIONAL").padding(.top, 9)
                    if discovery.bollard {
                        Toggle(isOn: $selection.bollard) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Protect active folders with Bollard").fontWeight(.medium)
                                Text("Bollard shows what’s running. MUTX skips folders it flags as busy.")
                                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.toggleStyle(.switch)
                    } else {
                        HStack(alignment: .firstTextBaseline) {
                            Text("Bollard shows what’s running so MUTX can skip active folders.")
                                .foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Link("Get Bollard", destination: URL(string: "https://getbollard.pages.dev/")!)
                                .buttonStyle(.plain).foregroundStyle(Ink.muted)
                        }
                    }
                }
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Looking for developer folders…").foregroundStyle(Ink.muted)
                }
            }
        }
    }

    private func harnessSize(_ harness: Discovery.Harness) -> String? {
        let group: StorageGroup? =
            harness.name == "Codex" ? .codex : harness.name == "Claude Code" ? .claude : nil
        guard let group else { return nil }
        guard let storage = monitor.storage else { return monitor.active ? "Measuring…" : nil }
        let rows = storage.rows.filter { $0.group == group && !storage.pending.contains($0.id) }
        let bytes = Readout.size(rows.reduce(Int64.zero) { $0 + $1.bytes })
        guard storage.isPending(group) else { return bytes }
        return rows.isEmpty ? "Measuring…" : bytes + "…"
    }

    // MARK: Step 2

    private var access: some View {
        VStack(alignment: .leading, spacing: 26) {
            heading(
                "Permissions",
                "If macOS asks you to reopen MUTX, you’ll return here."
            )
            VStack(spacing: 0) {
                PermissionRow(
                    icon: "externaldrive.badge.checkmark", title: "Full Disk Access",
                    detail:
                        "Measure your home folder, including Desktop, Documents and app data.",
                    without: "Restricted folders are skipped without access.",
                    state: permissions.fullDisk == .granted ? .done("Allowed") : .action("Open Settings")
                ) { FullDiskAccess.openSettings() }
                Line()
                PermissionRow(
                    icon: "bell.badge", title: "Notifications",
                    detail: "See low-space alerts and scheduled cleanup results.",
                    without: "Otherwise, check the menu bar.",
                    state: permissions.notificationsAllowed
                        ? .done("Allowed")
                        : .action(permissions.notifications == .denied ? "Open Settings" : "Allow")
                ) { Task { await permissions.requestNotifications() } }
                Line()
                PermissionRow(
                    icon: "power", title: "Open at login",
                    detail: "Show free space and recent cleanups in the menu bar.",
                    without: "Otherwise, open MUTX yourself after login.",
                    state: permissions.login == .requiresApproval
                        ? .action("Approve in Login Items")
                        : permissions.login == .enabled ? .done("On") : .toggle($selection.login)
                ) { SMAppService.openSystemSettingsLoginItems() }
                Line()
                DisclosureGroup("System folders and file activity", isExpanded: $showSystemAccess) {
                    if showSystemAccess { SystemAccessRows() }
                }
                .font(.system(size: 13, weight: .medium)).padding(.top, 13)
            }
            if let problem = permissions.problem {
                ReportMessage(message: problem, icon: "exclamationmark.triangle")
            }
            ReportMessage(
                message:
                    "Personal files require a separate review in MOAB. Cloud files stay put.",
                icon: "lock")
        }
    }

    // MARK: Step 3

    private var automation: some View {
        let rules = TidyEngine.rules
        let automaticRules = automaticRules
        let scheduled = background || permissions.background == .enabled
        return VStack(alignment: .leading, spacing: 24) {
            heading(
                "Automatic cleanup",
                scheduled
                    ? "Choose what hourly runs can clean up. Review items always need your approval."
                    : "Leave this off to run cleanups yourself."
            )
            Toggle(isOn: $automatic) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Allow automatic rules").font(.system(size: 14, weight: .semibold))
                    Text(
                        automatic
                            ? "Allow approved rules to run without asking. Some tools clear their caches permanently."
                            : "Only you can start a cleanup."
                    )
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            if automatic {
                Line()
                PermissionRow(
                    icon: "clock.arrow.circlepath", title: "Hourly cleanup",
                    detail: "Run approved rules once an hour, even when MUTX is closed.",
                    without: "Otherwise, only a manual or command-line request starts cleanup.",
                    state: permissions.background == .requiresApproval
                        ? .action("Approve in Login Items")
                        : permissions.background == .enabled ? .done("On") : .toggle($background)
                ) { SMAppService.openSystemSettingsLoginItems() }
                Line()
                Toggle(isOn: $worktrees) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Also remove finished agent worktrees").font(.system(size: 14, weight: .semibold))
                        Text(
                            "Move clean worktrees to Trash a day after merge or a week after last use. Their branches stay in Git."
                        )
                        .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(
                            horizontal: false, vertical: true)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                Line()
                DisclosureGroup(isExpanded: $showRules) {
                    VStack(alignment: .leading, spacing: 10) {
                        if automaticRules.isEmpty {
                            Text(
                                "None in this build yet. Rules added later only suggest until you set them to Automatic."
                            )
                            .foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                        } else {
                            VStack(spacing: 0) {
                                ForEach(automaticRules, id: \.id) { rule in
                                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                                        Image(systemName: rule.group.symbol).foregroundStyle(Ink.muted).frame(
                                            width: 18)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(rule.title).fontWeight(.medium)
                                            Text(rule.summary).font(.system(size: 12)).foregroundStyle(
                                                Ink.muted
                                            )
                                            .fixedSize(horizontal: false, vertical: true)
                                        }
                                        Spacer()
                                        Text(
                                            "after \(TidyFormat.hours(tidy.policy.hours[rule.id] ?? rule.defaultHours))"
                                        )
                                        .font(.system(size: 12)).foregroundStyle(Ink.muted)
                                    }.padding(.vertical, 7)
                                }
                            }
                        }
                        let reviewCount = rules.count - automaticRules.count
                        if reviewCount > 0 {
                            Text(
                                "\(reviewCount) more \(reviewCount == 1 ? "rule" : "rules") only suggest. You confirm those yourself."
                            ).font(.system(size: 12)).foregroundStyle(Ink.muted)
                        }
                    }.padding(.top, 10)
                } label: {
                    Text("Review \(automaticRules.count) automatic rules").fontWeight(.medium)
                }
                Picker("Keep automatic cleanups in Trash", selection: $grace) {
                    Text("1 day").tag(24)
                    Text("3 days").tag(72)
                    Text("1 week").tag(168)
                    Text("Until I empty it").tag(0)
                }
                .pickerStyle(.menu).fixedSize()
                Text(
                    grace == 0
                        ? "Items stay in Trash until you empty it. What you can rebuild or download again skips Trash."
                        : "After this period, MUTX can permanently delete items it moved automatically. What you can rebuild or download again skips Trash."
                ).font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.top, -14)
            } else {
                ReportMessage(message: "Hourly cleanup is off. Turn it on anytime in Settings.", icon: "clock")
            }
        }
    }

    // MARK: Shared

    private func heading(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: 25, weight: .semibold)).tracking(-0.6)
            Text(detail).foregroundStyle(Ink.muted).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var footer: some View {
        HStack(spacing: 18) {
            if step == 0 {
                Label("Manual cleanup", systemImage: "hand.raised").font(.callout).foregroundStyle(Ink.muted)
            } else {
                Button("Back") { step -= 1 }.buttonStyle(.plain)
            }
            Spacer(minLength: 0)
            if step == 0 {
                Button("Customize…") {
                    savedSelection = try? JSONEncoder().encode(selection)
                    step = 1
                }.buttonStyle(.plain).help("Optional permissions and automatic cleanup")
            }
            Button(step == 0 ? "Scan my Mac" : step == 1 ? "Continue" : "Start MUTX") {
                if step == 1 { step = 2 } else { Task { await finish() } }
            }
            .buttonStyle(PrimaryAction(emphasized: true)).keyboardShortcut(.defaultAction)
        }
        .disabled(discovery == nil || finishing)
    }

    // MARK: Actions

    private var automaticRules: [any TidyRule] {
        var policy = tidy.policy
        SetupSelection.setWorktrees(automatic && worktrees, in: &policy)
        return TidyEngine.rules.filter { policy.mode(for: $0) == .automatic }
    }

    private func begin() {
        guard !began else { return }
        began = true
        if !(0...2).contains(step) || savedSelection == nil { step = 0 }
        let home = FileManager.default.homeDirectoryForCurrentUser
        Task {
            let found = await Task.detached(priority: .userInitiated) { Discovery.scan(home: home) }.value
            let existing = UserDefaults.standard.object(forKey: "workspace.roots") == nil ? nil : session.roots
            selection = SetupSelection.resume(
                saved: savedSelection, existing: existing, found: found,
                previouslyPaired: monitor.options?.bollard)
            discovery = found
            tidy.surveyIfDue()
        }
    }

    private func finish() async {
        guard !finishing, discovery != nil else { return }
        finishing = true
        defer { finishing = false }
        let customized = step == 2
        let unattended = customized && automatic
        // The first screen covers Sweep. Scheduling still requires the separate opt-in.
        let ids = automaticRules.filter { unattended || NukeLevel.everyday($0.id) }.map(\.id)
        session.setRoots(selection.folders)
        let saved = tidy.update { policy in
            policy.automatic = unattended
            if unattended { policy.graceHours = grace }
            SetupSelection.setWorktrees(unattended && worktrees, in: &policy)
            policy.consented = Array(Set(policy.consented).union(ids)).sorted()
        }
        guard saved else { problem = tidy.notice; return }
        if customized {
            if selection.login {
                await permissions.setLogin(true)
                if let error = permissions.problem { problem = error; return }
            }
            if unattended && background {
                await permissions.setBackground(true)
                if let error = permissions.problem { problem = error; return }
            }
        }
        var options = monitor.options ?? MonitorOptions()
        options.bollard = selection.bollard
        options.alerts = customized && permissions.notificationsAllowed
        options.menuBar = true
        monitor.configure(options)
        session.section = .tidy
        step = 0
        savedSelection = nil
        onboarded = true
        tidy.surveyIfDue()
    }

    private func addFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        guard panel.runModal() == .OK else { return }
        let valid = panel.urls.filter(Discovery.canAdd)
        folderWarning = valid.count != panel.urls.count
        selection.folders = Discovery.cleanupFolders(selection.folders + valid)
    }
}

/// One permission: what it's for, what you lose without it, and the control that grants it.
struct PermissionRow: View {
    enum State {
        case done(String)
        case action(String)
        case toggle(Binding<Bool>)
        case unavailable(String)
    }

    let icon: String
    let title: String
    let detail: String
    let without: String
    let state: State
    let action: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 13) {
            Image(systemName: icon).font(.system(size: 15, weight: .medium)).foregroundStyle(Ink.orange)
                .frame(width: 30, height: 30).background(Ink.orange.opacity(0.12), in: .rect(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.system(size: 12)).foregroundStyle(Ink.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if case .done = state {
                } else {
                    Text(without).font(.system(size: 11)).foregroundStyle(Ink.faint)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            switch state {
            case .done(let text):
                Label(text, systemImage: "checkmark.circle.fill").font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Ink.positive).padding(.top, 5)
            case .action(let text):
                Button(text, action: action).controlSize(.small).padding(.top, 3)
            case .unavailable(let text):
                Text(text).font(.system(size: 12)).foregroundStyle(Ink.faint).padding(.top, 5)
            case .toggle(let binding):
                Toggle(title, isOn: binding).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .padding(.top, 3)
            }
        }
        .padding(.vertical, 13)
        .accessibilityElement(children: .contain)
    }
}
