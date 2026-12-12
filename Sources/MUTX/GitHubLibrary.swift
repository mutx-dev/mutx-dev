import MUTXCore
import SwiftUI

struct GitHubLibrary: View {
    @Environment(Studio.self) private var studio
    let catalog: WorkspaceCatalog
    @State private var query = ""
    @State private var filter = Filter.active
    private enum Filter: String, CaseIterable {
        case active = "Active", missing = "To clone", here = "On this Mac", archived = "Archived"
    }

    var body: some View {
        let local = Dictionary(grouping: catalog.projects, by: { $0.githubName?.lowercased() ?? "" })
        let visible = catalog.repositories.filter { repo in
            guard query.isEmpty || repo.fullName.localizedCaseInsensitiveContains(query) else { return false }
            switch filter {
            case .active: return !repo.archived
            case .missing: return !repo.archived && local[repo.id] == nil
            case .here: return local[repo.id] != nil
            case .archived: return repo.archived
            }
        }
        let ready = visible.filter { local[$0.id] == nil }
        let selected = catalog.repositories.filter {
            catalog.cloneChoices.contains($0.id) && local[$0.id] == nil
        }
        let hidden = selected.count - ready.filter { catalog.cloneChoices.contains($0.id) }.count
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("GitHub").font(.system(size: 28, weight: .semibold)).tracking(-0.7)
                Text("\(catalog.repositories.count) repositories").foregroundStyle(Ink.muted)
                Spacer()
                if catalog.fetching {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Refresh") { catalog.fetchGitHub() }.disabled(catalog.cloning)
                }
            }.padding(.top, 24)
            HStack(spacing: 18) {
                SearchBox(prompt: "Filter by owner or repository", query: $query)
                Picker("Filter", selection: $filter) {
                    ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.menu).frame(width: 128)
            }
            if let error = catalog.githubError {
                Spacer()
                Empty(icon: "cloud", title: "GitHub is unavailable", hint: error)
                    .frame(maxWidth: .infinity)
                HStack {
                    Link("Get GitHub CLI ↗", destination: URL(string: "https://cli.github.com/")!)
                    Button("Try Again") { catalog.fetchGitHub() }
                }.frame(maxWidth: .infinity)
                Spacer()
            } else if visible.isEmpty {
                Spacer()
                Empty(
                    icon: "cloud", title: catalog.fetching ? "Reading GitHub…" : "No matching repositories",
                    hint: catalog.fetching
                        ? "Getting the list through GitHub CLI."
                        : "Check the selected filter or refresh after signing in."
                )
                .frame(maxWidth: .infinity)
                Spacer()
            } else {
                HStack {
                    SectionLabel("\(visible.count) shown")
                    Spacer()
                    if !ready.isEmpty {
                        Button("Select \(ready.count) to clone") {
                            catalog.cloneChoices.formUnion(ready.map(\.id))
                        }
                    }
                }.buttonStyle(.plain).font(.callout).disabled(catalog.cloning)
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(visible) { repo in row(repo, local: local[repo.id]?.first) }
                    }
                }
            }
            if let report = catalog.cloneReport {
                HStack(alignment: .top) {
                    ScrollView {
                        Text(report).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 65).scrollBounceBehavior(.basedOnSize)
                    ToolButton("Dismiss clone summary", "xmark") { catalog.cloneReport = nil }
                }.font(.callout)
            }
            Line()
            if let progress = catalog.progress {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(progress).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Stop") { catalog.stopCloning() }
                }.frame(height: 32)
            } else {
                HStack(spacing: 12) {
                    Text(
                        hidden > 0
                            ? "\(hidden) selected outside this filter. Each clone goes in owner/repository."
                            : "Each clone goes into owner/repository inside the folder you choose."
                    )
                    .font(.callout).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if !selected.isEmpty { Button("Clear") { catalog.cloneChoices.removeAll() } }
                    Button("Clone \(selected.count)…") { chooseDestination(for: selected) }
                        .buttonStyle(PrimaryAction(emphasized: true))
                        .disabled(selected.isEmpty || catalog.fetching || catalog.scanning)
                }
            }
        }.padding(.horizontal, 30).padding(.bottom, 18)
    }

    private func row(_ repo: GitHubRepo, local: LocalProject?) -> some View {
        HStack(spacing: 10) {
            if let local {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Ink.positive)
                Text(repo.fullName).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button(local.worktrees.isEmpty ? "Show project" : "Show worktrees") {
                    catalog.selectedID = local.id
                    catalog.onGitHub = false
                }
            } else {
                Toggle(
                    isOn: Binding(
                        get: { catalog.cloneChoices.contains(repo.id) },
                        set: { value in
                            if value {
                                catalog.cloneChoices.insert(repo.id)
                            } else {
                                catalog.cloneChoices.remove(repo.id)
                            }
                        })
                ) {
                    Text(repo.fullName).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.toggleStyle(.checkbox).disabled(catalog.cloning || catalog.fetching)
            }
            if repo.archived { Text("Archived").font(.callout).foregroundStyle(Ink.muted) }
            if repo.isPrivate {
                Image(systemName: "lock").foregroundStyle(Ink.muted).accessibilityLabel("Private")
            }
        }.padding(.horizontal, 10).frame(height: 37).rowHover(
            selected: local == nil && catalog.cloneChoices.contains(repo.id))
    }

    private func chooseDestination(for repositories: [GitHubRepo]) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = catalog.roots.first
        panel.message = "This folder will be added to your workspace. Existing repositories stay untouched."
        panel.prompt = "Clone \(repositories.count) Here"
        if panel.runModal() == .OK, let folder = panel.url {
            catalog.clone(repositories, into: folder)
        }
    }
}
