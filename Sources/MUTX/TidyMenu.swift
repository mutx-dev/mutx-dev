import AppKit
import MUTXCore
import SwiftUI

/// Bollard shows what is running; MUTX links to it rather than repeating it.
enum Bollard {
    static let identifier = "com.fortunexbt.bollard"
    static var installed: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) != nil }

    static func open() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    /// "Running: 3 agents · 2 servers", or the project count when Bollard reports neither lane.
    static func running(_ activity: BollardActivity) -> String {
        guard activity.agents + activity.servers > 0 else {
            return "Bollard · \(activity.count) active \(activity.count == 1 ? "project" : "projects")"
        }
        let agents = "\(activity.agents) \(activity.agents == 1 ? "agent" : "agents")"
        let servers = "\(activity.servers) \(activity.servers == 1 ? "server" : "servers")"
        return "Running: \(agents) · \(servers)"
    }
}

/// The menu bar panel: free space, what's ready to tidy, the last and next run, and the biggest findings.
struct StatusPanel: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @Environment(Monitor.self) private var monitor
    @Environment(Studio.self) private var studio
    @Environment(TidyModel.self) private var tidy
    @Environment(Permissions.self) private var permissions

    var body: some View {
        let overview = tidy.overview
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                Brand(size: 18)
                Text("MUTX").font(.system(size: 13, weight: .bold)).tracking(0.7)
                Spacer()
                if tidy.busy || monitor.active {
                    ProgressView().controlSize(.small).frame(width: 30, height: 28)
                } else {
                    ToolButton("Check again", "arrow.clockwise") {
                        tidy.refresh()
                        monitor.refresh()
                    }
                }
                SettingsLink {
                    Image(systemName: "gearshape").font(.system(size: 14, weight: .medium)).frame(
                        width: 30, height: 28)
                }.buttonStyle(.plain).help("Settings")
            }
            space.card()
            if let banner = tidy.banner {
                HStack {
                    Label(banner.text, systemImage: "trash").lineLimit(1)
                    Spacer()
                    Button("Undo") { tidy.undoBanner() }
                }
            }
            VStack(spacing: 0) {
                row(
                    "Ready to tidy",
                    tidy.survey == nil ? "—" : Readout.size(overview.total),
                    detail: overview.automatic > 0 ? "\(Readout.size(overview.automatic)) automatic" : nil
                ) { show(.overview) }
                Divider().opacity(0.5)
                row(
                    "Last tidy",
                    tidy.lastRun.map(TidyFormat.reclaimed) ?? "Never",
                    detail: tidy.lastRun.map { TidyFormat.relative($0.started) }
                ) { show(.activity) }
                Divider().opacity(0.5)
                row(
                    "Next run",
                    tidy.nextRun(scheduled: permissions.background == .enabled),
                    detail: nil
                ) { show(.overview) }
                if let usage = monitor.usage {
                    let today = Calendar.current.startOfDay(for: .now)
                    let tokens = usage.samples.lazy.filter { $0.hour >= today }.reduce(into: TokenCounts()) {
                        $0 += $1.tokens
                    }
                    Divider().opacity(0.5)
                    row("Tokens today", Readout.tokens(tokens.total), detail: nil) { show(.usage) }
                    if let limit = usage.codexLimits.first(where: { $0.isCurrent(at: .now) }) {
                        Divider().opacity(0.5)
                        row(
                            "Codex \(limit.label) limit", Readout.percent(limit.usedPercent, of: 100),
                            detail: "used"
                        ) { show(.usage) }
                    }
                }
            }.card(padding: 6)
            let top = overview.findings.sorted { $0.bytes > $1.bytes }.prefix(3)
            if !top.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Largest").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    ForEach(Array(top)) { finding in
                        HStack(spacing: 8) {
                            Text(finding.title).lineLimit(1).truncationMode(.middle)
                            if let owner = finding.owner {
                                Text(owner).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            Text(Readout.size(finding.bytes)).monospacedDigit()
                        }.font(.system(size: 12))
                    }
                }.padding(.horizontal, 4)
            }
            if Bollard.installed {
                Button {
                    dismiss()
                    Bollard.open()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "waveform.path.ecg").foregroundStyle(Ink.positive)
                        Text(
                            monitor.activity.map { Bollard.running($0) } ?? "Open Bollard to see what’s running"
                        )
                        Spacer()
                        Image(systemName: "arrow.up.forward").font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }.font(.system(size: 12)).padding(.horizontal, 4).contentShape(Rectangle())
                }.buttonStyle(.plain).help("Open Bollard")
            }
            HStack(spacing: 8) {
                Button {
                    Task { await tidy.tidyNow(report: false) }
                } label: {
                    Text(
                        tidy.applying
                            ? "Tidying…"
                            : overview.automatic > 0 ? "Tidy \(Readout.size(overview.automatic))" : "Tidy Now")
                }
                .buttonStyle(PrimaryAction(emphasized: true)).disabled(overview.automatic == 0 || tidy.applying)
                .help("Apply automatic findings now. Each item is re-checked first.")
                Button("Open MUTX") { show(.overview) }.buttonStyle(PrimaryAction()).keyboardShortcut(.return)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.plain).foregroundStyle(.secondary)
                    .keyboardShortcut("q").disabled(tidy.applying || monitor.moving)
            }.padding(.top, 2)
        }
        .padding(14).frame(width: 336)
        .onAppear { tidy.surveyIfDue() }
    }

    private var space: some View {
        let limit = Int64(monitor.options?.freeGB ?? 20) * 1_000_000_000
        let low = (tidy.free ?? .max) < limit
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(tidy.free.map(Readout.size) ?? "—").font(.system(size: 30, weight: .medium)).tracking(-1)
                    .monospacedDigit()
                Text("free").font(.system(size: 14)).foregroundStyle(.secondary)
                Spacer()
                if let capacity = tidy.capacity {
                    Text("of \(Readout.size(capacity))").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            if let free = tidy.free, let capacity = tidy.capacity, capacity > 0 {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.primary.opacity(0.1))
                        Capsule().fill(low ? Ink.orange : Color.primary.opacity(0.55))
                            .frame(width: geo.size.width * max(0, min(1, 1 - Double(free) / Double(capacity))))
                    }
                }.frame(height: 5).accessibilityHidden(true)
            }
            if low {
                Text("Below your \(monitor.options?.freeGB ?? 20) GB warning").font(.system(size: 11))
                    .foregroundStyle(Ink.orange)
            }
        }
    }

    private func row(_ title: String, _ value: String, detail: String?, action: @escaping () -> Void)
        -> some View
    {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                Spacer()
                if let detail { Text(detail).foregroundStyle(.secondary).lineLimit(1) }
                Text(value).monospacedDigit().fontWeight(.medium)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(
                    .tertiary)
            }
            .font(.system(size: 13)).padding(.horizontal, 8).frame(height: 32).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func show(_ tab: TidyTab) {
        tidy.tab = tab
        show(.tidy)
    }

    private func show(_ section: AppSection) {
        dismiss()
        studio.section = section
        openWindow(id: "main")
        NSApp.activate()
    }
}

extension View {
    /// Liquid Glass on macOS 26 and later, a quiet fill before that.
    @ViewBuilder func card(padding: CGFloat = 14) -> some View {
        if #available(macOS 26, *) {
            self.padding(padding).glassEffect(.regular, in: .rect(cornerRadius: 16))
        } else {
            self.padding(padding).background(.primary.opacity(0.05), in: .rect(cornerRadius: 16))
        }
    }
}
