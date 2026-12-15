import MUTXCore
import SwiftUI

/// The daily destinations stay in view. Less frequent tools also remain in the menu bar and shortcuts.
struct DashboardBar: View {
    @Environment(CleanupSession.self) private var session
    @Environment(Monitor.self) private var monitor
    @Environment(TidyModel.self) private var tidy
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var marker

    private enum Destination: String, CaseIterable {
        case cleanup = "Cleanup", storage = "Storage", activity = "Activity"
    }

    private var selection: Destination? {
        switch session.section {
        case .tidy where tidy.tab == .overview: .cleanup
        case .tidy where tidy.tab == .activity: .activity
        case .storage: .storage
        default: nil
        }
    }

    var body: some View {
        ZStack {
            HStack(spacing: 9) {
                MUTXSignature(size: 26)
                Spacer(minLength: 10)
                if let free = tidy.free, let total = tidy.capacity, total > 0 {
                    Button {
                        session.section = .storage
                    } label: {
                        Text("\(Readout.size(free)) free")
                            .font(.system(size: 12, weight: .medium)).monospacedDigit()
                            .foregroundStyle(free < total / 10 ? Ink.warning : Ink.muted)
                            .padding(.horizontal, 6).frame(height: 27)
                            .contentShape(Rectangle()).rowHover()
                    }
                    .buttonStyle(.plain)
                    .help("\(Readout.size(total - free)) of \(Readout.size(total)) used · Open Storage")
                }
                refresh
                tools
            }
            .padding(.leading, 86).padding(.trailing, 27)
            HStack(spacing: 2) {
                ForEach(Destination.allCases, id: \.self) { item in
                    let active = selection == item
                    Button {
                        switch item {
                        case .cleanup: show(.overview)
                        case .activity: show(.activity)
                        case .storage: session.section = .storage
                        }
                    } label: {
                        Text(item.rawValue)
                            .font(.system(size: 13.5, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? Color.primary : Ink.muted)
                            .padding(.horizontal, 12).frame(height: 34)
                            .overlay(alignment: .bottom) {
                                if active {
                                    SignalCut().fill(Ink.accent).frame(width: 21, height: 3)
                                        .matchedGeometryEffect(id: "destination", in: marker)
                                }
                            }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .padding(3)
            .animation(reduceMotion ? nil : .snappy(duration: 0.22, extraBounce: 0), value: selection)
        }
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

    private var tools: some View {
        Menu {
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
            HStack(spacing: 6) {
                Text("Tools").font(.system(size: 13, weight: .medium))
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(selection == nil ? Ink.orange : Color.primary)
            .padding(.horizontal, 9).frame(height: 28)
            .contentShape(Rectangle()).rowHover()
        }
        .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
        .help("Worktrees, rules, usage, coverage and settings")
    }
}
