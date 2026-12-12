import MUTXCore
import SwiftUI

struct WorkspaceView: View {
    @Environment(Studio.self) private var studio
    @State private var collapsed = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Line()
            if let error = studio.previewError {
                Spacer()
                Empty(icon: "exclamationmark.triangle", title: "Preview unavailable", hint: error)
                HStack {
                    Button("Refresh") { studio.refresh() }
                    if studio.inputs.contains(where: { !$0.newFiles.isEmpty }) {
                        Button("Clear New File Selections") {
                            for index in studio.inputs.indices { studio.inputs[index].newFiles = [] }
                            studio.changedSelection()
                        }
                    }
                }
                Spacer()
            } else if studio.inputs.isEmpty {
                Spacer()
                Empty(
                    icon: "arrow.triangle.merge", title: "Choose branches to combine",
                    hint:
                        "Add a branch or worktree from the sidebar. MUTX starts from the base commit and previews your selection in order."
                )
                Button("Choose Base…") { studio.sheet = .selection }
                Spacer()
            } else if let preview = studio.preview {
                if !collapsed {
                    Diagram(preview: preview)
                    Line()
                }
                navigation(preview)
                Line()
                if studio.tab == .changes {
                    Changes(preview: preview)
                } else {
                    CheckView(preview: preview)
                }
            } else {
                Spacer()
                ProgressView().controlSize(.small)
                Text("Combining changes…").foregroundStyle(Ink.muted).padding(.top, 9)
                Spacer()
            }
            Line()
            status
        }.background(Ink.paper)
    }

    private var header: some View {
        HStack(spacing: 9) {
            Text("Rehearsal").font(.system(size: 15, weight: .semibold))
            if studio.refreshing {
                ProgressView().controlSize(.mini)
            }
            Spacer(minLength: 10)
            ToolButton("Refresh (⌘R)", "arrow.clockwise") { studio.refresh() }
                .disabled(studio.refreshing || studio.running)
            ToolButton("Export patch (⌘E)", "square.and.arrow.up") { studio.exportPatch() }
                .disabled(!studio.canCheck || studio.preview?.changes.isEmpty != false)
            Divider().frame(height: 17).padding(.horizontal, 2)
            Button {
                studio.sheet = .report
            } label: {
                Label("Copy report", systemImage: "doc.on.doc").font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 7).frame(height: 32).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Preview and copy a Markdown report (⇧⌘C)")
            .disabled(!studio.canShare)
            if studio.running {
                Button {
                    studio.stop()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }.buttonStyle(PrimaryAction()).help("Stop check (⌘.)")
            } else {
                Button {
                    studio.sheet = .command
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "play.fill").font(.system(size: 11))
                        Text("Run check")
                    }
                }
                .buttonStyle(PrimaryAction(emphasized: true)).disabled(!studio.canCheck).help("Run check (⌘↩)")
            }
        }
        .padding(.leading, 22).padding(.trailing, 17)
        .frame(height: 55)
    }

    private func navigation(_ preview: MUTXCore.Preview) -> some View {
        HStack(spacing: 21) {
            tab(.changes, "Changes", icon: "doc.text", amount: "\(preview.files.count)")
            tab(.checks, "Checks", icon: "terminal", amount: nil)
            Spacer()
            if preview.shared > 0 {
                Button {
                    studio.tab = .changes
                    studio.selectedContributor = nil
                    studio.sharedOnly.toggle()
                } label: {
                    Label(
                        "\(preview.shared) shared " + (preview.shared == 1 ? "file" : "files"),
                        systemImage: "square.on.square"
                    )
                    .font(.system(size: 12)).foregroundStyle(studio.sharedOnly ? Ink.orange : Ink.muted)
                }.buttonStyle(.plain).help("Filter by shared paths")
            }
            ToolButton(collapsed ? "Show diagram" : "Hide diagram", collapsed ? "chevron.down" : "chevron.up") {
                collapsed.toggle()
            }
        }
        .padding(.leading, 22).padding(.trailing, 12).frame(height: 42)
    }

    private func tab(_ tab: Tab, _ title: String, icon: String, amount: String?) -> some View {
        let active = tab == studio.tab
        return Button {
            studio.tab = tab
        } label: {
            HStack(spacing: 7) {
                Image(systemName: icon)
                Text(title).fontWeight(.medium)
                if let amount {
                    Text(amount).font(.system(size: 11, weight: .medium)).monospacedDigit()
                        .padding(.horizontal, 5).frame(height: 17).background(
                            Ink.well, in: .rect(cornerRadius: 5))
                } else if studio.running || (studio.confirming && studio.evidence != nil) {
                    ProgressView().controlSize(.mini)
                } else if let evidence = studio.evidence {
                    let historic = !studio.matches || studio.interruption != nil
                    Image(
                        systemName: historic
                            ? "clock"
                            : (evidence.combined.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                    )
                    .foregroundStyle(
                        historic ? Ink.warning : (evidence.combined.passed ? Ink.positive : Ink.negative))
                }
            }
            .font(.system(size: 13))
            .foregroundStyle(active ? Color.primary : Ink.muted)
            .frame(height: 42)
            .overlay(alignment: .bottom) {
                if active { Capsule().fill(Ink.accent).frame(height: 2) }
            }
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
    }

    private var status: some View {
        HStack(spacing: 8) {
            Image(systemName: studio.watching ? "waveform.path.ecg" : "pause.circle")
            Text(
                studio.refreshing || studio.requiresRefresh
                    ? "Updating preview…" : (studio.watching ? "Watching local files" : "Manual refresh"))
            if let preview = studio.preview, studio.previewError == nil, !studio.inputs.isEmpty {
                if let source = preview.snapshots.first(where: { $0.untracked.count > $0.input.newFiles.count })
                {
                    Text("·")
                    Button("\(preview.omitted) new " + (preview.omitted == 1 ? "file" : "files") + " excluded")
                    {
                        studio.editID = source.id
                        studio.sheet = .files
                    }.buttonStyle(.plain).foregroundStyle(Ink.orange).disabled(
                        studio.running || studio.refreshing)
                }
                Spacer()
                if studio.running {
                    Text("Check in progress")
                } else if studio.confirming, studio.evidence != nil {
                    Text("Confirming result…")
                } else if let note = studio.interruption, studio.matches {
                    Text(note).foregroundStyle(Ink.warning)
                } else if studio.matches, let check = studio.evidence?.combined {
                    Text(check.passed ? "Check passed" : "Combined check failed").foregroundStyle(
                        check.passed ? Ink.positive : Ink.negative)
                } else if studio.evidence != nil {
                    Text("Result out of date").foregroundStyle(Ink.warning)
                } else if preview.merge.isClean {
                    Text("No check run")
                }
            } else {
                Spacer()
            }
        }
        .font(.system(size: 11.5)).foregroundStyle(Ink.muted)
        .padding(.horizontal, 17)
        .frame(height: 32).background(Ink.panel)
    }
}
