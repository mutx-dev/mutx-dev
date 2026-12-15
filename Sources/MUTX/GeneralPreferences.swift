import AppKit
import SwiftUI

struct GeneralPreferences: View {
    @Environment(CleanupSession.self) private var session
    @Environment(TidyModel.self) private var tidy
    @AppStorage("appearance") private var appearance = "system"
    @State private var removal: Exclusion?
    @State private var warning: String?

    private struct Exclusion: Identifiable {
        let url: URL
        let isPin: Bool
        var id: String { url.path }
    }

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Theme", selection: $appearance) {
                    Text("System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }.pickerStyle(.segmented)
            }
            Section {
                ForEach(session.roots, id: \.path) { url in
                    folderRow(url, icon: "folder", action: "Remove from cleanup") {
                        session.setRoots(session.roots.filter { $0 != url })
                    }
                }
                Button("Add folders…") { chooseFolders(keeping: false) }
                if let warning { Text(warning).font(.callout).foregroundStyle(Ink.warning) }
            } header: {
                Text("Developer folders")
            } footer: {
                Text("MUTX looks here for unused builds, dependencies and worktrees.")
            }.disabled(tidy.applying)
            Section {
                ForEach(session.pinnedFolders, id: \.path) { url in
                    folderRow(url, icon: "pin", action: "Unpin") {
                        removal = Exclusion(url: url, isPin: true)
                    }
                }
                ForEach(tidy.policy.protected, id: \.self) { path in
                    let url = URL(filePath: path)
                    folderRow(url, icon: "lock", action: "Stop protecting") {
                        removal = Exclusion(url: url, isPin: false)
                    }
                }
                Button("Protect a folder…") { chooseFolders(keeping: true) }
            } header: {
                Text("Keep in place")
            } footer: {
                Text(
                    session.pinnedFolders.isEmpty
                        ? "Protected folders stay out of cleanup."
                        : "Locks protect folders from all cleanup. Pins exclude projects from Sweep, Deep and MOAB."
                )
            }.disabled(tidy.applying || tidy.policyProblem != nil)
        }
        .formStyle(.grouped)
        .alert(item: $removal) { item in
            Alert(
                title: Text(item.isPin ? "Unpin this folder?" : "Stop protecting this folder?"),
                message: Text("\(item.url.shortPath) may appear in future cleanup scans."),
                primaryButton: .destructive(Text(item.isPin ? "Unpin" : "Stop Protecting")) {
                    if item.isPin { session.unpin(item.url) } else { tidy.unprotect(item.url.path) }
                }, secondaryButton: .cancel())
        }
    }

    private func folderRow(_ folder: URL, icon: String, action: String, remove: @escaping () -> Void)
        -> some View
    {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(Ink.muted).frame(width: 17)
            Text(folder.shortPath).lineLimit(1).truncationMode(.middle).help(folder.path)
            Spacer()
            ToolButton("\(action) · \(folder.lastPathComponent)", "minus.circle", action: remove)
        }
    }

    private func chooseFolders(keeping: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = keeping ? "Protect" : "Add"
        guard panel.runModal() == .OK else { return }
        warning = nil
        if keeping {
            for url in panel.urls { tidy.protect(url.path) }
        } else {
            let folders = panel.urls.filter(Discovery.canAdd)
            if folders.count != panel.urls.count {
                warning = "Choose individual developer folders instead of an entire home or drive."
            }
            session.setRoots(session.roots + folders)
        }
    }
}
