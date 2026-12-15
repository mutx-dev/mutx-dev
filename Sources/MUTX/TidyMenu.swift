import AppKit
import MUTXCore
import SwiftUI

/// Workload details live in Bollard. Here, show the folders it flagged for cleanup to skip.
enum Bollard {
    static let identifier = "com.fortunexbt.bollard"
    static var installed: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) != nil }

    static func open() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    static func label(_ activity: BollardActivity?) -> String {
        guard let activity, activity.count > 0 else { return "Open Bollard" }
        return "Bollard · \(activity.count) active \(activity.count == 1 ? "folder" : "folders")"
    }
}

/// The menu bar panel: free space, what's ready to tidy, the last and next run, and the biggest findings.
struct StatusPanel: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @Environment(Monitor.self) private var monitor
    @Environment(CleanupSession.self) private var session
    @Environment(TidyModel.self) private var tidy
    @Environment(Permissions.self) private var permissions
    @State private var details = false

    var body: some View {
        let overview = tidy.overview
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                MUTXSignature(size: 20)
                Spacer()
                if tidy.busy || monitor.active {
                    ProgressView().controlSize(.small).frame(width: 30, height: 28)
                } else {
                    ToolButton("Refresh free space", "arrow.clockwise") {
                        tidy.sampleSpace()
                        tidy.surveyIfDue()
                    }
                }
                SettingsLink {
                    Image(systemName: "gearshape").font(.system(size: 14, weight: .medium)).frame(
                        width: 30, height: 28)
                }.buttonStyle(.plain).help("Settings")
            }
            space.padding(.horizontal, 4).padding(.vertical, 4)
            if let banner = tidy.banner {
                HStack {
                    Label(banner.text, systemImage: "trash").lineLimit(1)
                    Spacer()
                    Button("Undo") { tidy.undoBanner() }
                }
            }
            VStack(spacing: 0) {
                row(
                    "Last scan",
                    tidy.survey == nil ? "—" : Readout.size(overview.total),
                    detail: tidy.policy.automatic && overview.automatic > 0
                        ? "\(Readout.size(overview.automatic)) automatic" : nil
                ) { show(.overview) }
                Divider().opacity(0.5)
                row(
                    "Activity",
                    tidy.lastRun.map(TidyFormat.reclaimed) ?? "No runs",
                    detail: tidy.lastRun.map { TidyFormat.relative($0.started) }
                ) { show(.activity) }
            }.padding(.horizontal, 3)
            DisclosureGroup("More details", isExpanded: $details) {
                VStack(spacing: 10) {
                    VStack(spacing: 0) {
                        row(
                            "Next run",
                            tidy.nextRun(scheduled: permissions.background == .enabled),
                            detail: nil
                        ) { show(TidyTab.rules) }
                        if monitor.options?.usage == true, let usage = monitor.usage {
                            let today = Calendar.current.startOfDay(for: .now)
                            let tokens = usage.samples.lazy.filter { $0.hour >= today }.reduce(
                                into: TokenCounts()
                            ) {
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
                    }
                    let top = overview.findings.sorted { $0.bytes > $1.bytes }.prefix(3)
                    if !top.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Largest").font(.system(size: 11, weight: .semibold)).foregroundStyle(
                                .secondary)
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
                                Text(Bollard.label(monitor.activity))
                                Spacer()
                                Image(systemName: "arrow.up.forward").font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }.font(.system(size: 12)).padding(.horizontal, 4).contentShape(Rectangle())
                        }.buttonStyle(.plain).help("Open Bollard")
                    }
                }
            }.font(.system(size: 12)).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("Open Cleanup") {
                    tidy.intensity = .sweep
                    show(.overview)
                }.buttonStyle(PrimaryAction(emphasized: true)).keyboardShortcut(.return)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.plain).foregroundStyle(.secondary)
                    .keyboardShortcut("q").disabled(tidy.applying || monitor.moving)
            }.padding(.top, 2)
        }
        .padding(16).frame(width: 336).background(Ink.dashboard).tint(Ink.orange)
        .onAppear {
            tidy.sampleSpace(); tidy.surveyIfDue(); monitor.refreshIfDue(automatically: true)
        }
    }

    private var space: some View {
        let limit = Int64(monitor.options?.freeGB ?? 20) * 1_000_000_000
        let low = (tidy.free ?? .max) < limit
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(tidy.free.map(Readout.size) ?? "—").font(.system(size: 30, weight: .semibold)).tracking(
                    -1.15
                )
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
                        Capsule().fill(low ? Ink.negative : Ink.accent)
                            .frame(width: geo.size.width * max(0, min(1, Double(free) / Double(capacity))))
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
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let detail {
                        Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                Text(value).monospacedDigit().fontWeight(.medium).lineLimit(1).layoutPriority(1)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(
                    .tertiary)
            }
            .font(.system(size: 13)).padding(.horizontal, 8).frame(minHeight: detail == nil ? 32 : 46)
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func show(_ tab: TidyTab) {
        tidy.tab = tab
        show(.tidy)
    }

    private func show(_ section: AppSection) {
        dismiss()
        session.section = section
        openWindow(id: "main")
        NSApp.activate()
    }
}
