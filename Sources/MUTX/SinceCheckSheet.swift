import MUTXCore
import SwiftUI

struct SinceCheckSheet: View {
    @Environment(Studio.self) private var studio
    @Environment(\.dismiss) private var dismiss
    @State private var comparison: SinceCheck?
    @State private var error: String?
    @State private var selected: String?
    @State private var expanded = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Text("Changes since check").font(.system(size: 17, weight: .semibold))
                Spacer()
                if let old = studio.evidence?.combined, let new = studio.preview {
                    HStack(spacing: 8) {
                        Text("Checked \(old.tree.shortHash)")
                        Image(systemName: "arrow.right")
                        Text("Current \(new.merge.tree.shortHash)")
                    }.font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Ink.muted)
                }
            }.padding(.horizontal, 22).frame(height: 60)
            Line()
            Group {
                if let error {
                    Empty(icon: "exclamationmark.triangle", title: "Can’t compare these versions", hint: error)
                } else if let comparison {
                    if comparison.changes.isEmpty {
                        Empty(
                            icon: "equal.circle", title: "The files match again",
                            hint: "There are no differences from the checked tree.")
                    } else {
                        HSplitView {
                            List(comparison.changes, selection: $selected) { change in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(change.name).lineLimit(1).fontWeight(.medium).truncationMode(.middle)
                                    if !change.directory.isEmpty {
                                        Text(change.directory).font(.caption).foregroundStyle(.secondary)
                                            .lineLimit(1).truncationMode(.head)
                                    }
                                }.padding(.vertical, 4).help(change.path)
                            }
                            .frame(minWidth: 170, idealWidth: 204, maxWidth: 275)
                            if let change = comparison.changes.first(where: { $0.path == selected })
                                ?? comparison.changes.first
                            {
                                VStack(spacing: 0) {
                                    HStack {
                                        Text(change.path).lineLimit(1).truncationMode(.middle).textSelection(
                                            .enabled)
                                        Spacer()
                                        if !change.binary {
                                            Text("+\(change.added)").foregroundStyle(Ink.positive)
                                            Text("−\(change.removed)").foregroundStyle(Ink.negative)
                                        }
                                        ToolButton(
                                            "Expand context", "arrow.up.and.down.text.horizontal",
                                            active: expanded
                                        ) { expanded.toggle() }
                                    }
                                    .font(.system(size: 12, design: .monospaced))
                                    .padding(.horizontal, 14).frame(height: 42)
                                    Line()
                                    let context = expanded ? 1000 : 4
                                    PatchPane(path: change.path, change: change, context: context) {
                                        try await comparison.patch(for: change, context: context)
                                    }
                                }.frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                            }
                        }
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(Ink.paper)
            Line()
            HStack(spacing: 12) {
                if let comparison {
                    let count = comparison.changes.count
                    Text("\(count) " + (count == 1 ? "file" : "files") + " changed").fontWeight(.medium)
                }
                if studio.requiresRefresh || studio.refreshing {
                    Text("Updating…").foregroundStyle(Ink.muted)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Run Check…") { studio.sheet = .command }
                    .disabled(!studio.canCheck).keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20).frame(height: 56)
        }
        .frame(width: 825, height: 525)
        .task(id: studio.preview?.signature) {
            guard let evidence = studio.evidence, let preview = studio.preview else { return }
            do {
                comparison = nil
                error = nil
                let review = try await SinceCheck(evidence: evidence, current: preview)
                try Task.checkCancellation()
                if !review.changes.contains(where: { $0.path == selected }) {
                    selected = review.changes.first?.path
                }
                comparison = review
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}
