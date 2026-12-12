import AppKit
import MUTXCore
import SwiftUI

@main
struct MUTXApp: App {
    @State private var studio = Studio()
    @AppStorage("appearance") private var theme = "system"
    @NSApplicationDelegateAdaptor(Lifecycle.self) private var lifecycle

    var colorScheme: ColorScheme? {
        switch theme {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }

    var body: some Scene {
        Window("MUTX", id: "main") {
            Root().environment(studio)
                .preferredColorScheme(colorScheme)
                .onAppear { lifecycle.studio = studio }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1170, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Workspace") { studio.showWorkspace() }
                    .keyboardShortcut("l").disabled(studio.running || studio.opening)
                Button("Manage Workspace…") { studio.sheet = .setup }
                    .disabled(studio.running || studio.catalog.cloning)
                Divider()
                Button("Open Repository…") { studio.chooseFolder() }
                    .keyboardShortcut("o").disabled(studio.running)
                Menu("Open Recent") {
                    ForEach(studio.recent, id: \.self) { path in
                        Button((path as NSString).abbreviatingWithTildeInPath) {
                            studio.open(URL(fileURLWithPath: path, isDirectory: true))
                        }
                    }
                    Divider()
                    Button("Clear Menu") { studio.clearRecent() }
                }.disabled(studio.recent.isEmpty || studio.running)
                Button("Try a Sample") { studio.open() }
                    .keyboardShortcut("o", modifiers: [.command, .shift]).disabled(studio.running)
                Divider()
                Button("Close Repository") { studio.closeRepository() }
                    .keyboardShortcut("w", modifiers: [.command, .shift]).disabled(
                        studio.repository == nil || studio.running)
            }
            CommandMenu("Rehearsal") {
                Button("Refresh") {
                    if studio.showingWorkspace { studio.catalog.refresh() } else { studio.refresh() }
                }.keyboardShortcut("r").disabled(
                    !studio.showingWorkspace && (studio.repository == nil || studio.running))
                Button("Choose Base…") { studio.sheet = .selection }.keyboardShortcut("b").disabled(
                    studio.showingWorkspace || studio.repository == nil || studio.running)
                Divider()
                Button("Show Changes") { studio.tab = .changes }.keyboardShortcut("1").disabled(
                    studio.showingWorkspace || studio.preview == nil)
                Button("Show Checks") { studio.tab = .checks }.keyboardShortcut("2").disabled(
                    studio.showingWorkspace || studio.preview == nil)
                Button("Next File") { studio.stepFile(by: 1) }.keyboardShortcut(
                    "]", modifiers: [.command, .option]
                )
                .disabled(studio.showingWorkspace || studio.tab != .changes || studio.visibleFiles.isEmpty)
                Button("Previous File") { studio.stepFile(by: -1) }.keyboardShortcut(
                    "[", modifiers: [.command, .option]
                )
                .disabled(studio.showingWorkspace || studio.tab != .changes || studio.visibleFiles.isEmpty)
                Button("Changes Since Check…") { studio.sheet = .sinceCheck }
                    .disabled(
                        !studio.canCheck || studio.evidence == nil
                            || studio.evidence?.combined.tree == studio.preview?.merge.tree)
                Divider()
                Button("Run Check…") { studio.sheet = .command }.keyboardShortcut(.return, modifiers: .command)
                    .disabled(!studio.canCheck)
                Button("Stop Check") { studio.stop() }.keyboardShortcut(".").disabled(!studio.running)
                Divider()
                Button("Copy Report…") { studio.sheet = .report }.keyboardShortcut(
                    "c", modifiers: [.command, .shift]
                )
                .disabled(!studio.canShare)
                Button("Export Patch…") { studio.exportPatch() }.keyboardShortcut("e")
                    .disabled(!studio.canCheck || studio.preview?.changes.isEmpty != false)
            }
            CommandGroup(replacing: .help) {
                Button("MUTX Guide") { studio.sheet = .guide }.keyboardShortcut("?", modifiers: .command)
                Link(
                    "Release Notes",
                    destination: URL(string: "https://github.com/mutx-dev/mutx-dev/releases/latest")!)
                Link(
                    "Report an Issue",
                    destination: URL(string: "https://github.com/mutx-dev/mutx-dev/issues/new")!)
            }
        }
        Settings {
            Preferences().environment(studio).preferredColorScheme(colorScheme)
        }
    }
}

final class Lifecycle: NSObject, NSApplicationDelegate {
    weak var studio: Studio?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let tasks = studio?.prepareForExit() ?? []
        // AppKit runs a nested event loop after terminateLater. Don't enqueue
        // another main-actor task just to exit an idle application.
        guard !tasks.isEmpty else { return .terminateNow }
        Task { @MainActor in
            for task in tasks { await task.value }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

private struct Root: View {
    @Environment(Studio.self) private var studio
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dropTarget = false
    @State private var started = false

    var body: some View {
        @Bindable var studio = studio
        ZStack {
            if studio.showingWorkspace {
                ProjectLibrary()
            } else if let repo = studio.repository {
                HStack(spacing: 0) {
                    Sidebar(repo: repo).frame(width: 251)
                    Line(vertical: true)
                    WorkspaceView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(Ink.paper)
            } else {
                Welcome()
            }
            if studio.opening {
                ZStack {
                    Color.black.opacity(0.13)
                    HStack(spacing: 14) {
                        ProgressView().controlSize(.small)
                        Text("Opening repository…")
                    }
                    .padding(22).background(.regularMaterial, in: .rect(cornerRadius: 16)).shadow(
                        color: .black.opacity(0.14), radius: 25)
                }
            }
            if let toast = studio.toast {
                VStack {
                    Spacer()
                    Text(toast).font(.system(size: 12, weight: .medium)).padding(.horizontal, 15).padding(
                        .vertical, 9
                    )
                    .background(.regularMaterial, in: .capsule)
                    .overlay { Capsule().strokeBorder(.primary.opacity(0.1)) }
                    .shadow(color: .black.opacity(0.13), radius: 12, y: 3)
                    .padding(.bottom, 48)
                }.allowsHitTesting(false)
            }
        }
        .frame(minWidth: 945, minHeight: 640)
        .ignoresSafeArea()
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: studio.toast)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: studio.repository != nil)
        .overlay {
            if dropTarget {
                RoundedRectangle(cornerRadius: 16).strokeBorder(Ink.accent, lineWidth: 3).padding(5)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, url.isFileURL, !studio.running else { return false }
            studio.open(url)
            return true
        } isTargeted: {
            dropTarget = $0
        }
        .onOpenURL { url in
            guard url.isFileURL, !studio.running else { return }
            studio.open(url)
        }
        .sheet(item: $studio.sheet) { item in
            switch item {
            case .setup: WorkspaceSetup(catalog: studio.catalog)
            case .command: CommandSheet(diagnoseOnly: false)
            case .compare: CommandSheet(diagnoseOnly: true)
            case .report: ReportSheet()
            case .selection: BaseSheet()
            case .files:
                if let snapshot = studio.preview?.snapshots.first(where: { $0.id == studio.editID }) {
                    FilesSheet(snapshot: snapshot)
                } else {
                    Button("Close") { studio.sheet = nil }.padding(30)
                }
            case .guide: Guide()
            case .sinceCheck: SinceCheckSheet()
            case .alternatives: AlternativesSheet()
            }
        }
        .alert(
            "MUTX", isPresented: Binding(get: { studio.error != nil }, set: { if !$0 { studio.error = nil } })
        ) {
            Button("OK") { studio.error = nil }
        } message: {
            Text(studio.error ?? "")
        }
        .onAppear {
            guard !started else { return }
            started = true
            studio.catalog.start(live: studio.monitorEnabled)
            if CommandLine.arguments.contains("--sample") {
                studio.open()
            } else if !studio.opening && studio.repository == nil {
                studio.showingWorkspace = studio.catalog.configured
            }
        }
    }
}
