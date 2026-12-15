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
    private var session: CleanupSession { lifecycle.session }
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
            MainWindow().environment(session).environment(monitor).environment(tidy).environment(
                lifecycle.permissions
            )
            .preferredColorScheme(colorScheme)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1170, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Cleanup") {
                    tidy.tab = .overview; session.section = .tidy
                }
                .keyboardShortcut("1", modifiers: [.command, .option])
                Button("Storage") { session.section = .storage }
                    .keyboardShortcut("2", modifiers: [.command, .option])
                Button("Usage") { session.section = .usage }
                    .keyboardShortcut("3", modifiers: [.command, .option])
                Divider()
                Button("Worktrees") {
                    tidy.tab = .worktrees; session.section = .tidy
                }
                .keyboardShortcut("4", modifiers: [.command, .option])
                Button("Rules") {
                    tidy.tab = .rules; session.section = .tidy
                }
                .keyboardShortcut("5", modifiers: [.command, .option])
                Button("Activity") {
                    tidy.tab = .activity; session.section = .tidy
                }
                .keyboardShortcut("6", modifiers: [.command, .option])
                Button("Coverage") {
                    tidy.tab = .coverage; session.section = .tidy
                }
                .keyboardShortcut("7", modifiers: [.command, .option])
                Divider()
                Button("Refresh") {
                    switch session.section {
                    case .tidy: tidy.refreshTab()
                    case .storage: monitor.refresh()
                    case .usage: monitor.refreshUsage()
                    }
                }.keyboardShortcut("r").disabled(refreshDisabled)
            }
            CommandGroup(replacing: .help) {
                Link("MUTX Guide", destination: URL(string: "https://mutx.dev/docs")!)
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
                GeneralPreferences().tabItem { Label("General", systemImage: "gearshape") }
                MonitorPreferences().tabItem { Label("Monitoring", systemImage: "internaldrive") }
                AccessPreferences().tabItem { Label("Access", systemImage: "lock.shield") }
            }
            .frame(width: 550, height: 580).tint(Ink.orange)
            .environment(session).environment(monitor).environment(tidy).environment(lifecycle.permissions)
            .preferredColorScheme(colorScheme)
        }
        MenuBarExtra(isInserted: Binding(get: { monitor.menuBarEnabled }, set: { monitor.setMenuBar($0) })) {
            StatusPanel().environment(session).environment(monitor).environment(tidy).environment(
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

    private var refreshDisabled: Bool {
        switch session.section {
        case .tidy: tidy.tab == .coverage ? tidy.measuringCoverage : tidy.busy
        case .storage: monitor.active || monitor.options == nil
        case .usage: monitor.readingUsage || monitor.options?.usage != true
        }
    }

    private func menuIcon(_ icon: NSImage) -> NSImage {
        icon.size = NSSize(width: 19, height: 19)
        return icon
    }
}

/// Owns the app's state so monitoring starts at launch, even when MUTX opens at login without a window.
@MainActor
final class Lifecycle: NSObject, NSApplicationDelegate {
    let session = CleanupSession()
    let monitor = Monitor()
    let tidy = TidyModel()
    let permissions = Permissions()

    override init() {
        super.init()
        tidy.projectFolders = { [session] in session.roots }
        tidy.inCleanup = { [session] in session.section == .tidy }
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
        tidy.attend(NSApp.isActive)
        monitor.attend(NSApp.isActive, deferringStorage: session.section != .storage)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !monitor.menuBarEnabled
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        monitor.stop()
        tidy.stop()
        return .terminateNow
    }
}

/// SwiftUI keeps a closed `Window` scene's view graph alive (about 65 MB for the dashboard) and sends no
/// `onDisappear`, so the window frees its content when it closes or has been out of sight for five minutes, and
/// rebuilds it from `memory` when it can be seen again.
private struct MainWindow: View {
    @Environment(CleanupSession.self) private var session
    @Environment(Monitor.self) private var monitor
    @Environment(TidyModel.self) private var tidy
    @State private var shown = !Lifecycle.startsInMenuBar
    @AppStorage("tidy.onboarded") private var onboarded = false
    @State private var memory = WindowMemory()

    var body: some View {
        ZStack {
            Ink.dashboard
            if shown {
                Group {
                    if !onboarded || monitor.options == nil { Onboarding() } else { Dashboard() }
                }.environment(memory)
            }
        }
        .frame(minWidth: 945, minHeight: 640)
        .ignoresSafeArea()
        .background(WindowPresence { shown = $0 })
        .onChange(of: tidy.requestedScope, initial: true) { _, _ in tidy.scopeChanged() }
        .onChange(of: session.roots) { _, _ in tidy.scopeChanged() }
        .onChange(of: session.section != .storage, initial: true) { _, deferred in
            monitor.deferStorage(deferred)
        }
    }
}
