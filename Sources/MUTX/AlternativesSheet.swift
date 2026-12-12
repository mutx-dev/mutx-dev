import MUTXCore
import SwiftUI

struct AlternativesSheet: View {
    @Environment(Studio.self) private var studio
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let evidence = studio.evidence {
            let options = evidence.options
            let count = options.filter { $0.check == nil }.count
            VStack(alignment: .leading, spacing: 16) {
                Label("What still passes?", systemImage: "arrow.triangle.branch")
                    .font(.system(size: 19, weight: .semibold))
                Text(
                    "Leave out one member of the failing pair and keep the other changes in order. Choosing a result only changes this rehearsal."
                )
                .foregroundStyle(Ink.muted).lineSpacing(3)
                VStack(spacing: 0) {
                    ForEach(options) { option in
                        Divider()
                        row(option, evidence: evidence)
                    }
                    Divider()
                }
                Text(evidence.command).font(.system(size: 13, design: .monospaced))
                    .textSelection(.enabled).lineLimit(2).truncationMode(.middle).help(evidence.command)
                if studio.confirming {
                    Text("Checking for newer edits…").foregroundStyle(Ink.muted)
                } else if !studio.matches {
                    Text("The rehearsal changed. Run a new check to compare the latest files.")
                        .foregroundStyle(Ink.warning)
                } else if count > 0 {
                    CheckNotice()
                }
                HStack {
                    Spacer()
                    if studio.running {
                        Button("Stop") { studio.stop() }.keyboardShortcut(.cancelAction)
                    } else {
                        Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                        if count > 0 {
                            Button(count == 1 ? "Run 1 Check" : "Run 2 Checks") { studio.testAlternatives() }
                                .disabled(!studio.canCheck || !studio.matches)
                                .keyboardShortcut(.defaultAction)
                        }
                    }
                }
            }
            .padding(26).frame(width: 520)
            .interactiveDismissDisabled(studio.running)
        }
    }

    private func row(_ option: Evidence.Option, evidence: Evidence) -> some View {
        let snapshots = evidence.preview.snapshots
        let kept = option.indices.map { snapshots[$0].source.name }.joined(separator: " + ")
        return HStack(spacing: 12) {
            Circle().fill(Ink.branch(option.id)).frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 5) {
                Text("Without \(snapshots[option.id].source.name)").fontWeight(.medium)
                    .lineLimit(1).truncationMode(.middle)
                Text(kept).font(.system(size: 11.5, design: .monospaced))
                    .lineLimit(2).truncationMode(.middle).foregroundStyle(Ink.muted).help(kept)
            }
            Spacer(minLength: 0)
            if let check = option.check {
                Button {
                    studio.selectedCheck = check.id
                    dismiss()
                } label: {
                    Label(
                        check.passed ? "Passed" : "Failed",
                        systemImage: check.passed ? "checkmark.circle.fill" : "xmark.circle.fill"
                    )
                    .foregroundStyle(check.passed ? Ink.positive : Ink.negative)
                }
                .buttonStyle(.plain).help("Show check output").disabled(studio.running)
                if check.passed {
                    Button("Use") { studio.chooseAlternative(check) }
                        .disabled(!studio.canCheck || !studio.matches)
                        .accessibilityLabel("Use \(kept)")
                }
            } else if studio.currentRun == option.indices {
                ProgressView().controlSize(.small)
            } else {
                Text("Untested").font(.callout).foregroundStyle(Ink.muted)
            }
        }.padding(.vertical, 14)
    }
}

struct CheckNotice: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("Run checks only on code you trust.", systemImage: "exclamationmark.triangle")
                .fontWeight(.medium)
            Text(
                "Each command runs with your Mac permissions in a fresh folder. It can access files outside that folder and use the network. Git metadata, installed dependencies, ignored files and submodule contents are left out."
            )
            .foregroundStyle(Ink.muted).font(.system(size: 12)).lineSpacing(3)
        }
    }
}
