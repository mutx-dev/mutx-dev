import MUTXCore
import SwiftUI

struct Changes: View {
    @Environment(Studio.self) private var studio
    let preview: MUTXCore.Preview

    var body: some View {
        @Bindable var studio = studio
        HSplitView {
            VStack(spacing: 0) {
                SearchBox(prompt: "Filter files", query: $studio.fileQuery)
                    .padding(.horizontal, 12).frame(height: 48)
                if !studio.branchFilter.isEmpty || studio.sharedOnly {
                    Button {
                        studio.resetFilters()
                    } label: {
                        HStack(spacing: 6) {
                            ForEach(studio.branchFilter, id: \.self) { i in
                                Circle().fill(Ink.branch(i)).frame(width: 7, height: 7)
                            }
                            if studio.branchFilter.count == 2 {
                                Text("Selected pair")
                            } else if let i = studio.branchFilter.first, preview.snapshots.indices.contains(i) {
                                Text(preview.snapshots[i].source.name).lineLimit(1).truncationMode(.middle)
                            }
                            if studio.sharedOnly { Text("Shared") }
                            Spacer()
                            Image(systemName: "xmark.circle.fill")
                        }
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(Ink.muted)
                        .padding(.horizontal, 17).padding(.bottom, 10)
                    }.buttonStyle(.plain)
                }
                let files = studio.visibleFiles
                let current = studio.activeFile?.path
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(files) { file in
                                Button {
                                    studio.selectedPath = file.path
                                    studio.selectedContributor = nil
                                } label: {
                                    FileRow(file: file, selected: current == file.path)
                                }
                                .buttonStyle(.plain)
                                .help(file.path)
                                .accessibilityLabel("Review \(file.path)")
                                .contextMenu {
                                    Button("Copy Path") { studio.copy(file.path) }
                                    if !studio.isSample {
                                        ForEach(file.contributors, id: \.self) { i in
                                            let source = preview.snapshots[i].source
                                            if let folder = source.folder {
                                                let target = folder.appendingPathComponent(file.path)
                                                if FileManager.default.fileExists(atPath: target.path) {
                                                    Button("Reveal in \(source.name)") {
                                                        NSWorkspace.shared.activateFileViewerSelecting([target])
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 12)
                    }
                    .onChange(of: current, initial: true) { _, path in
                        if let path { reader.scrollTo(path) }
                    }
                }
            }
            .background(Ink.paper)
            .frame(minWidth: 200, idealWidth: 237, maxWidth: 355)
            Group {
                if let file = studio.activeFile {
                    Inspector(preview: preview, file: file).id(file.path)
                } else if preview.files.isEmpty {
                    Empty(
                        icon: "equal.circle", title: "No file changes",
                        hint: "This combination has the same contents as the base commit.")
                } else {
                    VStack {
                        Empty(
                            icon: "magnifyingglass", title: "No matching files",
                            hint: "Try a different search or show all changes.")
                        Button("Show All Files") { studio.resetFilters() }
                    }
                }
            }
            .frame(minWidth: 365, maxWidth: .infinity, maxHeight: .infinity)
            .layoutPriority(1)
            .background(Ink.paper)
        }
    }
}

private struct FileRow: View {
    let file: FileReview
    var selected: Bool

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: file.conflict ? "exclamationmark.triangle.fill" : icon)
                .font(.system(size: 14))
                .frame(width: 17)
                .foregroundStyle(file.conflict ? Ink.warning : Ink.muted)
            VStack(alignment: .leading, spacing: 3) {
                Text(file.name).lineLimit(1).truncationMode(.middle)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                if !file.directory.isEmpty {
                    Text(file.directory).foregroundStyle(Ink.muted).font(.system(size: 11))
                        .truncationMode(.head).lineLimit(1)
                }
            }
            Spacer(minLength: 1)
            HStack(spacing: 3) {
                ForEach(file.contributors.prefix(4), id: \.self) { i in
                    Circle().fill(Ink.branch(i)).frame(width: 7, height: 7)
                }
                if file.contributors.count > 4 {
                    Text("+\(file.contributors.count - 4)").font(.caption2).foregroundStyle(Ink.muted)
                }
            }
            .accessibilityLabel("Changed by \(file.contributors.count) inputs")
        }
        .padding(.horizontal, 10).frame(height: 48)
        .rowHover(selected: selected)
    }

    private var icon: String {
        if file.change?.submodule == true { return "shippingbox" }
        return switch file.change?.kind {
        case "A": "doc.badge.plus"
        case "D": "minus.square"
        case nil: "doc.badge.ellipsis"
        default: file.change?.binary == true ? "doc.zipper" : "doc.text"
        }
    }
}

private struct Inspector: View {
    @Environment(Studio.self) private var studio
    let preview: MUTXCore.Preview
    let file: FileReview
    @AppStorage("compareSharedFiles") private var wantsSplit = false
    @State private var pairSplit = true
    private var reviewingPair: Bool {
        studio.branchFilter.count == 2 && studio.branchFilter.allSatisfy(variants.contains)
    }
    private var split: Bool { variants.count > 1 && (reviewingPair ? pairSplit : wantsSplit) }
    @State private var expanded = false
    @State private var left: String?
    @State private var right: String?

    private var variants: [Int] { file.contributors }
    private var visibleChange: Change? {
        guard let selected else { return file.change }
        return preview.snapshots[selected].changes.first { $0.path == file.path }
    }
    private var selected: Int? { studio.selectedContributor.flatMap { variants.contains($0) ? $0 : nil } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Text(file.path).font(.system(size: 12.5, weight: .medium, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(file.path)
                Spacer(minLength: 0)
                if let change = visibleChange, !change.binary, !split {
                    HStack(spacing: 5) {
                        Text("+\(change.added)").foregroundStyle(Ink.positive)
                        Text("−\(change.removed)").foregroundStyle(Ink.negative)
                    }
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                }
                ToolButton("Expand context", "arrow.up.and.down.text.horizontal", active: expanded) {
                    expanded.toggle()
                }
                if variants.count > 1 {
                    ToolButton("Compare branch edits side by side", "rectangle.split.2x1", active: split) {
                        if reviewingPair { pairSplit.toggle() } else { wantsSplit.toggle() }
                    }
                }
                ToolButton("Copy file path", "doc.on.doc") { studio.copy(file.path, message: "Path copied") }
            }
            .padding(.horizontal, 14).frame(height: 48)
            Line()
            if split {
                let focus = studio.branchFilter.filter(variants.contains)
                let lhs = variants.first { preview.snapshots[$0].id == left } ?? focus.first ?? variants[0]
                let rhs =
                    variants.first { preview.snapshots[$0].id == right && $0 != lhs }
                    ?? focus.first { $0 != lhs } ?? (variants[0] == lhs ? variants[1] : variants[0])
                HStack(spacing: 0) {
                    splitPane(lhs, excluding: rhs, side: $left)
                    Line(vertical: true)
                    splitPane(rhs, excluding: lhs, side: $right)
                }
            } else {
                if !variants.isEmpty {
                    HStack(spacing: 4) {
                        chip(preview.merge.isClean ? "Combined" : "Merge attempt", index: nil)
                        if variants.count <= 2 {
                            ForEach(variants, id: \.self) { index in
                                chip(preview.snapshots[index].source.name, index: index)
                            }
                        } else {
                            Menu {
                                ForEach(variants, id: \.self) { i in
                                    Button(preview.snapshots[i].source.name) { studio.selectedContributor = i }
                                }
                            } label: {
                                Text(
                                    selected.map { preview.snapshots[$0].source.name }
                                        ?? "\(variants.count) inputs")
                            }.fixedSize()
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12).frame(height: 40)
                    .background(Ink.panel)
                    Line()
                }
                patch(index: selected, context: expanded ? 1000 : 4)
            }
        }
    }

    private func patch(index: Int?, context: Int) -> some View {
        let change =
            index.map { i in
                preview.snapshots[i].changes.first { $0.path == file.path }
            } ?? file.change
        return PatchPane(path: file.path, change: change, context: context) {
            try await preview.patch(for: file.path, contributor: index, context: context)
        }
        .id(file.conflict ? preview.merge.stoppedAt.map { preview.snapshots[$0].id } : nil)
    }

    private func splitPane(_ i: Int, excluding: Int, side: Binding<String?>) -> some View {
        VStack(spacing: 0) {
            HStack {
                Circle().fill(Ink.branch(i)).frame(width: 8, height: 8)
                if variants.count == 2 {
                    Text(preview.snapshots[i].source.name).fontWeight(.medium).lineLimit(1).truncationMode(
                        .middle)
                    Spacer(minLength: 0)
                } else {
                    Menu {
                        ForEach(variants, id: \.self) { index in
                            Button(preview.snapshots[index].source.name) {
                                side.wrappedValue = preview.snapshots[index].id
                            }.disabled(index == excluding)
                        }
                    } label: {
                        Text(preview.snapshots[i].source.name).fontWeight(.medium).lineLimit(1).truncationMode(
                            .middle)
                    }.menuStyle(.borderlessButton)
                }
            }.padding(.horizontal, 14).frame(height: 40).background(Ink.panel)
            Line()
            patch(index: i, context: expanded ? 1000 : 12)
        }.frame(minWidth: 135, maxWidth: .infinity)
    }

    private func chip(_ title: String, index: Int?) -> some View {
        Button {
            studio.selectedContributor = index
        } label: {
            HStack(spacing: 6) {
                if let index { Circle().fill(Ink.branch(index)).frame(width: 7, height: 7) }
                Text(title).lineLimit(1).truncationMode(.middle).font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(index == selected ? Color.primary : Ink.muted)
            .padding(.horizontal, 10).frame(height: 25)
            .background(index == selected ? Ink.paper : .clear, in: .rect(cornerRadius: 7))
            .overlay {
                if index == selected {
                    RoundedRectangle(cornerRadius: 7).strokeBorder(Ink.line, lineWidth: 0.8)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(index == nil ? "Compared with \(preview.base.name)" : "Compared with this branch’s merge base")
        .accessibilityAddTraits(index == selected ? .isSelected : [])
    }
}

struct PatchPane: View {
    let path: String
    let change: Change?
    let context: Int
    let load: () async throws -> Patch
    @State private var patch: Patch?
    @State private var error: String?

    private var key: [String] {
        [path, String(context), change?.revision ?? "", change?.binary == true ? "binary" : "text"]
    }

    var body: some View {
        VStack(spacing: 0) {
            if let error {
                Empty(icon: "exclamationmark.circle", title: "Couldn’t load the diff", hint: error)
            } else if let patch {
                DiffContents(patch: patch)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: key) {
            do {
                error = nil
                patch = nil
                let next = try await load()
                try Task.checkCancellation()
                patch = next
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

private struct DiffContents: View {
    let patch: Patch
    var body: some View {
        if patch.binary {
            Empty(
                icon: "doc.zipper", title: "Binary file",
                hint: "Compare the original files to review binary changes.")
        } else if patch.text.isEmpty {
            Empty(
                icon: "equal.circle", title: "No combined change",
                hint: "Select a branch above to inspect its individual edit.")
        } else if patch.lines.isEmpty {
            ScrollView([.vertical, .horizontal]) {
                Text(patch.text).font(.system(size: 12, design: .monospaced)).textSelection(.enabled).padding()
            }
        } else {
            CodeView(patch: patch)
            if patch.truncated {
                Text("This large diff is shortened for display.")
                    .foregroundStyle(Ink.muted).font(.system(size: 11)).padding(8)
            }
        }
    }
}
