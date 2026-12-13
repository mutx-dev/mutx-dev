import AppKit
import MUTXCore
import ServiceManagement
import SwiftUI

/// First launch: what MUTX found, what it may access, and whether it tidies on its own. Everything is detected on
/// appearance and the first measurement starts while the person reads. No step waits on a permission.
struct Onboarding: View {
    @Environment(Studio.self) private var studio
    @Environment(Monitor.self) private var monitor
    @Environment(TidyModel.self) private var tidy
    @Environment(Permissions.self) private var permissions
    @AppStorage("tidy.onboarded") private var onboarded = false
    /// Saved, so onboarding resumes at Access when System Settings quits and reopens MUTX for Full Disk Access.
    @AppStorage("onboarding.step") private var step = 0
    @State private var began = false
    @State private var discovery: Discovery?
    @State private var folders: [URL] = []
    @State private var useBollard = true
    @State private var background = true
    @State private var login = true
    @State private var automatic = true
    /// Finished agent worktrees are recoverable, so they run on their own only when the person turns this on.
    @State private var worktrees = true
    @State private var grace = 72

    private static let headlines = [
        (
            "Clean up after\nyour agents.",
            "MUTX finds what Codex, Claude Code and other tools leave behind, and tidies it with rules you can read. No AI, no account."
        ),
        (
            "See the whole\ndisk.",
            "Each permission is optional. MUTX tells you what you lose without it, and you can change any of them later in Settings."
        ),
        (
            "Tidy on\nits own.",
            "Rules act only on what they can prove is safe to remove. Files go to Trash and can be put back. Clean worktrees go to Trash too, and their branches stay in Git."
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
                        .frame(maxWidth: 470, alignment: .leading)
                        .padding(.horizontal, 44).padding(.top, 52).padding(.bottom, 24)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Line()
                    footer.padding(.horizontal, 44).frame(height: 68)
                }
                .background(Ink.paper)
            }
        }
        .tint(Ink.orange)
        .task { begin() }
        .task(id: step) { if step == 1 { await permissions.watch() } }
    }

    // MARK: Art and live readout

    private func art(width: CGFloat, height: CGFloat) -> some View {
        let (title, detail) = Self.headlines[min(step, 2)]
        return VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 9) {
                Brand(size: 28)
                Text("MUTX").font(.system(size: 20, weight: .bold)).tracking(1.5)
            }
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
        .background { WelcomeArt() }.clipped()
    }

    /// The first measurement, filling in while the person reads.
    private var live: some View {
        let overview = tidy.overview
        return VStack(alignment: .leading, spacing: 9) {
            liveRow("Free on this Mac", tidy.free.map(Readout.size), busy: tidy.free == nil)
            liveRow("Agent data", measured([.codex, .claude]), busy: monitor.active)
            liveRow("Temporary files", measured([.temporary]), busy: monitor.active)
            liveRow(
                "Ready to tidy", tidy.survey == nil ? nil : Readout.size(overview.total), busy: tidy.busy)
            if let phase = monitor.phase ?? tidy.phase {
                let count = monitor.progress.map { " · \($0.finished) of \($0.total)" } ?? ""
                Text(phase + "…" + count).font(.system(size: 11)).foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1).truncationMode(.middle).monospacedDigit()
            }
        }
        .padding(16).frame(maxWidth: 340, alignment: .leading)
        .background(.white.opacity(0.07), in: .rect(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.1)) }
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

    /// Bytes measured so far in `groups`, growing as each location finishes. Nil until one has.
    private func measured(_ groups: Set<StorageGroup>) -> String? {
        guard let storage = monitor.storage else { return nil }
        let rows = storage.rows.filter { groups.contains($0.group) && !storage.pending.contains($0.id) }
        if rows.isEmpty && groups.contains(where: storage.isPending) { return nil }
        return Readout.size(rows.reduce(Int64.zero) { $0 + $1.bytes })
    }

    // MARK: Step 1

    private var found: some View {
        VStack(alignment: .leading, spacing: 26) {
            heading(
                "Here’s what MUTX found", "Detected automatically. Remove anything you don’t want included.")
            VStack(alignment: .leading, spacing: 10) {
                SectionLabel("AGENTS")
                if let discovery {
                    VStack(spacing: 0) {
                        ForEach(discovery.harnesses) { harness in
                            HStack(spacing: 11) {
                                Image(systemName: harness.found ? "checkmark.circle.fill" : "circle.dashed")
                                    .foregroundStyle(harness.found ? Ink.positive : Ink.faint)
                                Text(harness.name).fontWeight(.medium)
                                Text(harness.folder.shortPath).foregroundStyle(Ink.muted).font(
                                    .system(size: 12))
                                Spacer()
                                Text(harness.found ? harnessSize(harness) : "Not installed")
                                    .foregroundStyle(Ink.muted).monospacedDigit()
                            }.frame(height: 34)
                        }
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                SectionLabel("PROJECT FOLDERS")
                Text("Worktree and build rules look only inside these folders.")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                VStack(spacing: 0) {
                    ForEach(folders, id: \.self) { folder in
                        HStack(spacing: 11) {
                            Image(systemName: "folder").foregroundStyle(Ink.muted)
                            Text(folder.shortPath).lineLimit(1).truncationMode(.middle).help(folder.path)
                            Spacer()
                            Button {
                                folders.removeAll { $0 == folder }
                            } label: {
                                Image(systemName: "minus.circle").foregroundStyle(Ink.muted)
                            }.buttonStyle(.plain).accessibilityLabel("Remove \(folder.lastPathComponent)")
                        }.frame(height: 34)
                    }
                    if folders.isEmpty && discovery != nil {
                        Text("No project folders found in the usual places.").foregroundStyle(Ink.muted)
                            .frame(maxWidth: .infinity, alignment: .leading).frame(height: 34)
                    }
                }
                Button("Add Folder…") { addFolders() }
            }
            VStack(alignment: .leading, spacing: 10) {
                SectionLabel("BOLLARD")
                if discovery?.bollard == true {
                    Toggle(isOn: $useBollard) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Use Bollard to see what’s running").fontWeight(.medium)
                            Text("MUTX skips any project where a server or agent is still at work.")
                                .font(.system(size: 12)).foregroundStyle(Ink.muted)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.toggleStyle(.switch)
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Bollard shows what’s running. MUTX uses it to leave active projects alone.")
                            .foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Link("Get Bollard", destination: URL(string: "https://getbollard.pages.dev/")!)
                    }
                }
            }
        }
    }

    private func harnessSize(_ harness: Discovery.Harness) -> String {
        let group: StorageGroup? =
            harness.name == "Codex" ? .codex : harness.name == "Claude Code" ? .claude : nil
        guard let group else { return "Found" }
        guard let storage = monitor.storage else { return monitor.active ? "Measuring…" : "Found" }
        let rows = storage.rows.filter { $0.group == group && !storage.pending.contains($0.id) }
        let bytes = Readout.size(rows.reduce(Int64.zero) { $0 + $1.bytes })
        guard storage.isPending(group) else { return bytes }
        return rows.isEmpty ? "Measuring…" : bytes + "…"
    }

    // MARK: Step 2

    private var access: some View {
        VStack(alignment: .leading, spacing: 26) {
            heading(
                "Let MUTX see everything",
                "Grant these once. MUTX notices each change. If macOS offers to quit and reopen MUTX, accept and you’ll be back here."
            )
            VStack(spacing: 0) {
                PermissionRow(
                    icon: "externaldrive.badge.checkmark", title: "Full Disk Access",
                    detail:
                        "Lets Coverage measure all of your home folder, including Desktop, Documents and other apps’ data, without a prompt for each.",
                    without: "Without it, MUTX skips those folders and lists them as unreadable.",
                    state: permissions.fullDisk == .granted ? .done("Allowed") : .action("Open Settings")
                ) { FullDiskAccess.openSettings() }
                Line()
                PermissionRow(
                    icon: "bell.badge", title: "Notifications",
                    detail: "Tells you when the disk runs low and what a scheduled tidy reclaimed.",
                    without: "Without them, you’ll only see this in the menu bar.",
                    state: permissions.notificationsAllowed
                        ? .done("Allowed")
                        : .action(permissions.notifications == .denied ? "Open Settings" : "Allow")
                ) { Task { await permissions.requestNotifications() } }
                Line()
                PermissionRow(
                    icon: "clock.arrow.circlepath", title: "Tidy every hour",
                    detail: "A small background task runs the rules even when MUTX is closed.",
                    without: "Without it, nothing is tidied unless you click Tidy Now.",
                    state: permissions.background == .notFound
                        ? .unavailable("Not in this build")
                        : permissions.background == .requiresApproval
                            ? .action("Approve in Login Items")
                            : permissions.background == .enabled ? .done("On") : .toggle($background)
                ) { SMAppService.openSystemSettingsLoginItems() }
                Line()
                PermissionRow(
                    icon: "power", title: "Open at login",
                    detail: "Keeps free space and the last tidy in your menu bar.",
                    without: "Without it, open MUTX yourself after a restart.",
                    state: permissions.login == .notFound
                        ? .unavailable("Not in this build")
                        : permissions.login == .requiresApproval
                            ? .action("Approve in Login Items")
                            : permissions.login == .enabled ? .done("On") : .toggle($login)
                ) { SMAppService.openSystemSettingsLoginItems() }
                Line()
                SystemAccessRows()
            }
            if let problem = permissions.problem {
                ReportMessage(message: problem, icon: "exclamationmark.triangle")
            }
            ReportMessage(
                message:
                    "MUTX never asks for Desktop, Documents or Downloads. iCloud folders stay off limits.",
                icon: "lock")
        }
    }

    // MARK: Step 3

    private var automation: some View {
        let rules = TidyEngine.rules
        let automaticRules = automaticRules
        let scheduled = background && permissions.background != .notFound
        return VStack(alignment: .leading, spacing: 24) {
            heading(
                "Tidy automatically",
                (scheduled
                    ? "Every hour MUTX runs these rules and moves what qualifies to Trash."
                    : "No hourly schedule is on, so these rules run only when you click Tidy Now or an agent runs mutx --tidy.")
                    + " It skips anything in use, protected or changed since it was checked."
            )
            Toggle(isOn: $automatic) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tidy automatically").font(.system(size: 14, weight: .semibold))
                    Text(
                        automatic
                            ? "On. You can pause it any time in the Tidy section." : "Off. MUTX only suggests."
                    )
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch).padding(14).background(Ink.panel, in: .rect(cornerRadius: 12))
            Toggle(isOn: $worktrees) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Also remove finished agent worktrees").font(.system(size: 14, weight: .semibold))
                    Text(
                        "Clean checkouts agents left behind: a day after their work lands, or a week after they go "
                            + "quiet. Their branches stay in Git, and each goes to Trash first."
                    )
                    .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(
                        horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch).padding(14).background(Ink.panel, in: .rect(cornerRadius: 12))
            .disabled(!automatic)
            VStack(alignment: .leading, spacing: 10) {
                SectionLabel("RULES THAT RUN ON THEIR OWN")
                if automaticRules.isEmpty {
                    Text(
                        "None in this build yet. Rules added later only suggest until you set them to Automatic."
                    )
                    .foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                } else {
                    VStack(spacing: 0) {
                        ForEach(automaticRules, id: \.id) { rule in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Image(systemName: rule.group.symbol).foregroundStyle(Ink.muted).frame(width: 18)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(rule.title).fontWeight(.medium)
                                    Text(rule.summary).font(.system(size: 12)).foregroundStyle(Ink.muted)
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
            }
            Picker("Keep in Trash", selection: $grace) {
                Text("1 day").tag(24)
                Text("3 days").tag(72)
                Text("1 week").tag(168)
                Text("Until I empty it").tag(0)
            }
            .pickerStyle(.menu).fixedSize()
            Text(
                grace == 0
                    ? "Tidied items stay in Trash until you empty it."
                    : "After that, MUTX empties only the items it moved itself."
            ).font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.top, -14)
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
        HStack(spacing: 14) {
            HStack(spacing: 6) {
                ForEach(0..<3, id: \.self) { index in
                    Capsule().fill(index == step ? Ink.orange : Ink.line)
                        .frame(width: index == step ? 18 : 6, height: 6)
                }
            }
            .animation(.snappy(duration: 0.2), value: step).accessibilityLabel("Step \(step + 1) of 3")
            Spacer()
            if step > 0 {
                Button("Back") { step -= 1 }.buttonStyle(.plain).foregroundStyle(Ink.muted)
            }
            Button(step >= 2 ? "Start MUTX" : "Continue") {
                if step == 1 { Task { await applyBackground() } }
                if step >= 2 { finish() } else { step += 1 }
            }
            .buttonStyle(PrimaryAction(emphasized: true)).keyboardShortcut(.defaultAction)
        }
    }

    // MARK: Actions

    private var automaticRules: [any TidyRule] {
        TidyEngine.rules.filter {
            tidy.policy.mode(for: $0) == .automatic
                || automatic && worktrees && Self.worktreeRules.contains($0.id)
        }
    }

    static let worktreeRules: Set = ["landed-agent-worktrees", "abandoned-agent-worktrees"]

    /// Detects everything once. Suggested folders are only surveyed here; they're saved when the person finishes.
    private func begin() {
        guard !began else { return }
        began = true
        let home = FileManager.default.homeDirectoryForCurrentUser
        Task { await permissions.refresh() }
        Task {
            let found = await Task.detached(priority: .userInitiated) { Discovery.scan(home: home) }.value
            discovery = found
            useBollard = found.bollard
            var seen = Set<String>()
            folders = (studio.catalog.roots + found.projectFolders).filter {
                seen.insert(Discovery.identity($0)).inserted
            }
            if monitor.options == nil {
                var options = MonitorOptions()
                options.bollard = found.bollard
                monitor.configure(options)
            }
            tidy.refresh(projectFolders: folders)
        }
    }

    private func applyBackground() async {
        if permissions.login != .notFound { await permissions.setLogin(login) }
        if permissions.background != .notFound { await permissions.setBackground(background) }
    }

    private func finish() {
        tidy.acknowledge(automaticRules)
        tidy.update {
            $0.automatic = automatic
            $0.graceHours = grace
            if automatic && worktrees {
                for id in Self.worktreeRules { $0.modes[id] = .automatic }
            }
        }
        var options = monitor.options ?? MonitorOptions()
        options.bollard = useBollard && discovery?.bollard == true
        options.alerts = permissions.notificationsAllowed
        options.menuBar = true
        monitor.configure(options)
        if folders != studio.catalog.roots {
            studio.catalog.configure(folders, github: studio.catalog.connected)
        }
        studio.section = .tidy
        step = 0
        onboarded = true
    }

    private func addFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        guard panel.runModal() == .OK else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        for url in panel.urls where !Discovery.contains(folders, url) {
            guard url.pathComponents.count > 2, !home.pathComponents.starts(with: url.pathComponents) else {
                continue
            }
            folders.append(url)
        }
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
