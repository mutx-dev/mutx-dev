import MUTXCore
import SwiftUI

struct CheckView: View {
    @Environment(Studio.self) private var studio
    let preview: MUTXCore.Preview

    var body: some View {
        if studio.running && (studio.currentRun == nil || studio.currentRun == Array(preview.snapshots.indices))
        {
            live
        } else if let evidence = studio.evidence {
            let checks = [evidence.combined] + evidence.comparisons + evidence.alternatives
            let selected = checks.first(where: { $0.id == studio.selectedCheck }) ?? evidence.combined
            VStack(spacing: 0) {
                banner(evidence)
                Line()
                HSplitView {
                    ScrollViewReader { reader in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(checks) { check in
                                    Button {
                                        studio.selectedCheck = check.id
                                    } label: {
                                        HStack(spacing: 9) {
                                            Image(
                                                systemName: check.passed
                                                    ? "checkmark.circle.fill" : "xmark.circle.fill"
                                            )
                                            .foregroundStyle(check.passed ? Ink.positive : Ink.negative)
                                            VStack(alignment: .leading, spacing: 4) {
                                                Text(
                                                    check.id == evidence.combined.id
                                                        ? "Combined"
                                                        : label(check.indices, in: evidence.preview)
                                                )
                                                .font(.system(size: 12.5, weight: .medium)).lineLimit(2)
                                                Text(check.tree.shortHash)
                                                    .font(.system(size: 10.5, design: .monospaced))
                                                    .foregroundStyle(Ink.muted)
                                            }
                                            Spacer(minLength: 2)
                                            if check.id != evidence.combined.id
                                                && evidence.signature == preview.signature
                                            {
                                                ForEach(check.indices, id: \.self) { i in
                                                    Circle().fill(Ink.branch(i)).frame(width: 7, height: 7)
                                                }
                                            }
                                        }
                                        .padding(.horizontal, 10).padding(.vertical, 7)
                                        .rowHover(selected: check.id == selected.id && !studio.running)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(studio.running)
                                }
                                if studio.running, let current = studio.currentRun {
                                    HStack {
                                        ProgressView().controlSize(.small)
                                        Text(label(current)).font(.system(size: 12))
                                    }.padding(10)
                                }
                            }
                            .padding(.horizontal, 8).padding(.vertical, 9)
                        }
                        .onChange(of: studio.selectedCheck, initial: true) { _, id in
                            if let id { reader.scrollTo(id) }
                        }
                    }
                    .frame(minWidth: 194, idealWidth: 237, maxWidth: 305)
                    if studio.running { live } else { result(selected, command: evidence.command) }
                }
            }
        } else {
            VStack {
                Empty(
                    icon: "terminal", title: "No check yet",
                    hint: preview.merge.isClean
                        ? "Run a command against the combined files in a fresh temporary folder."
                        : "Choose a combination that merges cleanly before running a check.")
                if preview.merge.isClean {
                    Button("Run Check…") { studio.sheet = .command }.buttonStyle(
                        PrimaryAction(emphasized: true)
                    )
                    .disabled(!studio.canCheck)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func label(_ indices: [Int], in snapshot: MUTXCore.Preview? = nil) -> String {
        if indices.isEmpty { return "Base only" }
        let preview = snapshot ?? self.preview
        return indices.compactMap { i in
            preview.snapshots.indices.contains(i) ? preview.snapshots[i].source.name : nil
        }.joined(separator: " + ")
    }

    private func message(_ evidence: Evidence) -> (String, String, Color) {
        if studio.running {
            return ("Comparing inputs", "Testing each combination in a fresh copy.", Ink.muted)
        }
        if studio.confirming {
            return ("Confirming the snapshot", "Checking for edits since the run started.", Ink.muted)
        }
        if !studio.matches {
            let message =
                evidence.combined.tree == preview.merge.tree
                ? "The inputs changed but the combined files are identical."
                : "These results belong to a previous version of the combined files."
            return ("Earlier snapshot", message, Ink.warning)
        }
        if let note = studio.interruption {
            return (note, "Showing the last completed check for these files.", Ink.warning)
        }
        if let option = selection(in: evidence) {
            let omitted = evidence.preview.snapshots[option.id].source.name
            return (
                "This alternative passed",
                "The check passed without \(omitted). The full combination still fails.", Ink.positive
            )
        }
        switch evidence.diagnosis {
        case .passed:
            return ("Check passed", "The combined tree passed this command.", Ink.positive)
        case .failed:
            return ("Check failed", "Exit \(evidence.combined.status) on the combined tree.", Ink.negative)
        case .base:
            return (
                "The base also fails",
                "The command failed on \(preview.base.name) before any changes were added.", Ink.warning
            )
        case .individual(let i):
            return (
                "One input fails alone",
                "The base passed. Adding \(label([i])) was enough for the command to fail.", Ink.negative
            )
        case .pair(let i, let j):
            return (
                "These changes fail together",
                "\(label([i])) and \(label([j])) passed separately. The pair failed.", Ink.negative
            )
        case .group:
            let note = preview.snapshots.count > 3 ? " Larger subsets weren’t tested." : ""
            return (
                "The combined check failed", "The base, individual inputs and all pairs passed." + note,
                Ink.negative
            )
        }
    }

    private func selection(in evidence: Evidence) -> Evidence.Option? {
        evidence.options.first { $0.check?.passed == true && $0.check?.id == studio.selectedCheck }
    }

    private func banner(_ evidence: Evidence) -> some View {
        let display = message(evidence)
        return HStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 2).fill(display.2).frame(width: 3, height: 34)
            VStack(alignment: .leading, spacing: 4) {
                Text(display.0).font(.system(size: 15, weight: .semibold))
                Text(display.1).font(.system(size: 12)).foregroundStyle(Ink.muted).lineLimit(3)
            }
            Spacer()
            if !studio.running && !studio.refreshing && !studio.requiresRefresh {
                if !studio.matches && preview.merge.isClean && evidence.combined.tree != preview.merge.tree {
                    Button("Changes Since Check") { studio.sheet = .sinceCheck }
                } else if studio.matches {
                    if case .pair(let i, let j) = evidence.diagnosis {
                        if let check = selection(in: evidence)?.check {
                            Button("Use This Result") { studio.chooseAlternative(check) }
                        } else {
                            Button("Review Pair") { studio.focus([i, j]) }
                        }
                        Button("Alternatives…") { studio.sheet = .alternatives }
                            .help("See what still passes when either member of this pair is left out")
                    } else if case .individual(let i) = evidence.diagnosis {
                        Button("Review Input") { studio.focus([i]) }
                    } else if !evidence.combined.passed && !evidence.complete && !preview.comparisonPlan.isEmpty
                    {
                        Button("Isolate Failure…") { studio.sheet = .compare }.disabled(!studio.canCheck)
                    }
                }
            }
        }
        .padding(.horizontal, 21).padding(.vertical, 13)
        .background(display.2.opacity(0.055))
    }

    private func result(_ check: Check, command: String) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(command).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    .help(command).textSelection(.enabled)
                Spacer(minLength: 0)
                Text("Exit \(check.status)").font(.system(size: 11, weight: .medium))
                    .foregroundStyle(check.passed ? Ink.positive : Ink.negative)
                Text(
                    check.duration < 1
                        ? "\(Int(check.duration * 1000)) ms" : "\(check.duration, specifier: "%.1f") s"
                )
                .font(.system(size: 11)).foregroundStyle(Ink.muted)
                ToolButton("Copy output", "doc.on.doc") { studio.copy(check.log, message: "Output copied") }
            }
            .padding(.horizontal, 16).frame(height: 44)
            Line()
            output(check.log.isEmpty ? "The command produced no output." : check.log)
            Line()
            HStack {
                Text(check.date, style: .time)
                Spacer()
                Button("Tree \(check.tree.shortHash)") { studio.copy(check.tree, message: "Tree ID copied") }
                    .buttonStyle(.plain).help("Copy tree ID")
            }
            .font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.muted)
            .padding(.horizontal, 18).frame(height: 34)
        }
        .frame(minWidth: 330, maxWidth: .infinity)
    }

    private var live: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(
                    studio.currentRun.map {
                        $0 == Array(preview.snapshots.indices)
                            ? "Testing the combination" : "Testing " + label($0)
                    } ?? "Preparing files"
                )
                .font(.system(size: 13, weight: .medium))
                Spacer()
            }
            .padding(18)
            Line()
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                output(studio.liveLog?.text ?? "")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func output(_ text: String) -> some View {
        ScrollView([.vertical, .horizontal]) {
            Text(verbatim: text).textSelection(.enabled)
                .font(.system(size: 13, design: .monospaced)).lineSpacing(6)
                .padding(20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct CommandSheet: View {
    @Environment(Studio.self) private var studio
    @Environment(\.dismiss) private var dismiss
    var diagnoseOnly: Bool
    @FocusState private var active: Bool

    var body: some View {
        @Bindable var studio = studio
        let count = studio.preview?.comparisonPlan.count ?? 0
        VStack(alignment: .leading, spacing: 17) {
            Label(diagnoseOnly ? "Isolate the failure" : "Run a check", systemImage: "terminal")
                .font(.system(size: 19, weight: .semibold))
            if diagnoseOnly {
                Text(studio.evidence?.command ?? "").font(.system(size: 13, design: .monospaced))
                    .textSelection(.enabled)
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    SectionLabel("Command")
                    TextField("e.g. swift test", text: $studio.command)
                        .font(.system(size: 13, design: .monospaced)).textFieldStyle(.roundedBorder)
                        .controlSize(.large).focused($active)
                    Text("Runs in zsh with pipefail. A failing command fails the pipeline.")
                        .font(.system(size: 12)).foregroundStyle(Ink.muted)
                    if studio.isSample {
                        Button("Use the sample check") { studio.command = Example.command }
                            .buttonStyle(.link).font(.system(size: 12))
                    }
                }
            }
            if count > 0 {
                VStack(alignment: .leading, spacing: 7) {
                    if !diagnoseOnly {
                        Toggle("Isolate the failure if this check fails", isOn: $studio.compare)
                    }
                    if diagnoseOnly || studio.compare {
                        Text(steps(count)).font(.system(size: 12)).foregroundStyle(Ink.muted).lineSpacing(3)
                    }
                }
            } else {
                Text("Select up to six inputs to compare individual branches and pairs.").foregroundStyle(
                    Ink.muted)
            }
            Divider()
            CheckNotice()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(diagnoseOnly ? "Start Comparison" : "Run Check") {
                    if diagnoseOnly { studio.compareAgain() } else { studio.beginCheck() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(
                    !studio.canCheck
                        || (diagnoseOnly
                            ? !studio.matches
                            : studio.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                )
            }
        }
        .padding(26).frame(width: 485)
        .onAppear { active = !diagnoseOnly }
    }

    private func steps(_ count: Int) -> String {
        if diagnoseOnly, let done = studio.evidence?.comparisons.count, done > 0 {
            return "Resume with up to \(count - done) more runs. Previous results for these files are kept."
        }
        if count == 1 { return "One extra run checks the base commit by itself." }
        let selections =
            (studio.preview?.snapshots.count ?? 0) > 2
            ? "the base, each input and then pairs" : "the base and each input"
        return "Up to \(count) extra runs test \(selections). Comparison stops at the first failure."
    }
}
