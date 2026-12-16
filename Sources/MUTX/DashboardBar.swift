import MUTXCore
import SwiftUI

/// Cleanup is the app. History and everything else sit behind two buttons, and other views lead back.
struct DashboardBar: View {
    @Environment(CleanupSession.self) private var session
    @Environment(Monitor.self) private var monitor
    @Environment(TidyModel.self) private var tidy

    private var home: Bool { session.section == .tidy && tidy.tab == .overview }

    var body: some View {
        HStack(spacing: 9) {
            Button {
                show(.overview)
            } label: {
                MUTXSignature(size: 26)
            }
            .buttonStyle(.plain).help("Cleanup")
            if !home {
                Button {
                    show(.overview)
                } label: {
                    Label("Cleanup", systemImage: "chevron.left").font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 8).frame(height: 28).contentShape(Rectangle()).rowHover()
                }.buttonStyle(.plain).foregroundStyle(Ink.orange).keyboardShortcut("[", modifiers: .command)
                    .padding(.leading, 10)
            }
            Spacer(minLength: 10)
            if let free = tidy.free, let total = tidy.capacity, total > 0 {
                Text("\(Readout.size(free)) free")
                    .font(.system(size: 12, weight: .medium)).monospacedDigit()
                    .foregroundStyle(free < total / 10 ? Ink.warning : Ink.muted)
                    .padding(.horizontal, 6)
                    .help("\(Readout.size(total - free)) of \(Readout.size(total)) used")
            }
            refresh
            ToolButton("History", "clock.arrow.circlepath") { show(.activity) }
            more
        }
        .padding(.leading, 86).padding(.trailing, 27)
        .frame(height: 65)
    }

    private func show(_ tab: TidyTab) {
        tidy.tab = tab
        session.section = .tidy
    }

    @ViewBuilder private var refresh: some View {
        let isTidy = session.section == .tidy
        let isUsage = session.section == .usage
        let busy =
            isTidy
            ? (tidy.tab == .coverage ? tidy.measuringCoverage : tidy.busy)
            : (isUsage ? monitor.readingUsage : monitor.active)
        let first = isTidy && tidy.tab == .overview && tidy.survey == nil
        if busy && !first {
            ProgressView().controlSize(.small).frame(width: 30, height: 28)
                .help((isTidy ? tidy.phase : monitor.phase) ?? "Working")
        } else if !isUsage || monitor.options?.usage == true {
            ToolButton(refreshLabel, "arrow.clockwise") {
                if isTidy {
                    tidy.refreshTab()
                } else if isUsage {
                    monitor.refreshUsage()
                } else {
                    monitor.refresh()
                }
            }.disabled(busy)
        }
    }

    private var refreshLabel: String {
        if session.section == .tidy && tidy.hasCurrentScope, let date = tidy.survey?.date {
            return "Refresh (⌘R) · Last scan \(TidyFormat.relative(date))"
        }
        return "Refresh (⌘R)"
    }

    private var more: some View {
        Menu {
            Button {
                session.section = .storage
            } label: {
                Label("Storage", systemImage: "internaldrive")
            }
            Button {
                show(.worktrees)
            } label: {
                Label("Worktrees", systemImage: "arrow.triangle.branch")
            }
            Button {
                show(.rules)
            } label: {
                Label("Rules & Automation", systemImage: "slider.horizontal.3")
            }
            Button {
                session.section = .usage
            } label: {
                Label("Usage", systemImage: "chart.bar.xaxis")
            }
            Button {
                show(.coverage)
            } label: {
                Label("Coverage", systemImage: "chart.pie")
            }
            if Bollard.installed {
                Button {
                    Bollard.open()
                } label: {
                    Label(Bollard.label(monitor.activity), systemImage: "waveform.path.ecg")
                }
            }
            Divider()
            SettingsLink { Label("Settings…", systemImage: "gearshape") }
        } label: {
            Image(systemName: "ellipsis.circle").font(.system(size: 15, weight: .medium))
                .foregroundStyle(Ink.muted).frame(width: 30, height: 28).contentShape(Rectangle()).rowHover()
        }
        .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
        .help("Storage, worktrees, rules, usage, coverage and settings")
    }
}
