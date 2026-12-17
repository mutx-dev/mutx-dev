import MUTXCore
import SwiftUI

/// Stays in the original dial's footprint. Stop, Undo and the receipt never wait for the animation.
struct CleanupRunView: View {
    @Environment(TidyModel.self) private var tidy
    let run: CleanupRunState

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            GeometryReader { frame in
                HStack(spacing: 0) {
                    NukeMotion(run: run).id(run.id)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    VStack(alignment: .leading, spacing: 15) {
                        HStack(spacing: 8) {
                            LevelGlyph(level: run.level)
                            Text(run.level.name).font(.system(size: 14, weight: .semibold))
                        }.foregroundStyle(Color(rgb: 0xFF8A4F))
                        if let report = run.report {
                            result(report)
                        } else {
                            progress
                        }
                    }
                    .frame(width: min(441, frame.size.width * 0.46), alignment: .leading)
                    .padding(.trailing, frame.size.width * 0.074)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(height: 322)
            .foregroundStyle(.white)
            .background(
                LinearGradient(
                    colors: [Color(rgb: 0x140F0F), Color(rgb: 0x1C1B1C), Color(rgb: 0x161617)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            .clipShape(.rect(cornerRadius: 21, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 21, style: .continuous).strokeBorder(.white.opacity(0.10))
            }
            .environment(\.colorScheme, .dark)
            if let report = run.report {
                receipt(report)
            }
        }
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(
                tidy.stopping
                    ? "Stopping cleanup" : tidy.moveCount == nil ? "Checking your files" : "Cleaning up"
            )
            .font(.system(size: 27, weight: .semibold)).tracking(-0.7)
            Text(
                tidy.stopping
                    ? "Finishing the current item. Everything else stays in place."
                    : "MUTX rechecks each item and skips anything that’s changed or in use."
            )
            .foregroundStyle(.white.opacity(0.74)).fixedSize(horizontal: false, vertical: true)
            MoveStatus().tint(Color(rgb: 0xFF7C3A)).padding(.top, 8)
        }
    }

    @ViewBuilder private func result(_ report: CleanupReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(
                run.moved == 0
                    ? "Nothing moved"
                    : run.freed != nil || run.deleted > 0
                        ? "\(Readout.size(run.deleted &+ (run.freed ?? 0))) freed"
                        : "\(Readout.size(run.bytes)) in Trash"
            )
            .font(.system(size: 34, weight: .semibold)).tracking(-1.1)
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.68)
            if run.moved > 0 {
                let kept = max(0, run.count - run.moved)
                Text(
                    "\(run.moved.formatted()) \(run.moved == 1 ? "item" : "items") cleared"
                        + (run.deleted > 0 && run.trashed > 0 ? " · \(run.trashed.formatted()) in Trash" : "")
                        + (run.retained == 0 ? "" : " · \(run.retained.formatted()) not fully deleted")
                        + (kept == 0 ? "" : " · \(kept.formatted()) left in place")
                )
                .font(.system(size: 14, weight: .medium))
                Text(
                    run.trashed == 0
                        ? "Gone for good. Caches and scratch like these rebuild themselves when needed."
                        : run.freed == nil
                            ? run.deleted > 0
                                ? "What rebuilds itself is gone for good. Empty Trash to get the rest back now, or Undo to put it back."
                                : "Empty it to get the space back now, or Undo to put everything back."
                            : run.left > 0
                                ? "\(run.left.formatted()) changed or protected \(run.left == 1 ? "item stays" : "items stay"). Undo puts \(run.left == 1 ? "it" : "them") back."
                                : "Gone for good. Shared files may free a little less."
                )
                .foregroundStyle(.white.opacity(0.72)).fixedSize(horizontal: false, vertical: true)
                if run.retained > 0 {
                    Text(
                        "MUTX couldn’t delete all of \(run.retained == 1 ? "one item" : "\(run.retained.formatted()) items"), so \(run.retained == 1 ? "its" : "their") space isn’t counted. It tries again next launch."
                    )
                    .foregroundStyle(.white.opacity(0.72)).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Your files are still in place. Check the report for details.")
                    .foregroundStyle(.white.opacity(0.74)).lineLimit(3).fixedSize(
                        horizontal: false, vertical: true)
            }
        }.accessibilityElement(children: .combine)
        HStack(spacing: 19) {
            if run.trashed > 0 && run.freed == nil {
                Button(run.emptying ? "Emptying…" : "Empty Trash") { Task { await tidy.emptyTrash() } }
                    .buttonStyle(PrimaryAction(emphasized: true)).disabled(run.emptying)
                    .help("Permanently delete what this cleanup moved. Nothing else in Trash is touched.")
                Button("Done") { tidy.closeResult() }.buttonStyle(.plain).disabled(run.emptying)
            } else {
                Button("Done") { tidy.closeResult() }
                    .buttonStyle(PrimaryAction(emphasized: true)).keyboardShortcut(.defaultAction)
            }
            if run.trashed > 0 && (run.freed == nil || run.left > 0) && !run.emptying && tidy.banner != nil {
                Button {
                    tidy.undoBanner()
                } label: {
                    Label("Undo", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(.plain).help("Put the moved items back (⌘Z)")
            }
        }.padding(.top, 5)
    }

    private func receipt(_ report: CleanupReport) -> some View {
        let moves = report.removed.prefix(4)
        let skipped = report.run.skipped
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(skipped.isEmpty ? "Cleaned up" : "What stayed in place")
                    .font(.system(size: 15, weight: .semibold)).tracking(-0.2)
                Spacer()
                Button("View report…") { tidy.report = report }
                    .buttonStyle(.plain).foregroundStyle(Ink.orange)
            }.padding(.bottom, 12)
            Line()
            if !skipped.isEmpty {
                ForEach(skipped.indices.prefix(4), id: \.self) { i in
                    ReceiptSkip(skip: skipped[i])
                    Line()
                }
            } else {
                ForEach(moves) { entry in
                    HStack(spacing: 12) {
                        Image(systemName: "checkmark").foregroundStyle(Ink.positive).frame(width: 20)
                        Text(URL(filePath: entry.original).shortPath)
                            .lineLimit(1).truncationMode(.middle).help(entry.original)
                        Spacer()
                        Text(Readout.size(entry.bytes)).fontWeight(.medium).monospacedDigit()
                    }.frame(height: 46)
                    Line()
                }
                if report.removed.count > moves.count {
                    Text("And \(report.removed.count - moves.count) more in History")
                        .foregroundStyle(Ink.muted).padding(.top, 13)
                }
            }
        }
    }
}
