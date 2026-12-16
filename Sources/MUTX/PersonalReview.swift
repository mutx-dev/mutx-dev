import AppKit
import MUTXCore
import SwiftUI

private enum MacStorageSection: String, CaseIterable {
    case files = "Files & iCloud", copies = "Copies", apps = "Apps", tools = "AI & tools"

    var guidance: String {
        switch self {
        case .files:
            "Large files and collections over 500 MB, and archives and disk images left in Downloads for 90 days. Verify uploads in Finder before using Remove Download."
        case .copies:
            "Names and sizes, or an exact size for files over 50 MB, suggest a match. Compare reads only the two local files you choose. You can select one if their contents match."
        case .apps:
            "Review idle apps and their caches separately. Settings, accounts and saved projects stay in place."
        case .tools:
            "Model weights, virtual disks and agent data can be shared. Manage them in the app that created them."
        }
    }

    var empty: String {
        switch self {
        case .files: "No large collections found"
        case .copies: "No possible copies found"
        case .apps: "No apps or caches to review"
        case .tools: "No large tool folders found"
        }
    }

    var warning: String {
        switch self {
        case .files:
            "Moving personal files can break projects and playlists. MUTX has no backup. Emptying Trash can permanently erase the files."
        case .copies:
            "The other copy stays where it is. Check each path first. Projects and playlists may still use the file you’re moving."
        case .apps:
            "Moving an app can break shortcuts and integrations. Each selected cache will be checked separately. You may need the installer to use the app again."
        case .tools: ""
        }
    }
}

struct PersonalReview: View {
    @State private var section = MacStorageSection.files
    @State private var comparing: String?
    @State private var checked = [String: SpaceReview.Comparison]()
    @State private var comparisonFailed: String?
    @State private var query = ""
    @Environment(TidyModel.self) private var tidy
    @Environment(\.dismiss) private var dismiss
    @State private var review: SpaceReview?
    @State private var chosen = Set<String>()
    @State private var expanded = Set<String>()
    @State private var started = Date.now
    @State private var confirming = false
    @State private var applying = false
    @State private var report: CleanupReport?

    var body: some View {
        Group {
            if let report {
                CleanupReportView(report: report) { dismiss() }
            } else {
                VStack(alignment: .leading, spacing: 15) {
                    HStack(spacing: 12) {
                        ChoiceStrip("Mac storage", MacStorageSection.allCases, selected: $section) {
                            $0.rawValue
                        }
                        .disabled(applying || comparing != nil)
                        Spacer(minLength: 4)
                        if section == .files {
                            Link(
                                destination: URL(
                                    string: "https://support.apple.com/guide/mac-help/mchl1a02d711/mac")!
                            ) {
                                Label("iCloud Drive guide", systemImage: "icloud")
                            }.buttonStyle(.plain).foregroundStyle(Ink.orange)
                        } else {
                            SearchBox(prompt: "Filter results", query: $query).frame(maxWidth: 196)
                        }
                    }
                    Text(section.guidance)
                        .foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true).lineSpacing(2)
                    if let review {
                        listing(review)
                    } else {
                        Spacer()
                        ProgressView("Checking local sizes…").frame(maxWidth: .infinity)
                        Spacer()
                        HStack {
                            Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                        }
                    }
                }
                .padding(24)
            }
        }
        .frame(width: 756, height: 562).background(Ink.dashboard)
        .interactiveDismissDisabled(applying)
        .task(id: section) {
            review = nil
            chosen.removeAll()
            expanded.removeAll()
            checked.removeAll()
            comparing = nil
            comparisonFailed = nil
            query = ""
            let context = await tidy.actions.context(tidy.bollard(), tidy.projectFolders())
            guard !Task.isCancelled else { return }
            started = context.now
            let result =
                switch section {
                case .files: await SpaceReview.scan(context)
                case .copies: await SpaceReview.copies(context)
                case .apps: await SpaceReview.apps(context)
                case .tools: await SpaceReview.aiData(context)
                }
            if !Task.isCancelled { review = result }
        }
        .task(id: comparing) {
            guard let comparing, let review, let item = review.items.first(where: { $0.id == comparing }) else {
                return
            }
            let context = await tidy.actions.context(tidy.bollard(), tidy.projectFolders())
            guard !Task.isCancelled else { return }
            let result = try? await review.compare(item, in: context)
            guard !Task.isCancelled else { return }
            checked[comparing] = result
            comparisonFailed = result == nil ? comparing : nil
            self.comparing = nil
        }
    }

    @ViewBuilder private func comparison(_ item: SpaceReview.Item) -> some View {
        if let result = checked[item.id] {
            Label(
                result.equal ? "Contents match" : "Different contents · keeping both",
                systemImage: result.equal ? "equal.circle" : "notequal"
            )
            .foregroundStyle(result.equal ? Ink.positive : Ink.muted)
        } else if comparing == item.id {
            Button("Stop comparing") { comparing = nil }.foregroundStyle(Ink.orange)
        } else {
            HStack(spacing: 7) {
                Button("Compare") { comparing = item.id }.foregroundStyle(Ink.orange)
                    .disabled(comparing != nil)
                    .accessibilityLabel(
                        "Compare \(item.title) with \(item.compareWith?.lastPathComponent ?? "other file")")
                if comparisonFailed == item.id {
                    Text("Couldn’t verify both files. Scan again.").foregroundStyle(Ink.muted)
                }
            }
        }
    }

    private func listing(_ review: SpaceReview) -> some View {
        let selected = chosen.isEmpty ? [] : review.findings.filter { chosen.contains($0.id) }
        let visible =
            query.isEmpty
            ? review.items
            : review.items.filter {
                $0.title.localizedStandardContains(query) || $0.url.path.localizedStandardContains(query)
            }
        let bytes = selected.reduce(Int64.zero) { $0 &+ $1.bytes }
        let amount = Readout.size(bytes)
        return VStack(alignment: .leading, spacing: 12) {
            Line()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if visible.isEmpty {
                        Empty(
                            icon: "internaldrive", title: query.isEmpty ? section.empty : "No matching items",
                            hint: query.isEmpty
                                ? "MUTX checked the local folders it could access." : "Try a different name."
                        )
                        .frame(maxWidth: .infinity, minHeight: 160)
                    }
                    ForEach(visible) { item in
                        HStack(alignment: .top, spacing: 13) {
                            if let finding = item.finding {
                                ReviewCheckbox(
                                    title: item.title,
                                    isOn: Binding(
                                        get: { chosen.contains(finding.id) },
                                        set: {
                                            if $0 {
                                                chosen.insert(finding.id)
                                            } else {
                                                chosen.remove(finding.id)
                                            }
                                        }
                                    )
                                )
                                .disabled(item.compareWith != nil && checked[item.id]?.equal != true)
                            } else if !item.groups.isEmpty {
                                Image(systemName: "folder").frame(width: 15).foregroundStyle(Ink.orange)
                            } else {
                                Image(systemName: "lock.fill").foregroundStyle(Ink.muted).frame(width: 15)
                                    .help("Suggestion only. MUTX will keep this item.")
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 7) {
                                    Text(item.title).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                                    if item.finding == nil && item.groups.isEmpty {
                                        Text("Suggestion only").font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(Ink.muted).padding(.horizontal, 6).padding(
                                                .vertical, 2
                                            )
                                            .background(Ink.panel, in: .capsule)
                                    }
                                }
                                Text(item.url.shortPath).font(.system(size: 11)).lineLimit(1).truncationMode(
                                    .middle
                                )
                                .foregroundStyle(Ink.muted).help(item.url.path)
                                Text(item.detail).foregroundStyle(Ink.muted).font(.system(size: 12))
                                    .fixedSize(horizontal: false, vertical: true)
                                if item.compareWith != nil && item.finding != nil {
                                    comparison(item).buttonStyle(.plain).font(
                                        .system(size: 12, weight: .medium))
                                }
                                if item.url.pathExtension.lowercased() == "photoslibrary" {
                                    Link(
                                        "Optimize Mac Storage in Photos",
                                        destination: URL(
                                            string: "https://support.apple.com/guide/photos/phta9b4673b4/mac")!
                                    )
                                    .font(.system(size: 12)).buttonStyle(.plain).foregroundStyle(Ink.orange)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            Text(Readout.size(item.bytes)).fontWeight(.semibold).monospacedDigit()
                            if let peer = item.compareWith {
                                ToolButton("Show both files in Finder", "doc.on.doc") {
                                    NSWorkspace.shared.activateFileViewerSelecting([item.url, peer])
                                }
                            } else {
                                ToolButton("Reveal in Finder", "folder") {
                                    NSWorkspace.shared.activateFileViewerSelecting([item.url])
                                }
                            }
                        }.padding(.vertical, 12)
                        ForEach(item.groups) { group in
                            MediaChoices(group: group, chosen: $chosen, expanded: $expanded)
                                .padding(.leading, 25).padding(.bottom, 13)
                        }
                        Line()
                    }
                    ForEach(review.problems.indices, id: \.self) { i in
                        ReportMessage(message: review.problems[i], icon: "exclamationmark.triangle")
                            .padding(.top, 9)
                    }
                }
            }
            .disabled(applying)
            Line()
            HStack(spacing: 12) {
                if section == .tools {
                    Text("Suggestions only").foregroundStyle(Ink.muted)
                } else {
                    Text(selected.isEmpty ? "Nothing selected" : "\(selected.count) selected · \(amount)")
                        .fontWeight(.medium)
                }
                Spacer()
                if applying {
                    MoveStatus()
                } else {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                    if section != .tools {
                        Button("Review selection…") { confirming = true }
                            .buttonStyle(PrimaryAction(emphasized: true))
                            .disabled(
                                selected.isEmpty || comparing != nil || tidy.applying
                                    || tidy.policyProblem != nil)
                    }
                }
            }
        }
        .sheet(isPresented: $confirming) {
            VStack(alignment: .leading, spacing: 15) {
                Label("Move \(amount) to Trash?", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 17, weight: .semibold)).foregroundStyle(Ink.negative)
                Text(section.warning)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(selected) { item in
                            HStack(alignment: .top) {
                                Text(item.url?.shortPath ?? item.title).fixedSize(
                                    horizontal: false, vertical: true)
                                Spacer()
                                Text(Readout.size(item.bytes)).monospacedDigit()
                            }
                        }
                    }
                }.frame(maxHeight: 205)
                HStack {
                    Spacer()
                    Button("Keep files") { confirming = false }.keyboardShortcut(.cancelAction)
                    Button("Move to Trash", role: .destructive) {
                        confirming = false
                        applying = true
                        Task {
                            defer { applying = false }
                            guard
                                let run = await tidy.apply(
                                    selected, report: false, personal: review.comparing(Array(checked.values)),
                                    created: started)
                            else { return }
                            report = await tidy.makeReport(run)
                        }
                    }
                }
            }.padding(24).frame(width: 480)
        }
    }
}

/// A mixed collection is never moved as a unit. The selectable paths can only come from the scan.
private struct MediaChoices: View {
    let group: SpaceReview.MediaGroup
    @Binding var chosen: Set<String>
    @Binding var expanded: Set<String>

    var body: some View {
        let ids = Set(group.findings.map(\.id))
        let count = chosen.intersection(ids).count
        let allSelected = count == ids.count
        let showing = expanded.contains(group.id)
        LazyVStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                Button {
                    if count > 0 { chosen.subtract(ids) } else { chosen.formUnion(ids) }
                } label: {
                    Image(
                        systemName: allSelected
                            ? "checkmark.square.fill" : count == 0 ? "square" : "minus.square.fill"
                    )
                    .font(.system(size: 16)).foregroundStyle(count > 0 ? Ink.orange : Ink.faint)
                }.buttonStyle(.plain)
                    .accessibilityLabel(group.title)
                    .accessibilityValue(
                        allSelected ? "All selected" : count == 0 ? "None selected" : "\(count) selected"
                    )
                    .help(count > 0 ? "Clear this selection" : "Select just the media in this group")
                Text(group.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(group.mediaCount.formatted() + (group.mediaCount == 1 ? " file" : " files"))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                Spacer(minLength: 4)
                Text(Readout.size(group.bytes)).fontWeight(.medium).monospacedDigit()
                Button(showing ? "Hide files" : "Review files") {
                    if showing { expanded.remove(group.id) } else { expanded.insert(group.id) }
                }.buttonStyle(.plain).foregroundStyle(Ink.orange)
            }
            Text(group.detail).foregroundStyle(Ink.muted).font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true).padding(.leading, 25)
            if showing {
                ForEach(group.findings) { finding in
                    HStack(spacing: 9) {
                        let label = finding.url?.shortPath ?? finding.title
                        Toggle(
                            label,
                            isOn: Binding(
                                get: { chosen.contains(finding.id) },
                                set: { if $0 { chosen.insert(finding.id) } else { chosen.remove(finding.id) } }
                            )
                        ).toggleStyle(.checkbox).lineLimit(1).truncationMode(.middle).help(label)
                        Spacer(minLength: 6)
                        Text(Readout.size(finding.bytes)).monospacedDigit().foregroundStyle(Ink.muted)
                        if let url = finding.url {
                            ToolButton("Reveal in Finder", "folder") {
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            }
                        }
                    }.frame(height: 27)
                }
            }
        }
        .padding(12)
        .background(Ink.panel, in: .rect(cornerRadius: 10))
    }
}
