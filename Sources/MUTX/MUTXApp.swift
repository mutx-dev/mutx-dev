import AppKit
import MUTXCore
import SwiftUI

/// Headless modes (CLI, MCP, the LaunchAgent) must run before SwiftUI creates an application.
@main
enum Entry {
    static func main() {
        Headless.launchIfRequested()
        MUTXApp.main()
    }
}

struct MUTXApp: App {
    @AppStorage("appearance") private var theme = "system"
    @AppStorage("menubar.free") private var freeInMenuBar = true
    @NSApplicationDelegateAdaptor(Lifecycle.self) private var lifecycle
    private var studio: Studio { lifecycle.studio }
    private var monitor: Monitor { lifecycle.monitor }
    private var tidy: TidyModel { lifecycle.tidy }

    var colorScheme: ColorScheme? {
        switch theme {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }

    var body: some Scene {
        Window("MUTX", id: "main") {
            MainWindow().environment(studio).environment(monitor).environment(tidy).environment(
                lifecycle.permissions
            )
            .preferredColorScheme(colorScheme)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1170, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Tidy") { studio.section = .tidy }
                    .keyboardShortcut("1", modifiers: [.command, .option])
                Button("Storage") { studio.section = .storage }
                    .keyboardShortcut("2", modifiers: [.command, .option])
                Button("Usage") { studio.section = .usage }
                    .keyboardShortcut("3", modifiers: [.command, .option])
                Divider()
                Button("Workspace") { studio.showWorkspace() }
                    .keyboardShortcut("l").disabled(studio.running || studio.opening)
                Button("Manage Workspace…") {
                    studio.section = .projects; studio.sheet = .setup
                }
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
                    if studio.section != .projects {
                        monitor.refresh()
                        tidy.refresh()
                    } else if studio.showingWorkspace {
                        studio.catalog.refresh()
                    } else {
                        studio.refresh()
                    }
                }.keyboardShortcut("r").disabled(
                    studio.section == .projects
                        ? (!studio.showingWorkspace && (studio.repository == nil || studio.running))
                        : monitor.active || monitor.options == nil)
                Button("Choose Base…") { studio.sheet = .selection }.keyboardShortcut("b").disabled(
                    studio.section != .projects || studio.showingWorkspace || studio.repository == nil
                        || studio.running)
                Divider()
                Button("Show Changes") { studio.tab = .changes }.keyboardShortcut("1").disabled(
                    studio.section != .projects || studio.showingWorkspace || studio.preview == nil)
                Button("Show Checks") { studio.tab = .checks }.keyboardShortcut("2").disabled(
                    studio.section != .projects || studio.showingWorkspace || studio.preview == nil)
                Button("Next File") { studio.stepFile(by: 1) }.keyboardShortcut(
                    "]", modifiers: [.command, .option]
                )
                .disabled(
                    studio.section != .projects || studio.showingWorkspace || studio.tab != .changes
                        || studio.visibleFiles.isEmpty)
                Button("Previous File") { studio.stepFile(by: -1) }.keyboardShortcut(
                    "[", modifiers: [.command, .option]
                )
                .disabled(
                    studio.section != .projects || studio.showingWorkspace || studio.tab != .changes
                        || studio.visibleFiles.isEmpty)
                Button("Changes Since Check…") { studio.sheet = .sinceCheck }
                    .disabled(
                        studio.section != .projects || !studio.canCheck || studio.evidence == nil
                            || studio.evidence?.combined.tree == studio.preview?.merge.tree)
                Divider()
                Button("Run Check…") { studio.sheet = .command }.keyboardShortcut(.return, modifiers: .command)
                    .disabled(studio.section != .projects || !studio.canCheck)
                Button("Stop Check") { studio.stop() }.keyboardShortcut(".").disabled(!studio.running)
                Divider()
                Button("Copy Report…") { studio.sheet = .report }.keyboardShortcut(
                    "c", modifiers: [.command, .shift]
                )
                .disabled(studio.section != .projects || !studio.canShare)
                Button("Export Patch…") { studio.exportPatch() }.keyboardShortcut("e")
                    .disabled(
                        studio.section != .projects || !studio.canCheck
                            || studio.preview?.changes.isEmpty != false)
            }
            CommandGroup(replacing: .help) {
                Link("MUTX Guide", destination: URL(string: "https://mutx.dev/docs")!)
                Button("Git Project Help") { studio.sheet = .guide }.keyboardShortcut("?", modifiers: .command)
                Link(
                    "Release Notes",
                    destination: URL(string: "https://github.com/mutx-dev/mutx-dev/releases/latest")!)
                Link(
                    "Report an Issue",
                    destination: URL(string: "https://github.com/mutx-dev/mutx-dev/issues/new")!)
            }
        }
        Settings {
            TabView {
                MonitorPreferences().tabItem { Label("Monitoring", systemImage: "internaldrive") }
                AccessPreferences().tabItem { Label("Access", systemImage: "lock.shield") }
                Preferences().tabItem { Label("General", systemImage: "gearshape") }
            }
            .frame(width: 550, height: 580)
            .environment(studio).environment(monitor).environment(tidy).environment(lifecycle.permissions)
            .preferredColorScheme(colorScheme)
        }
        MenuBarExtra(isInserted: Binding(get: { monitor.menuBarEnabled }, set: { monitor.setMenuBar($0) })) {
            StatusPanel().environment(studio).environment(monitor).environment(tidy).environment(
                lifecycle.permissions
            )
            .preferredColorScheme(colorScheme)
        } label: {
            HStack(spacing: 4) {
                if let url = Bundle.main.url(forResource: "Mark", withExtension: "png"),
                    let icon = NSImage(contentsOf: url)
                {
                    Image(nsImage: menuIcon(icon)).renderingMode(.template)
                } else {
                    Image(systemName: "internaldrive")
                }
                if freeInMenuBar, let free = tidy.free {
                    Text(Readout.size(free)).monospacedDigit()
                }
            }.accessibilityLabel("MUTX")
        }.menuBarExtraStyle(.window)
    }

    private func menuIcon(_ icon: NSImage) -> NSImage {
        icon.size = NSSize(width: 19, height: 19)
        return icon
    }
}

/// Owns the app's state so monitoring starts at launch, even when MUTX opens at login without a window.
@MainActor
final class Lifecycle: NSObject, NSApplicationDelegate {
    let studio = Studio()
    let monitor = Monitor()
    let tidy = TidyModel()
    let permissions = Permissions()

    override init() {
        super.init()
        tidy.projectFolders = { [studio] in studio.catalog.roots }
        tidy.bollard = { [monitor] in monitor.options?.bollard == true }
        tidy.minutes = { [monitor] in monitor.options?.minutes ?? 30 }
        tidy.alerts = { [monitor] in monitor.options?.alerts == true }
    }

    /// A login launch belongs in the menu bar; a window would interrupt the person signing in. Launching with
    /// `--args -launchInMenuBar YES` starts the same way, which `Tools/budget.sh` uses to measure a closed window.
    private(set) static var startsInMenuBar = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let login = event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        Self.startsInMenuBar =
            monitor.menuBarEnabled && (login || UserDefaults.standard.bool(forKey: "launchInMenuBar"))
        let dock = UserDefaults.standard.object(forKey: "app.dock") as? Bool ?? true
        if !dock && monitor.menuBarEnabled { NSApp.setActivationPolicy(.accessory) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        monitor.start()
        tidy.start()
        studio.catalog.start(live: studio.monitorEnabled)
        // Surveys and file watching are for someone looking at MUTX; in the background it should cost nothing.
        let center = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            center.addObserver(self, selector: #selector(activeChanged), name: name, object: nil)
        }
        activeChanged()
        Task { await permissions.refresh() }
        if Self.startsInMenuBar {
            // Matched by role, not identifier: the status item's window can't become main, the app window can.
            DispatchQueue.main.async {
                NSApp.windows.filter { $0.canBecomeMain && !($0 is NSPanel) }.forEach { $0.close() }
            }
        }
    }

    @objc private func activeChanged() {
        studio.setAwake(NSApp.isActive)
        monitor.attend(NSApp.isActive)
        tidy.attend(NSApp.isActive)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !monitor.menuBarEnabled
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        monitor.stop()
        tidy.stop()
        let tasks = studio.prepareForExit()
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

/// SwiftUI keeps a closed `Window` scene's view graph alive (about 20 MB for Root) and sends no
/// `onDisappear`, so the window drops its content when it closes and rebuilds it when it is shown again.
private struct MainWindow: View {
    @Environment(Studio.self) private var studio
    @State private var shown = !Lifecycle.startsInMenuBar
    @State private var started = false

    var body: some View {
        ZStack {
            Ink.paper
            if shown { Root() }
        }
        .background(Visibility { shown = $0 })
        .onOpenURL { url in
            guard url.isFileURL, !studio.running else { return }
            studio.open(url)
        }
        .onAppear {
            guard !started else { return }
            started = true
            if CommandLine.arguments.contains("--sample") {
                studio.open()
            } else if !studio.opening && studio.repository == nil {
                studio.showingWorkspace = studio.catalog.configured
            }
        }
    }
}

/// Reports `false` when the hosting window closes and `true` when it is ordered in again. Minimizing or hiding
/// keeps the content.
private struct Visibility: NSViewRepresentable {
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> Watcher { Watcher(changed: changed) }
    func updateNSView(_ view: Watcher, context: Context) {}

    final class Watcher: NSView {
        let changed: (Bool) -> Void
        private var observation: NSKeyValueObservation?
        private var closing: NSObjectProtocol?

        init(changed: @escaping (Bool) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            closing.map(NotificationCenter.default.removeObserver)
            closing = nil
            guard let window else { return observation = nil }
            observation = window.observe(\.isVisible) { [weak self] window, _ in
                guard window.isVisible else { return }
                DispatchQueue.main.async { self?.changed(true) }
            }
            closing = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.changed(false) }
            }
        }
    }
}

private struct Root: View {
    @Environment(Studio.self) private var studio
    @Environment(Monitor.self) private var monitor
    @AppStorage("tidy.onboarded") private var onboarded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dropTarget = false

    var body: some View {
        @Bindable var studio = studio
        ZStack {
            if studio.section != .projects {
                if !onboarded || monitor.options == nil { Onboarding() } else { Dashboard() }
            } else if studio.showingWorkspace {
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
    }
}
