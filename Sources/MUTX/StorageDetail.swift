import MUTXCore
import QuickLook
import SwiftUI

struct StorageDetail: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(Monitor.self) private var monitor
    let row: StorageRow
    @State private var builds = false
    @State private var reviewing = false
    @State private var selected: InventoryItem?

    var body: some View {
        let summary = row.summary
        let entries = builds ? summary.buildGroups : summary.children
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text(row.location.name).font(.system(size: 23, weight: .semibold)).lineLimit(1)
                Spacer()
                Text(Readout.size(row.bytes)).font(.system(size: 22, weight: .medium)).monospacedDigit()
            }
            HStack(spacing: 8) {
                Swatch(color: row.group.tint)
                Text(row.location.root.url.shortPath).lineLimit(1).truncationMode(.middle).textSelection(
                    .enabled
                )
                .help(row.location.root.url.path)
                Spacer()
                Button("Open in Finder") { NSWorkspace.shared.open(row.location.root.url) }
            }.foregroundStyle(Ink.muted)
            if !summary.buildGroups.isEmpty {
                ChoiceStrip("Items", [false, true], selected: $builds) {
                    $0 ? "Build folders" : "Largest items"
                }
            }
            if builds {
                ReportMessage(
                    message:
                        "Review checks individual compilation caches for age, contents and Git status. Project and dependency folders stay in place."
                )
            } else if summary.candidates.isEmpty {
                ReportMessage(
                    message: "Inspect these items in Finder. MUTX won’t move them from this list.", icon: "lock"
                )
            } else {
                ReportMessage(
                    message:
                        "Only recognized images and logs unchanged for at least 14 days can be selected for review."
                )
            }
            Line()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(entries) { item in
                        itemRow(item)
                        Line()
                    }
                }
            }
            if builds ? summary.buildGroupsTruncated : summary.childrenTruncated {
                Text("Showing the largest \(entries.count) items. The total includes the rest.").font(.callout)
                    .foregroundStyle(Ink.muted)
            }
            HStack {
                if !summary.candidates.isEmpty {
                    Button("Review \(summary.candidates.count.formatted()) files") { reviewing = true }
                        .buttonStyle(PrimaryAction(emphasized: true))
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(25).frame(width: 720, height: 564).background(Ink.dashboard)
        .sheet(isPresented: $reviewing) {
            ReviewFiles(candidates: summary.candidates) { dismiss() }
        }
        .sheet(item: $selected) { group in
            CacheReview(group: group) { dismiss() }
        }
    }

    private func itemRow(_ item: InventoryItem) -> some View {
        let busy = monitor.activity?.touches(item.url) == true
        return HStack(spacing: 12) {
            Image(systemName: item.isDirectory ? "folder" : "doc").foregroundStyle(Ink.muted).frame(width: 20)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.url.lastPathComponent).fontWeight(.medium).truncationMode(.middle)
                Text(item.url.deletingLastPathComponent().shortPath)
                    .font(.system(size: 11)).truncationMode(.middle).foregroundStyle(Ink.muted)
            }.lineLimit(1).help(item.url.path)
            Spacer()
            if busy {
                Label("Active", systemImage: "waveform.path.ecg").font(.callout).foregroundStyle(Ink.positive)
            } else if builds && !BuildReview.candidates(in: item.url).isEmpty {
                Button("Check cache…") { selected = item }
                    .disabled(monitor.bollardError != nil)
            }
            VStack(alignment: .trailing, spacing: 4) {
                Text(Readout.size(item.bytes)).monospacedDigit()
                if let date = item.lastModified {
                    Text(date.formatted(date: .abbreviated, time: .omitted)).font(.system(size: 11))
                        .foregroundStyle(Ink.muted)
                }
            }.frame(width: 114, alignment: .trailing)
            ToolButton("Reveal in Finder", "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([item.url])
            }
        }.frame(height: 52)
    }
}

private struct CacheReview: View {
    @Environment(Monitor.self) private var monitor
    @Environment(\.dismiss) private var dismiss
    let group: InventoryItem
    let closeParent: () -> Void
    @State private var choices: [BuildReview] = []
    @State private var checking = true
    @State private var reason: String?
    @State private var selected: BuildReview?

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            Text("Review build cache").font(.title2).fontWeight(.semibold)
            Text(group.url.shortPath).textSelection(.enabled).foregroundStyle(Ink.muted)
            if checking {
                HStack {
                    ProgressView().controlSize(.small); Text("Checking Git and file metadata…")
                }
            } else if choices.isEmpty {
                ReportMessage(message: reason ?? "No supported cache found in this folder.", icon: "lock")
            } else {
                ForEach(choices) { choice in
                    Divider()
                    Text(choice.url.shortPath).font(.callout).fontWeight(.medium).textSelection(.enabled)
                    Text(choice.reason).foregroundStyle(Ink.muted)
                    HStack {
                        Text("\(choice.fileCount.formatted()) files · \(Readout.size(choice.bytes))")
                        Spacer()
                        Button("Review move…") { selected = choice }.disabled(
                            monitor.active || monitor.bollardError != nil)
                    }
                }
                ReportMessage(
                    message: "Your next build may take longer while the compiler recreates this cache.")
            }
            HStack {
                Spacer(); Button("Back") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(24).frame(width: 490)
            .task {
                defer { checking = false }
                for url in BuildReview.candidates(in: group.url) {
                    guard !Task.isCancelled else { return }
                    guard FileManager.default.fileExists(atPath: url.path) else { continue }
                    do { choices.append(try await BuildReview.evaluate(url)) } catch {
                        reason = error.localizedDescription
                    }
                }
            }
            .alert(
                "Move this cache to Trash?",
                isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }),
                presenting: selected
            ) { choice in
                Button("Cancel", role: .cancel) {}
                Button("Move to Trash", role: .destructive) {
                    dismiss()
                    closeParent()
                    Task { await monitor.moveConfirmed([.build(choice)]) }
                }
            } message: { choice in
                Text(
                    "\(choice.url.shortPath)\n\n\(choice.fileCount.formatted()) files · \(Readout.size(choice.bytes)). MUTX will check the folder again. Emptying Trash frees disk space."
                )
            }
    }
}

struct ReviewFiles: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(Monitor.self) private var monitor
    @State private var candidates: [InventoryCandidate]
    @State private var selection: Set<InventoryCandidate> = []
    @State private var preview: URL?
    @State private var error: String?
    @State private var query = ""
    @State private var confirm = false
    let closeParent: () -> Void

    init(candidates: [InventoryCandidate], closeParent: @escaping () -> Void = {}) {
        _candidates = State(initialValue: candidates)
        self.closeParent = closeParent
    }

    var body: some View {
        let shown = candidates.filter {
            query.isEmpty || $0.url.shortPath.localizedCaseInsensitiveContains(query)
        }
        let visible = Set(shown.filter { monitor.activity?.touches($0.url) != true })
        let size = Readout.size(selection.reduce(Int64.zero) { $0 + $1.bytes })
        VStack(alignment: .leading, spacing: 13) {
            Text("Review files").font(.system(size: 24, weight: .semibold)).tracking(-0.5)
            Text(
                "These images and logs were last modified at least 14 days ago. Preview what you need and select only the files you want to move to Trash."
            )
            .foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            HStack {
                SearchBox(prompt: "Filter by file or folder", query: $query).frame(width: 275)
                Spacer()
                Button("Select shown") { selection.formUnion(visible) }.disabled(visible.isEmpty)
                Button("Clear") { selection.removeAll() }.disabled(selection.isEmpty)
            }
            if let message = error ?? monitor.bollardError {
                Text(message).font(.callout).foregroundStyle(Ink.negative)
            }
            Line()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(shown) { file in
                        fileRow(file, busy: monitor.activity?.touches(file.url) == true)
                        Line()
                    }
                    if shown.isEmpty { Text("No matching files").foregroundStyle(Ink.muted).padding(26) }
                }
            }.quickLookPreview($preview)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(selection.count.formatted()) selected · \(size)").fontWeight(.medium)
                    let hidden = selection.subtracting(visible).count
                    if hidden > 0 {
                        Text("\(hidden) selected outside this filter").foregroundStyle(Ink.warning).font(
                            .callout)
                    } else {
                        Text("Space becomes available after you empty Trash.").foregroundStyle(Ink.muted).font(
                            .callout)
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Move to Trash…") { confirm = true }
                    .disabled(
                        selection.isEmpty || monitor.active || monitor.bollardError != nil
                            || !selection.isSubset(of: visible)
                    )
                    .help(monitor.active ? "Wait for the current scan to finish" : "Confirm selected files")
            }
        }
        .padding(25).frame(width: 735, height: 570).background(Ink.dashboard)
        .alert(
            "Move \(selection.count) \(selection.count == 1 ? "file" : "files") to Trash?",
            isPresented: $confirm
        ) {
            Button("Cancel", role: .cancel) {}
            Button("Move to Trash", role: .destructive) {
                let items = selection.map(ReviewedItem.file)
                dismiss()
                closeParent()
                Task { await monitor.moveConfirmed(items) }
            }
        } message: {
            Text(
                "Selected size \(size). MUTX will recheck each file and skip changed items. Session history, databases and project files stay in place."
            )
        }
    }

    private func fileRow(_ file: InventoryCandidate, busy: Bool) -> some View {
        HStack(spacing: 12) {
            Toggle(
                isOn: Binding(
                    get: { selection.contains(file) },
                    set: { enabled in
                        if enabled { selection.insert(file) } else { selection.remove(file) }
                    })
            ) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(file.url.lastPathComponent).fontWeight(.medium).truncationMode(.middle)
                    Text(file.url.deletingLastPathComponent().shortPath).font(.system(size: 11))
                        .truncationMode(.middle).foregroundStyle(Ink.muted)
                }.lineLimit(1).help(file.url.path + "\n" + file.evidence)
            }.toggleStyle(.checkbox).disabled(busy).tint(Ink.orange)
            Spacer()
            if busy { Text("Active").foregroundStyle(Ink.positive).font(.callout) }
            Text(file.lastModified.formatted(date: .abbreviated, time: .omitted)).foregroundStyle(Ink.muted)
            Text(Readout.size(file.bytes)).frame(width: 91, alignment: .trailing).monospacedDigit()
            ToolButton("Quick Look", "eye") {
                do { preview = try Inventory.validate(file) } catch {
                    self.error = "This item changed. Close this review and refresh."
                }
            }
            ToolButton("Reveal in Finder", "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([file.url])
            }
        }.frame(height: 49)
    }
}
