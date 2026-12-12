import MUTXCore
import SwiftUI

struct WorkspaceSetup: View {
    @Environment(Studio.self) private var studio
    let catalog: WorkspaceCatalog
    @State private var folders: [URL]
    @State private var selected: Set<String>
    @State private var github: Bool

    init(catalog: WorkspaceCatalog) {
        self.catalog = catalog
        let home = FileManager.default.homeDirectoryForCurrentUser
        let choices = [
            ["Developer/Code/Repos", "Developer/Projects", "Developer"], ["Projects"], ["Code"], ["Repos"],
            ["src"], [".codex/worktrees"], [".claude/worktrees"],
        ].compactMap { group in
            group.lazy.map { home.appendingPathComponent($0, isDirectory: true) }.first { url in
                var directory: ObjCBool = false
                return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory)
                    && directory.boolValue
            }
        }
        let paths = Set(catalog.roots.map(\.path))
        _folders = State(initialValue: catalog.roots + choices.filter { !paths.contains($0.path) })
        _selected = State(initialValue: paths)
        _github = State(initialValue: catalog.connected)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 7) {
                Text(catalog.configured ? "Manage workspace" : "Where do you keep your code?")
                    .font(.system(size: 21, weight: .semibold)).tracking(-0.45)
                Text(
                    "Choose your project folders. MUTX finds Git repositories inside them and follows linked worktrees, even in other folders."
                )
                .foregroundStyle(Ink.muted).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                SectionLabel("On this Mac")
                Spacer()
                Button("Add Folders…") { chooseFolders() }
            }
            ScrollView {
                VStack(spacing: 2) {
                    if folders.isEmpty {
                        Button {
                            chooseFolders()
                        } label: {
                            Label("Choose a folder to search", systemImage: "folder.badge.plus")
                                .frame(maxWidth: .infinity, minHeight: 65)
                        }.buttonStyle(.plain)
                    }
                    ForEach(folders, id: \.path) { url in
                        Toggle(
                            isOn: Binding(
                                get: { selected.contains(url.path) },
                                set: { value in
                                    if value { selected.insert(url.path) } else { selected.remove(url.path) }
                                })
                        ) {
                            HStack(spacing: 8) {
                                Image(systemName: "folder.fill").foregroundStyle(Ink.faint)
                                Text(url.shortPath).lineLimit(1).truncationMode(.middle).help(url.path)
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }
                        .toggleStyle(.checkbox).padding(.horizontal, 10).frame(height: 32).rowHover()
                    }
                }.padding(5)
            }
            .frame(height: min(147, max(78, CGFloat(folders.count) * 34 + 10)))
            .scrollBounceBehavior(.basedOnSize)
            .background(Ink.well, in: .rect(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Include GitHub repositories", isOn: $github).fontWeight(.medium)
                Text(
                    "Use the signed-in GitHub CLI to list repositories on GitHub.com at launch and every 15 minutes. You choose which ones to clone."
                )
                .font(.callout).foregroundStyle(Ink.muted)
                if github {
                    HStack {
                        Text(
                            GitHub.installed
                                ? "To sign in, run gh auth login in Terminal."
                                : "Install GitHub CLI, then run gh auth login."
                        )
                        .foregroundStyle(Ink.muted).textSelection(.enabled)
                        Link("GitHub CLI ↗", destination: URL(string: "https://cli.github.com/")!)
                    }.font(.callout)
                }
            }.fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                if catalog.configured {
                    Button("Clear Workspace") {
                        catalog.configure([], github: false)
                        studio.showingWorkspace = false
                        studio.sheet = nil
                    }
                    .buttonStyle(.plain).foregroundStyle(Ink.muted)
                    .help("Forget folders, pins and GitHub access in MUTX. Keep all files on disk.")
                }
                Spacer()
                Button("Cancel") { studio.sheet = nil }.keyboardShortcut(.cancelAction)
                Button(catalog.configured ? "Save Changes" : "Build Workspace") {
                    catalog.configure(folders.filter { selected.contains($0.path) }, github: github)
                    studio.showingWorkspace = true
                    studio.sheet = nil
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selected.isEmpty && !github)
            }
        }
        .padding(25).frame(width: 520).background(Ink.paper)
    }

    private func chooseFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add Folders"
        panel.message = "Choose one or more folders containing your projects."
        if panel.runModal() == .OK {
            for url in panel.urls {
                let folder = url.standardizedFileURL.resolvingSymlinksInPath()
                if !folders.contains(where: { $0.path == folder.path }) { folders.append(folder) }
                selected.insert(folder.path)
            }
        }
    }
}

extension URL {
    var shortPath: String { (path as NSString).abbreviatingWithTildeInPath }
}
