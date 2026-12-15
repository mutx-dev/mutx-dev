import MUTXCore
import QuickLook
import SwiftUI

enum StorageDetailList: Hashable {
    case items, builds, families

    var title: String {
        switch self {
        case .items: "Largest items"
        case .builds: "Build folders"
        case .families: "Name families"
        }
    }
}

struct StorageDetail: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(Monitor.self) private var monitor
    let row: StorageRow
    @State private var list: StorageDetailList
    @State private var reviewing = false
    @State private var selected: InventoryItem?

    init(row: StorageRow, list: StorageDetailList = .items) {
        self.row = row
        _list = State(initialValue: list)
    }

    private var builds: Bool { list == .builds }

    var body: some View {
        let summary = row.summary
        let entries = builds ? summary.buildGroups : summary.children
        let lists =
            [StorageDetailList.items] + (summary.buildGroups.isEmpty ? [] : [.builds])
            + (summary.families.isEmpty ? [] : [.families])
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
            if lists.count > 1 {
                ChoiceStrip("Items", lists, selected: $list) { $0.title }
            }
            if list == .families {
                ReportMessage(
                    message:
                        "Folders and files named by the same tool, such as numbered pytest runs or mktemp workspaces. Explain shows which cleanup rule covers each group."
                )
            } else if builds {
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
                    if list == .families {
                        ForEach(summary.families) { family in
                            FamilyRow(root: row.location.root.url, family: family, total: row.bytes)
                            Line()
                        }
                    } else {
                        ForEach(entries) { item in
                            itemRow(item)
                            Line()
                        }
                    }
                    if !summary.protected.isEmpty {
                        ProtectedNote(paths: summary.protected).padding(.top, 12)
                    }
                }
            }
            if list != .families && (builds ? summary.buildGroupsTruncated : summary.childrenTruncated) {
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

/// Children macOS keeps from every app. They aren't measured, and granting access can't change that.
struct ProtectedNote: View {
    let paths: [String]

    var body: some View {
        let names = Dictionary(grouping: paths) { ($0 as NSString).lastPathComponent }
            .sorted { $0.key < $1.key }
            .map { name, found in found.count == 1 ? name : "\(found.count) \(name) folders" }
            .joined(separator: ", ")
        ReportMessage(
            message:
                "Not measured: \(names). macOS protects \(paths.count == 1 ? "it" : "these") from every app.",
            icon: "lock"
        )
        .help(paths.map { ($0 as NSString).abbreviatingWithTildeInPath }.joined(separator: "\n"))
    }
}

/// One family of generated names in a temporary folder, with Reveal and Explain.
struct FamilyRow: View {
    let root: URL
    let family: InventoryFamily
    let total: Int64
    var compact = false
    @State private var explaining = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: family.members > 1 ? "square.stack" : "folder").foregroundStyle(Ink.muted)
                .frame(width: compact ? 14 : 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(family.title).fontWeight(.medium).truncationMode(.middle)
                if !compact {
                    Text(caption).font(.system(size: 11)).foregroundStyle(Ink.muted)
                }
            }.lineLimit(1).help(root.appending(path: family.name).path)
            if compact {
                Text(members).foregroundStyle(Ink.muted).lineLimit(1)
            }
            Spacer(minLength: 8)
            ToolButton("Explain", "questionmark.circle", active: explaining) { explaining.toggle() }
                .popover(isPresented: $explaining, arrowEdge: .leading) {
                    FamilyExplanation(root: root, family: family)
                }
            if compact {
                ToolButton("Reveal in Finder", "folder") { reveal() }
                // Lines up with the location table's On disk column.
                Text(Readout.size(family.bytes)).monospacedDigit().foregroundStyle(Ink.muted)
                    .frame(width: 103, alignment: .trailing)
            } else {
                Text(Readout.size(family.bytes)).monospacedDigit().frame(width: 114, alignment: .trailing)
                ToolButton("Reveal in Finder", "folder") { reveal() }
            }
        }
        .font(.system(size: compact ? 13 : 14)).frame(height: compact ? 32 : 52)
    }

    private var members: String {
        family.members == 1 ? "" : "\(family.members.formatted()) items"
    }

    private var caption: String {
        var parts = [String]()
        if family.members > 1 { parts.append(members) }
        parts.append(family.fileCount == 1 ? "1 file" : "\(family.fileCount.formatted()) files")
        if total > 0 {
            parts.append(
                (Double(family.bytes) / Double(total)).formatted(.percent.precision(.fractionLength(0))))
        }
        if let date = family.lastModified {
            parts.append("modified " + date.formatted(date: .abbreviated, time: .omitted))
        }
        return parts.joined(separator: " · ")
    }

    private func reveal() {
        let (root, family) = (root, family)
        Task {
            let members = await Task.detached(priority: .userInitiated) {
                Inventory.members(of: family, in: root, limit: 100)
            }.value
            if members.isEmpty {
                NSWorkspace.shared.open(root)
            } else {
                NSWorkspace.shared.activateFileViewerSelecting(members)
            }
        }
    }
}

/// Which Tidy rules look after a family, from their territories, and what the latest survey found in it.
struct FamilyExplanation: View {
    @Environment(TidyModel.self) private var tidy
    @Environment(CleanupSession.self) private var session
    let root: URL
    let family: InventoryFamily
    @State private var answer: Answer?

    struct Answer: Sendable {
        struct Rule: Sendable, Identifiable {
            let id: String
            let title: String
            let summary: String
            let mode: TidyMode
        }
        let members: [String]
        let rules: [Rule]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(family.title).font(.system(size: 15, weight: .semibold)).lineLimit(1).truncationMode(
                    .middle)
                Text(
                    "\(family.members == 1 ? "1 item" : "\(family.members.formatted()) items") · \(Readout.size(family.bytes))"
                )
                .font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
            Line()
            if let answer {
                if answer.rules.isEmpty {
                    Label("No cleanup rule covers this", systemImage: "questionmark.diamond").fontWeight(
                        .medium)
                    Text("MUTX leaves it alone. Coverage counts it as unexplained.")
                        .foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(answer.rules) { rule in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(rule.title).fontWeight(.medium)
                                Text(label(rule.mode)).font(.system(size: 11, weight: .medium))
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Ink.selected, in: .capsule)
                            }
                            Text(rule.summary).foregroundStyle(Ink.muted).fixedSize(
                                horizontal: false, vertical: true)
                        }
                    }
                    Line()
                    findings(answer)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking rules…").foregroundStyle(Ink.muted)
                }
            }
        }
        .font(.system(size: 12)).padding(16).frame(width: 340, alignment: .leading)
        .task { await explain() }
    }

    @ViewBuilder private func findings(_ answer: Answer) -> some View {
        let found = (tidy.survey?.candidates ?? []).filter { finding in
            guard let path = finding.path else { return false }
            return answer.members.contains { CoverageReport.contains($0, path) }
        }
        if tidy.surveyScope != .all {
            Text("Open Rules to scan all cleanup locations.").foregroundStyle(Ink.muted)
        } else if found.isEmpty {
            Text("Nothing here qualifies right now. Items stay while they’re in use, recent or protected.")
                .foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
        } else {
            let bytes = found.reduce(Int64.zero) { $0 &+ $1.bytes }
            Label(
                "\(found.count.formatted()) ready to tidy · \(Readout.size(bytes))",
                systemImage: "checkmark.circle"
            ).foregroundStyle(Ink.positive).fontWeight(.medium)
        }
    }

    private func label(_ mode: TidyMode) -> String {
        switch mode {
        case .automatic: "Automatic"
        case .review: "Review"
        case .off: "Off"
        }
    }

    private func explain() async {
        let (root, family, policy, folders) = (root, family, tidy.policy, session.roots)
        answer = await Task.detached(priority: .userInitiated) {
            let members = Inventory.members(of: family, in: root).map(\.path)
            let context = TidyContext(
                home: FileManager.default.homeDirectoryForCurrentUser,
                temporary: StorageLocation.physical(FileManager.default.temporaryDirectory), now: .now,
                liveness: Liveness(holders: [], programs: [], complete: false), policy: policy,
                projectFolders: folders)
            let sample = members.first ?? root.appending(path: family.name).path
            let rules = CoverageReport.rules(covering: sample, in: context, rules: TidyEngine.rules).map {
                Answer.Rule(id: $0.id, title: $0.title, summary: $0.summary, mode: policy.mode(for: $0))
            }
            return Answer(members: members, rules: rules)
        }.value
    }
}

extension InventoryFamily {
    /// A family whose names are generated throughout, such as UUIDs, has the pattern `*`, which reads as nothing.
    var title: String { name == "*" ? "Randomly named items" : name }
}
