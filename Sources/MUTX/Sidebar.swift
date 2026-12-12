import MUTXCore
import SwiftUI

struct Sidebar: View {
    @Environment(Studio.self) private var studio
    let repo: Repository

    var body: some View {
        @Bindable var studio = studio
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                Spacer()
                Brand(size: 18)
                Text("MUTX").font(.system(size: 13, weight: .bold)).tracking(1)
            }
            .padding(.horizontal, 18)
            .frame(height: 48)
            projectMenu
                .padding(.horizontal, 14)
                .padding(.top, 4)
                .padding(.bottom, 22)
            VStack(alignment: .leading, spacing: 7) {
                SectionLabel("Base commit")
                Button {
                    studio.sheet = .selection
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "arrow.triangle.branch").font(.system(size: 13)).foregroundStyle(
                            Ink.muted)
                        Text(studio.base?.name ?? "Select base").fontWeight(.medium)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        if let head = studio.base?.head {
                            Text(head.shortHash).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(
                                Ink.muted)
                        }
                        Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Ink.muted)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .background(.primary.opacity(0.055), in: .rect(cornerRadius: 9))
                    .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.primary.opacity(0.08)) }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Choose the starting commit")
            }.padding(.horizontal, 16)
            HStack {
                SectionLabel("Merge order")
                Spacer()
                if !studio.inputs.isEmpty {
                    Button("Clear") {
                        studio.inputs = []
                        studio.changedSelection()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11)).foregroundStyle(Ink.muted)
                }
            }.padding(.horizontal, 17).padding(.top, 23).padding(.bottom, 5)
            if studio.inputs.isEmpty {
                Text("Select branches below to see how they merge.")
                    .foregroundStyle(Ink.muted).font(.system(size: 12))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 17).padding(
                        .vertical, 7)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(Array(studio.inputs.enumerated()), id: \.element.id) { index, item in
                            ChosenBranch(index: index, input: item)
                        }
                    }.padding(.horizontal, 8)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(CGFloat(studio.inputs.count) * 51, 218))
            }
            Divider().padding(.horizontal, 16).padding(.vertical, 14)
            SearchBox(prompt: "Filter branches", query: $studio.sourceQuery).padding(.horizontal, 15)
            branches
            Divider()
            HStack {
                if studio.isSample {
                    Button {
                        studio.sheet = .guide
                    } label: {
                        Label("Sample guide", systemImage: "questionmark.circle")
                    }.buttonStyle(.plain).foregroundStyle(Ink.muted)
                } else {
                    Button {
                        studio.showWorkspace()
                    } label: {
                        Label("Workspace", systemImage: "square.grid.2x2")
                    }.buttonStyle(.plain).foregroundStyle(Ink.muted).help("Workspace (⌘L)")
                }
                Spacer()
                SettingsLink { Image(systemName: "gearshape").font(.system(size: 14)) }
                    .buttonStyle(.plain).foregroundStyle(Ink.muted).help("Settings")
            }
            .font(.system(size: 12))
            .padding(.horizontal, 18)
            .frame(height: 43)
        }
        .background { Frost() }
        .disabled(studio.running)
    }

    private var projectMenu: some View {
        Menu {
            Button("Workspace") { studio.showWorkspace() }
            Button("Open Repository…") { studio.chooseFolder() }
            if !studio.isSample { Button("Try a Sample") { studio.open() } }
            if !studio.recent.isEmpty {
                Divider()
                ForEach(studio.recent, id: \.self) { path in
                    Button((path as NSString).abbreviatingWithTildeInPath) {
                        studio.open(URL(fileURLWithPath: path, isDirectory: true))
                    }
                }
            }
            Divider()
            if !studio.isSample {
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([repo.folder]) }
            }
            Button("Close Repository") { studio.closeRepository() }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: studio.isSample ? "waveform" : "folder.fill")
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 34, height: 34)
                    .foregroundStyle(studio.isSample ? Color.white : Ink.orange)
                    .background(
                        studio.isSample ? Color(rgb: 0xD94B13) : Ink.selection, in: .rect(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 2) {
                    Text(repo.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Text(
                        studio.isSample
                            ? "Sample repository"
                            : (repo.folder.deletingLastPathComponent().path as NSString)
                                .abbreviatingWithTildeInPath
                    )
                    .font(.system(size: 11)).foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.head)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(
                    Ink.muted)
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 2)
        }
        .menuIndicator(.hidden).menuStyle(.button).buttonStyle(.plain)
        .accessibilityElement(children: .combine).accessibilityLabel("Switch repository, \(repo.name)")
        .help(studio.isSample ? "Switch repository" : repo.folder.path)
    }

    private var branches: some View {
        let selected = Set(studio.inputs.map(\.id))
        let choices = repo.sources.filter { source in
            !selected.contains(source.id) && (source.id != studio.base?.id || source.folder != nil)
                && (studio.sourceQuery.isEmpty
                    || source.name.localizedCaseInsensitiveContains(studio.sourceQuery)
                    || source.head.hasPrefix(studio.sourceQuery))
        }
        let worktrees = choices.filter { $0.folder != nil && $0.id != studio.base?.id }
        let local = choices.filter { !$0.remote && $0.folder == nil }
        let remote = choices.filter(\.remote)
        let baseEdits = choices.filter { $0.id == studio.base?.id }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                group("Other worktrees", worktrees)
                group("Base worktree", baseEdits)
                group("Local branches", local)
                group("Remote tracking", remote)
                if choices.isEmpty {
                    Text(studio.sourceQuery.isEmpty ? "All branches selected" : "No matching branches")
                        .foregroundStyle(Ink.muted).font(.system(size: 12)).padding(12)
                }
                if repo.missingWorktrees > 0 {
                    Text("\(repo.missingWorktrees) unavailable worktrees").font(.caption).foregroundStyle(
                        Ink.muted
                    )
                    .padding(.horizontal, 9).padding(.top, 12)
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 16)
        }
    }

    @ViewBuilder private func group(_ title: String, _ sources: [Source]) -> some View {
        if !sources.isEmpty {
            SectionLabel(title).padding(.leading, 9).padding(.top, 16).padding(.bottom, 5)
            ForEach(sources) { source in
                Button {
                    studio.toggle(source)
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "plus.circle").font(.system(size: 14)).foregroundStyle(Ink.muted)
                        Text(source.id == studio.base?.id ? "Edits on \(source.name)" : source.label)
                            .font(.system(size: 12.5)).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 1)
                        if source.isDetached {
                            Image(systemName: "link.badge.plus").foregroundStyle(Ink.faint)
                        }
                    }.padding(.horizontal, 9).frame(height: 32).rowHover()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add \(source.label)")
                .help(source.folder?.path ?? source.name + " · " + source.head.shortHash)
            }
        }
    }
}

private struct ChosenBranch: View {
    @Environment(Studio.self) private var studio
    let index: Int
    let input: Input
    @State private var targeted = false

    private var snapshot: Snapshot? { studio.preview?.snapshots.first { $0.id == input.id } }
    private var detail: String {
        if !input.edits { return input.source.head.shortHash + " · Commit" }
        guard let snapshot, snapshot.source.head == input.source.head else { return "With local edits" }
        let new = snapshot.untracked.count - input.newFiles.count
        let amount = snapshot.localCount
        let label =
            amount == 0 ? input.source.head.shortHash : "\(amount) local " + (amount == 1 ? "edit" : "edits")
        return new > 0 ? "\(label) · \(new) excluded" : label
    }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                studio.toggle(input.source)
            } label: {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 15)).foregroundStyle(Ink.branch(index))
                    .frame(width: 19, height: 32).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Remove from rehearsal").accessibilityLabel(
                "Remove \(input.source.label)")
            Button {
                studio.focus([index])
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(input.source.label).lineLimit(1).truncationMode(.middle).font(
                        .system(size: 13, weight: .medium))
                    Text(detail).font(.system(size: 11)).lineLimit(1).foregroundStyle(Ink.muted)
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Filter by \(input.source.name). Drag to change merge order.")
            Menu {
                actions
            } label: {
                Image(systemName: "ellipsis").frame(width: 20, height: 25).contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("Branch options").accessibilityLabel("Options for \(input.source.name)")
        }
        .padding(.leading, 7).padding(.trailing, 5).frame(height: 49)
        .rowHover(selected: targeted || (studio.tab == .changes && studio.branchFilter.contains(index)))
        .contextMenu { actions }
        .draggable(input.id)
        .dropDestination(for: String.self) { ids, _ in
            guard let source = studio.inputs.first(where: { $0.id == ids.first })?.source else { return false }
            studio.move(source, to: index)
            return true
        } isTargeted: {
            targeted = $0
        }
    }

    @ViewBuilder private var actions: some View {
        if let folder = input.source.folder {
            Toggle(
                "Include Tracked Edits",
                isOn: Binding(
                    get: { input.edits },
                    set: {
                        studio.setEdits(input.id, include: $0)
                    }))
            if input.edits {
                Button("Choose New Files…") {
                    studio.editID = input.id
                    studio.sheet = .files
                }.disabled(studio.refreshing || snapshot == nil)
            }
            if !studio.isSample {
                Button("Reveal Worktree in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
            }
            Divider()
        }
        Button("Move Earlier") { studio.move(input.source, to: index - 1) }.disabled(index == 0)
        Button("Move Later") { studio.move(input.source, to: index + 1) }.disabled(
            index == studio.inputs.count - 1)
        Button("Copy Commit ID") { studio.copy(input.source.head) }
        Divider()
        Button("Remove from Rehearsal") { studio.toggle(input.source) }
    }
}
