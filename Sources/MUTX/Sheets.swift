import MUTXCore
import SwiftUI

struct BaseSheet: View {
    @Environment(Studio.self) private var studio
    @Environment(\.dismiss) private var dismiss
    @State private var filter = ""

    private var choices: [Source] {
        (studio.repository?.sources ?? []).filter { source in
            filter.isEmpty || source.name.localizedCaseInsensitiveContains(filter)
                || source.head.hasPrefix(filter)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Choose the base").font(.title2.weight(.semibold))
            Text("Start from a committed version. You can add its local edits separately.").foregroundStyle(
                Ink.muted)
            SearchBox(prompt: "Filter by branch or commit", query: $filter)
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(choices) { source in
                        Button {
                            studio.selectBase(source)
                            dismiss()
                        } label: {
                            HStack {
                                Image(
                                    systemName: source.remote
                                        ? "cloud" : (source.folder == nil ? "arrow.triangle.branch" : "folder")
                                )
                                .foregroundStyle(Ink.muted).frame(width: 19)
                                Text(source.label).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(source.head.shortHash).font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(Ink.muted)
                                if source.id == studio.base?.id {
                                    Image(systemName: "checkmark").foregroundStyle(Ink.orange)
                                }
                            }
                            .padding(9).rowHover(selected: source.id == studio.base?.id)
                        }.buttonStyle(.plain)
                    }
                    if choices.isEmpty { Text("No matching branches").foregroundStyle(Ink.muted).padding() }
                }
            }
            HStack {
                Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.frame(width: 430, height: 395).padding(24)
    }
}

struct FilesSheet: View {
    @Environment(Studio.self) private var studio
    @Environment(\.dismiss) private var dismiss
    let snapshot: Snapshot
    @State private var selection = Set<String>()
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Include new files").font(.title2.weight(.semibold))
            Text(
                "Only the files you select in \(snapshot.source.name) will be added to the preview, checks and exported patch. Leave private files unchecked."
            )
            .lineSpacing(3).foregroundStyle(Ink.muted)
            SearchBox(prompt: "Filter untracked files", query: $query)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if snapshot.untracked.isEmpty {
                        Text("No untracked files").foregroundStyle(Ink.muted).padding(.vertical, 9)
                    }
                    ForEach(
                        snapshot.untracked.filter {
                            query.isEmpty || $0.localizedCaseInsensitiveContains(query)
                        }, id: \.self
                    ) { path in
                        Toggle(
                            isOn: Binding(
                                get: { selection.contains(path) },
                                set: {
                                    if $0 { selection.insert(path) } else { selection.remove(path) }
                                })
                        ) {
                            Text(path).font(.system(size: 12, design: .monospaced)).lineLimit(3).truncationMode(
                                .middle)
                        }.padding(.vertical, 6)
                    }
                }
            }
            HStack {
                Text("\(selection.count) selected").foregroundStyle(Ink.muted)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply") {
                    studio.setEdits(snapshot.id, include: true, files: selection)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }.frame(width: 490, height: 400).padding(24)
            .onAppear { selection = snapshot.input.newFiles }
    }
}

struct ReportSheet: View {
    @Environment(Studio.self) private var studio
    @Environment(\.dismiss) private var dismiss
    @State private var includeCommand = false

    var body: some View {
        let report = studio.preview?.report(evidence: studio.evidence, includeCommand: includeCommand) ?? ""
        VStack(alignment: .leading, spacing: 15) {
            Text("Rehearsal report").font(.title2.weight(.semibold))
            Text("Review the Markdown before sharing. File contents and command output stay out of the report.")
                .foregroundStyle(Ink.muted).lineSpacing(3)
            ScrollView {
                Text(verbatim: report).textSelection(.enabled).font(.system(size: 12, design: .monospaced))
                    .lineSpacing(3).frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }
            .background(Ink.paper, in: .rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Ink.line) }
            HStack {
                if studio.matches { Toggle("Include command", isOn: $includeCommand) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Copy Markdown") {
                    studio.copy(report, message: "Report copied")
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(!studio.canShare)
            }
        }.frame(width: 560, height: 470).padding(25)
    }
}

struct Guide: View {
    @Environment(Studio.self) private var studio
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 10) {
                Brand(size: 27)
                Text(studio.isSample ? "Try Soundcheck" : "Rehearse a merge").font(.title2.weight(.semibold))
            }
            if studio.isSample {
                item(
                    "1", "Compare two edits",
                    "Select levels.sh and switch between the combined diff and the two mix branches. Both change gain in different places."
                )
                item(
                    "2", "Run the check",
                    "Press ⌘↩ and run the sample command. Each input passes alone. Two together push the peak 2 dB over the limit."
                )
                item(
                    "3", "Try another combination",
                    "Open Alternatives to test the rest without each failing branch. For a Git conflict, add mix/soft-voice while mix/vocals is selected."
                )
                Text("Soundcheck is a real temporary Git repository. It disappears when you leave the sample.")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
            } else {
                item(
                    "1", "Find your projects (⌘L)",
                    "Choose folders once. MUTX groups linked worktrees under each project. Optionally connect GitHub to list and clone selected repositories."
                )
                item(
                    "2", "Build the combination",
                    "Choose a base commit. Add local branches, worktrees or remote tracking branches. Drag selected inputs to change the order."
                )
                item(
                    "3", "Review the files",
                    "MUTX uses tracked files on disk, including edits made after staging. Pick new files from a worktree’s menu. Shared files can still merge cleanly."
                )
                item(
                    "4", "Check the result",
                    "Run a trusted command in a fresh copy. On failure you can test the base, individual inputs and pairs. Checks run with your Mac permissions."
                )
                item(
                    "5", "Take it with you",
                    "Copy a Markdown report or export a binary-capable patch relative to the base. MUTX never merges into your branches or pushes code."
                )
            }
            HStack {
                if !studio.isSample {
                    Button("Try a Sample") {
                        dismiss(); studio.open()
                    }.disabled(studio.running)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(28).frame(width: 500)
    }

    private func item(_ number: String, _ title: String, _ body: String) -> some View {
        HStack(alignment: .top, spacing: 13) {
            Text(number).font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(Ink.orange).frame(width: 22, height: 22).background(Ink.selection, in: .circle)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).fontWeight(.semibold)
                Text(body).foregroundStyle(Ink.muted).lineSpacing(3).fixedSize(
                    horizontal: false, vertical: true)
            }
        }
    }
}

struct Preferences: View {
    @Environment(Studio.self) private var studio
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage("codeSize") private var fontSize: Double = 13

    var body: some View {
        @Bindable var studio = studio
        Form {
            Section("Appearance") {
                Picker("Theme", selection: $appearance) {
                    Text("System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }.pickerStyle(.segmented)
                Stepper("Code size     \(Int(fontSize)) pt", value: $fontSize, in: 11...22, step: 1)
            }
            Section("Repositories") {
                Toggle("Refresh when local files change", isOn: $studio.monitorEnabled)
                HStack {
                    Text("Recent repositories")
                    Spacer()
                    Button("Clear List") { studio.clearRecent() }.disabled(studio.recent.isEmpty)
                }
            }
            Text(
                "Local review works offline. Optional GitHub listing and cloning use GitHub CLI. Manage these in File → Manage Workspace. Your check commands can use the network."
            )
            .font(.system(size: 12)).foregroundStyle(Ink.muted).lineSpacing(3)
        }.formStyle(.grouped).frame(width: 465, height: 405)
    }
}
