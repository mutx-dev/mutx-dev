import MUTXCore
import SwiftUI

struct ProjectLibrary: View {
    @Environment(Studio.self) private var studio
    @State private var query = ""
    private var catalog: WorkspaceCatalog { studio.catalog }

    private var results: [LocalProject] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return catalog.projects.filter { project in
            term.isEmpty || project.folder.shortPath.localizedCaseInsensitiveContains(term)
                || project.githubName?.localizedCaseInsensitiveContains(term) == true
                || project.worktrees.contains {
                    $0.branch?.localizedCaseInsensitiveContains(term) == true
                        || $0.folder.shortPath.localizedCaseInsensitiveContains(term)
                }
        }
    }

    var body: some View {
        let projects = results
        let pinned = projects.filter { catalog.pins.contains($0.id) }
        let others = projects.filter { !catalog.pins.contains($0.id) }
        let parallel = others.filter { $0.worktrees.count > 1 }
        let solo = others.filter { $0.worktrees.count <= 1 }
        let duplicates = Set(
            Dictionary(grouping: catalog.projects, by: \.name).filter { $0.value.count > 1 }.keys)
        let active =
            projects.first { $0.id == catalog.selectedID } ?? pinned.first ?? parallel.first ?? solo.first
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 5) {
                    Spacer()
                    Brand(size: 18)
                    Text("MUTX").font(.system(size: 13, weight: .bold)).tracking(1)
                }.frame(height: 48).padding(.horizontal, 18)
                Text("Workspace").font(.system(size: 22, weight: .semibold)).tracking(-0.55)
                    .padding(.horizontal, 18).padding(.top, 5)
                SearchBox(prompt: "Find a project or branch", query: $query)
                    .padding(.horizontal, 15).padding(.vertical, 15)
                    .onChange(of: query) { if !query.isEmpty { catalog.onGitHub = false } }
                if catalog.connected {
                    Button {
                        query = ""; catalog.onGitHub = true
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "cloud").frame(width: 24).foregroundStyle(Ink.muted)
                            Text("GitHub").fontWeight(.medium)
                            Spacer()
                            if catalog.fetching || catalog.cloning {
                                ProgressView().controlSize(.mini)
                            } else {
                                Text("\(catalog.repositories.count)").foregroundStyle(Ink.muted)
                                    .monospacedDigit()
                            }
                        }.padding(.horizontal, 10).frame(height: 36).rowHover(selected: catalog.onGitHub)
                    }
                    .buttonStyle(.plain).padding(.horizontal, 9)
                    Divider().padding(.horizontal, 16).padding(.top, 10)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        group("Pinned", pinned, active, duplicates)
                        group("Multiple worktrees", parallel, active, duplicates)
                        group("Repositories", solo, active, duplicates)
                        if projects.isEmpty && !catalog.scanning {
                            Text(!query.isEmpty ? "No matching projects" : "No local projects yet")
                                .font(.callout).foregroundStyle(Ink.muted).padding(10)
                        }
                    }.padding(.horizontal, 9).padding(.bottom, 12)
                }
                Divider()
                HStack(spacing: 8) {
                    Button {
                        studio.sheet = .setup
                    } label: {
                        Label("Manage workspace", systemImage: "slider.horizontal.3")
                    }.buttonStyle(.plain).disabled(catalog.cloning)
                    Spacer()
                    ToolButton("Open repository (⌘O)", "folder.badge.plus") { studio.chooseFolder() }
                }
                .font(.callout).foregroundStyle(Ink.muted).frame(height: 44).padding(.horizontal, 16)
            }
            .frame(width: 283)
            .background { Frost() }
            Line(vertical: true)
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    if let repo = studio.repository {
                        Button {
                            studio.showingWorkspace = false
                        } label: {
                            Label("Return to \(repo.name)", systemImage: "chevron.left").lineLimit(1)
                        }.buttonStyle(.plain).fontWeight(.medium)
                    }
                    Spacer()
                    if catalog.scanning {
                        ProgressView().controlSize(.small)
                        Text("Finding projects…").foregroundStyle(Ink.muted)
                    } else if !catalog.roots.isEmpty {
                        HStack(spacing: 5) {
                            Circle().fill(catalog.watching ? Ink.positive : Ink.faint).frame(
                                width: 6, height: 6)
                            Text(catalog.watching ? "Live" : "Manual")
                            Text(
                                "· \(catalog.projects.count) \(catalog.projects.count == 1 ? "project" : "projects")"
                            )
                            let total = catalog.projects.reduce(0) { $0 + $1.worktrees.count }
                            Text("· \(total) \(total == 1 ? "worktree" : "worktrees")")
                        }.font(.callout).monospacedDigit().foregroundStyle(Ink.muted)
                            .help(
                                catalog.watching
                                    ? "Watching for new worktrees and projects"
                                    : "Use ⌘R to refresh the workspace")
                    }
                    ToolButton("Refresh (⌘R)", "arrow.clockwise") { catalog.refresh() }
                        .disabled(catalog.scanning || catalog.cloning)
                }.padding(.horizontal, 22).frame(height: 49)
                Line()
                if catalog.onGitHub {
                    GitHubLibrary(catalog: catalog)
                } else if let active {
                    CheckoutList(project: active).id(active.id)
                } else {
                    emptyState
                }
                if let error = catalog.localError {
                    Text(error).font(.callout).foregroundStyle(Ink.negative).padding(10)
                } else if catalog.skipped > 0 && !catalog.onGitHub {
                    Text(
                        "Skipped \(catalog.skipped) unavailable folders or checkouts. Check folder access and linked paths."
                    )
                    .font(.callout).foregroundStyle(Ink.muted).padding(10)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Ink.paper)
        }
    }

    private var emptyState: some View {
        VStack {
            Spacer()
            if catalog.scanning {
                Empty(
                    icon: "folder", title: "Building your workspace",
                    hint: "Reading local Git metadata and grouping linked worktrees.")
            } else if !query.isEmpty {
                Empty(
                    icon: "magnifyingglass", title: "No projects found",
                    hint: "Try a different name, folder or branch.")
                Button("Clear Search") { query = "" }
            } else {
                Empty(
                    icon: "folder.badge.plus", title: "Add your projects",
                    hint: "Choose the folders where you keep your Git repositories."
                )
                Button("Choose Folders…") { studio.sheet = .setup }.buttonStyle(PrimaryAction(emphasized: true))
                    .disabled(catalog.cloning)
            }
            Spacer()
        }.frame(maxWidth: .infinity)
    }

    @ViewBuilder private func group(
        _ title: String, _ projects: [LocalProject], _ active: LocalProject?, _ duplicates: Set<String>
    )
        -> some View
    {
        if !projects.isEmpty {
            SectionLabel(title).padding(.horizontal, 10).padding(.top, 12).padding(.bottom, 5)
            ForEach(projects) { project in
                let duplicate = duplicates.contains(project.name)
                let color = Ink.branch(project.name.utf8.reduce(0) { ($0 + Int($1)) % 6 })
                let selected = !catalog.onGitHub && active?.id == project.id
                Button {
                    catalog.selectedID = project.id
                    catalog.onGitHub = false
                } label: {
                    HStack(spacing: 10) {
                        Text(String(project.name.prefix(1)).uppercased())
                            .font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundStyle(color)
                            .frame(width: 26, height: 26)
                            .background(color.opacity(0.13), in: .rect(cornerRadius: 7))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(project.name).fontWeight(.medium)
                            if duplicate {
                                Text(project.folder.deletingLastPathComponent().shortPath)
                                    .foregroundStyle(Ink.muted).font(.system(size: 11)).truncationMode(.head)
                            }
                        }.lineLimit(1)
                        Spacer(minLength: 3)
                        if project.worktrees.contains(where: { catalog.newCheckouts.contains($0.id) }) {
                            Circle().fill(Ink.accent).frame(width: 6, height: 6).accessibilityLabel(
                                "New worktree")
                        }
                        if project.worktrees.isEmpty {
                            Image(systemName: "hourglass").foregroundStyle(Ink.muted)
                                .accessibilityLabel("Waiting for the first commit")
                        } else {
                            Text("\(project.worktrees.count)").font(.callout.monospacedDigit()).foregroundStyle(
                                Ink.muted)
                        }
                    }.padding(.horizontal, 10).frame(height: duplicate ? 47 : 38).rowHover(selected: selected)
                }.buttonStyle(.plain).help(project.folder.path)
                    .contextMenu {
                        Button(catalog.pins.contains(project.id) ? "Unpin" : "Pin") {
                            catalog.togglePin(project)
                        }
                        Button("Reveal in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([project.folder])
                        }
                        Button("Open Repository") { studio.open(project.folder) }.disabled(
                            project.worktrees.isEmpty)
                    }
            }
        }
    }
}

private struct CheckoutList: View {
    @Environment(Studio.self) private var studio
    let project: LocalProject
    @State private var selection = [LocalCheckout]()
    private var catalog: WorkspaceCatalog { studio.catalog }

    var body: some View {
        let pinned = catalog.pins.contains(project.id)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 6) {
                    if let name = project.githubName {
                        Text(name).font(.callout.weight(.medium)).foregroundStyle(Ink.muted)
                    }
                    Text(project.name).font(.system(size: 30, weight: .semibold)).tracking(-0.8)
                    Text(project.folder.shortPath).font(.callout).foregroundStyle(Ink.muted).textSelection(
                        .enabled
                    )
                    .help(project.folder.path)
                }.lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                ToolButton(
                    pinned ? "Unpin project" : "Pin project", pinned ? "pin.fill" : "pin", active: pinned
                ) {
                    catalog.selectedID = project.id
                    catalog.togglePin(project)
                }
                ToolButton("Reveal project in Finder", "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([project.folder])
                }
            }.padding(.horizontal, 32).padding(.vertical, 26)
            if project.worktrees.isEmpty {
                Spacer()
                Empty(
                    icon: "folder", title: "Waiting for the first commit",
                    hint: catalog.watching
                        ? "Commit a file in this project. Its first worktree will appear here automatically."
                        : "Commit a file in this project, then press ⌘R to refresh."
                ).frame(maxWidth: .infinity)
                Spacer()
            } else {
                checkoutPicker
            }
        }
        .onChange(of: selection) {
            if !selection.isEmpty { catalog.selectedID = project.id }
        }
        .onChange(of: project.worktrees) {
            let removed = selection.filter { !project.worktrees.contains($0) }
            if !removed.isEmpty {
                selection.removeAll { removed.contains($0) }
                studio.notify("A changed worktree was deselected. Review it before rehearsing.")
            }
        }
    }

    @ViewBuilder private var checkoutPicker: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Worktrees").font(.system(size: 16, weight: .semibold))
            Text("\(project.worktrees.count)").monospacedDigit().foregroundStyle(Ink.muted)
            Spacer()
            if !selection.isEmpty {
                Button("Clear") { selection = [] }
            } else if project.worktrees.count > 1 {
                Button("Select linked") { selection = Array(project.worktrees.dropFirst()) }
            }
        }.buttonStyle(.plain).foregroundStyle(.primary).padding(.horizontal, 32).padding(.bottom, 12)
        Line().padding(.horizontal, 32)
        ScrollView {
            LazyVStack(spacing: 3) {
                ForEach(project.worktrees) { checkout in
                    checkoutRow(checkout)
                }
            }.padding(.horizontal, 22).padding(.vertical, 7)
        }
        Line()
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(selection.isEmpty ? "Choose worktrees in merge order" : "\(selection.count) selected")
                    .fontWeight(.medium)
                Text(
                    selection.isEmpty
                        ? "Or open the repository to browse branches."
                        : "You can change the order before running a check."
                )
                .foregroundStyle(Ink.muted).font(.callout)
            }
            Spacer()
            Button {
                catalog.selectedID = project.id
                catalog.markSeen(selection.isEmpty ? project.worktrees : selection)
                studio.open(project.folder, selecting: selection)
            } label: {
                Label(selection.isEmpty ? "Open repository" : "Rehearse", systemImage: "arrow.right")
            }.buttonStyle(PrimaryAction(emphasized: true)).keyboardShortcut(.return, modifiers: [.command])
        }.padding(.horizontal, 30).padding(.vertical, 17)
    }

    private func checkoutRow(_ checkout: LocalCheckout) -> some View {
        let index = selection.firstIndex(of: checkout)
        let path = checkout.id
        return HStack(spacing: 8) {
            Button {
                if let index { selection.remove(at: index) } else { selection.append(checkout) }
            } label: {
                HStack(spacing: 14) {
                    ZStack {
                        if let index {
                            Circle().fill(Ink.branch(index))
                            Text("\(index + 1)").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                        } else {
                            Circle().strokeBorder(Ink.faint.opacity(0.6), lineWidth: 1.2)
                        }
                    }.frame(width: 22, height: 22)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 7) {
                            Text(checkout.branch ?? checkout.folder.lastPathComponent).font(
                                .system(size: 14, weight: .medium)
                            )
                            .lineLimit(1).truncationMode(.middle)
                            if checkout.branch == nil { tag("Detached", Ink.muted) }
                            if catalog.newCheckouts.contains(checkout.id) { tag("New", Ink.orange) }
                        }
                        Text(checkout.folder.shortPath).font(.callout).foregroundStyle(Ink.muted)
                            .lineLimit(1).truncationMode(.head)
                    }
                    Spacer(minLength: 5)
                    if path.contains("/.codex/worktrees/") {
                        tag("Codex", Ink.muted)
                    } else if path.contains("/.claude/worktrees/") {
                        tag("Claude Code", Ink.muted)
                    } else if checkout.id == project.folder.path {
                        tag("Primary", Ink.muted)
                    }
                    Text(checkout.head.shortHash).font(.system(size: 12, design: .monospaced)).foregroundStyle(
                        Ink.muted)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityValue(
                index.map { "Selected, position \($0 + 1)" } ?? "Unselected"
            )
            .help(checkout.folder.path)
            ToolButton("Reveal worktree in Finder", "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([checkout.folder])
            }
        }
        .padding(.horizontal, 11).frame(height: 62).rowHover(selected: index != nil)
    }

    private func tag(_ text: String, _ color: Color) -> some View {
        Text(text).font(.system(size: 10.5, weight: .medium)).foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 3).background(color.opacity(0.11), in: .capsule)
            .fixedSize()
    }
}
