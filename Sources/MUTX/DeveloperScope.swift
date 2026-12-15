import AppKit
import MUTXCore
import SwiftUI

struct DeveloperScope: View {
    @Environment(CleanupSession.self) private var session
    @Binding var folders: [URL]
    let inventory: DeveloperInventory?
    let verification: DeveloperInventory.Verification
    @Binding var verifying: Bool
    @Binding var personal: Bool
    @State private var choosing = false
    private var roots: [URL] { session.roots + folders }
    private var scopeTitle: String {
        switch roots.count {
        case 0: "Choose a developer folder"
        case 1: roots[0].shortPath
        default: "\(roots.count) developer folders"
        }
    }

    var body: some View {
        HStack(spacing: 17) {
            Button {
                choosing = true
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "folder")
                    Text(scopeTitle).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                }
            }
            .help(roots.isEmpty ? "Add folders to this scan" : roots.map(\.shortPath).joined(separator: "\n"))
            .popover(isPresented: $choosing, arrowEdge: .bottom) {
                FolderScope(folders: $folders, existing: session.roots)
            }
            if let inventory, !inventory.repositories.isEmpty {
                let verified = verification.verified.count
                Divider().frame(height: 13)
                Button(
                    verified > 0
                        ? "\(verified) verified · Details…" : "Verify projects on GitHub…"
                ) {
                    verifying = true
                }.help("Choose projects to compare with GitHub")
            }
            Spacer(minLength: 10)
            Button {
                personal = true
            } label: {
                Label("Apps, files & iCloud…", systemImage: "internaldrive")
            }
            .help(
                "Review apps, large files, possible copies and AI storage separately. They stay out of developer cleanup."
            )
        }
        .buttonStyle(.plain)
        .font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.muted)
        .frame(minHeight: 24).padding(.horizontal, 4)
    }
}

private struct FolderScope: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var folders: [URL]
    let existing: [URL]
    @State private var draft = [URL]()
    @State private var warning: String?
    private var suggested: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(
            path: "Developer", directoryHint: .isDirectory)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Developer folders").font(.system(size: 16, weight: .semibold))
            Text(
                "Add folders for this scan only. Manage saved folders in Settings → General."
            )
            .fixedSize(horizontal: false, vertical: true).foregroundStyle(Ink.muted)
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(existing + draft, id: \.path) { url in
                        HStack(spacing: 6) {
                            Image(systemName: "folder")
                            Text(url.shortPath).lineLimit(1).truncationMode(.middle).help(url.path)
                            Spacer()
                            if draft.contains(url) {
                                ToolButton("Remove from scan", "minus.circle") { draft.removeAll { $0 == url } }
                            } else {
                                Text("Saved").font(.caption).foregroundStyle(Ink.muted)
                            }
                        }.frame(height: 28)
                    }
                }
            }.frame(height: CGFloat(min(6, existing.count + draft.count)) * 31)
            if let warning { Text(warning).font(.caption).foregroundStyle(Ink.warning) }
            HStack(spacing: 9) {
                if FileManager.default.fileExists(atPath: suggested.path),
                    !(existing + draft).contains(where: { $0.path == suggested.path })
                {
                    Button("Add ~/Developer") { add(suggested) }
                }
                Button("Other folders…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.allowsMultipleSelection = true
                    panel.prompt = "Add to scan"
                    if panel.runModal() == .OK { for url in panel.urls { add(url) } }
                }
                Spacer()
                Button("Done") {
                    folders = draft; dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(18).frame(width: 388).onAppear { draft = folders }
    }

    private func add(_ url: URL) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let actual = url.resolvingSymlinksInPath().standardizedFileURL
        guard actual.path != "/", !home.path.hasPrefix(actual.path + "/"), home.path != actual.path,
            !TidyPolicy().protects(actual, checkingMarkers: false)
        else {
            warning = "Choose a project folder outside protected locations."
            return
        }
        if !(existing + draft).contains(where: { $0.path == actual.path }) { draft.append(actual) }
    }
}

struct ProjectVerification: View {
    @Environment(TidyModel.self) private var tidy
    @Environment(\.dismiss) private var dismiss
    let inventory: DeveloperInventory
    let initial: DeveloperInventory.Verification
    let accept: (DeveloperInventory.Verification) async -> Void
    @State private var selected = Set<URL>()
    @State private var result: DeveloperInventory.Verification?
    @State private var running = false
    @State private var count = 0
    @State private var query = ""
    @State private var job: Task<Void, Never>?

    private var filtered: [URL] {
        inventory.repositories.filter { query.isEmpty || $0.path.localizedStandardContains(query) }
    }

    var body: some View {
        let displayed = filtered
        let checked = result ?? initial
        let verified = Dictionary(
            checked.verified.compactMap { item in
                item.finding.url.map { ($0.path, item.finding) }
            }, uniquingKeysWith: { first, _ in first })
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 11) {
                CleanupIcon(name: "checkmark.shield", size: 31)
                Text("Verify whole projects").font(.system(size: 21, weight: .semibold)).tracking(-0.4)
            }
            Text(
                "Compare local branches and tags with GitHub. MUTX never uploads files or runs tests. Projects with local changes, .env files or unverified history stay here."
            )
            .foregroundStyle(Ink.muted).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            HStack {
                SearchBox(prompt: "Filter by project or path", query: $query).frame(maxWidth: 290)
                Spacer()
                Button("Select visible") { selected.formUnion(displayed) }.disabled(displayed.isEmpty)
                Button("Clear") { selected = [] }.disabled(selected.isEmpty)
            }.disabled(running)
            Line()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if displayed.isEmpty {
                        Empty(
                            icon: "magnifyingglass", title: "No matching projects",
                            hint: "Try a different name or clear the filter to see every project."
                        ).frame(maxWidth: .infinity, minHeight: 175)
                    }
                    ForEach(displayed, id: \.path) { folder in
                        HStack(spacing: 12) {
                            ReviewCheckbox(
                                title: folder.lastPathComponent,
                                isOn: Binding(
                                    get: { selected.contains(folder) },
                                    set: { if $0 { selected.insert(folder) } else { selected.remove(folder) } }
                                )
                            ).disabled(running)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(folder.lastPathComponent).fontWeight(.medium)
                                Text(folder.shortPath).foregroundStyle(Ink.muted).font(.system(size: 12))
                                    .lineLimit(1).truncationMode(.middle).help(folder.path)
                                if let finding = verified[folder.path] {
                                    Text(finding.detail).foregroundStyle(Ink.positive).font(.system(size: 12))
                                } else if let reason = checked.kept[folder] {
                                    Text("Kept · \(reason)").foregroundStyle(Ink.warning).font(
                                        .system(size: 12))
                                }
                            }.fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            ToolButton("Reveal in Finder", "folder") {
                                NSWorkspace.shared.activateFileViewerSelecting([folder])
                            }
                        }.padding(.vertical, 9)
                        Line()
                    }
                }
            }
            HStack(spacing: 12) {
                if running {
                    ProgressView().controlSize(.small)
                    Text("Checking \(count) of \(selected.count)…").monospacedDigit()
                } else if result != nil || !checked.verified.isEmpty || !checked.kept.isEmpty {
                    Text("\(verified.count) verified · \(checked.kept.count) kept").foregroundStyle(Ink.muted)
                } else {
                    Text("Verification only. Nothing moves.").foregroundStyle(Ink.muted)
                }
                Spacer()
                Button(running ? "Stop" : "Cancel") {
                    job?.cancel(); dismiss()
                }.keyboardShortcut(.cancelAction)
                Button(selected.isEmpty ? "Verify on GitHub" : "Verify \(selected.count) on GitHub") { start() }
                    .disabled(running || selected.isEmpty)
                if let result {
                    Button("Update preview") {
                        job = Task {
                            await accept(result); dismiss()
                        }
                    }.buttonStyle(PrimaryAction(emphasized: true)).disabled(running)
                }
            }
        }
        .padding(24).frame(width: 740, height: 548)
        .background(Ink.dashboard)
        .onDisappear { job?.cancel() }
        .onChange(of: selected) { result = nil }
        .interactiveDismissDisabled(running)
    }

    private func start() {
        let targets = Array(selected)
        count = 0
        running = true
        result = nil
        job = Task {
            let context = await tidy.actions.context(tidy.bollard(), tidy.projectFolders())
            guard !Task.isCancelled else { return }
            let progress: @MainActor @Sendable (Int) -> Void = { count = $0 }
            let proof = await inventory.verify(targets, in: context) { n in await progress(n) }
            guard !Task.isCancelled else { return }
            result = proof
            running = false
        }
    }
}
