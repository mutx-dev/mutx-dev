import AppKit
import SwiftUI

/// What the main window shows, kept outside its views. The window frees its views when it closes or has been out of
/// sight for a while, and they read this back when it is shown again: tabs, charts, open details, searches and
/// scroll positions come back as they were.
@MainActor @Observable
final class WindowMemory {
    fileprivate var values: [String: Any] = [:]
    /// Written while scrolling, read once when a scroll view returns, so it never redraws anything.
    @ObservationIgnored fileprivate var offsets: [String: CGPoint] = [:]

    func offset(_ key: String) -> CGPoint? { offsets[key] }
}

/// Like `@State`, but kept in the window's `WindowMemory` under `key`, so it survives the window freeing its views.
/// Without a memory in the environment (previews, the menu bar panel) it is plain view state.
@MainActor @propertyWrapper
struct Remembered<Value>: DynamicProperty {
    @Environment(WindowMemory.self) private var memory: WindowMemory?
    @State private var local: Value
    private let key: String

    init(wrappedValue: Value, _ key: String) {
        _local = State(initialValue: wrappedValue)
        self.key = key
    }

    var wrappedValue: Value {
        get { memory.flatMap { $0.values[key] as? Value } ?? local }
        nonmutating set {
            if let memory { memory.values[key] = newValue } else { local = newValue }
        }
    }

    var projectedValue: Binding<Value> { Binding(get: { wrappedValue }, set: { wrappedValue = $0 }) }
}

extension View {
    /// Keeps the enclosing scroll view's position in the window's memory under `key` and returns to it when the
    /// view is built again. Apply it to the scroll view's content.
    func remembersScroll(_ key: String) -> some View { background(ScrollMemory(key: key)) }
}

private struct ScrollMemory: NSViewRepresentable {
    let key: String
    @Environment(WindowMemory.self) private var memory: WindowMemory?

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ probe: Probe, context: Context) {
        probe.memory = memory
        probe.key = key
    }

    final class Probe: NSView {
        weak var memory: WindowMemory?
        var key = ""
        /// Until the saved position is back (or someone scrolls first), positions aren't saved, so the first
        /// layout at the top doesn't overwrite it.
        private var restoring = true
        private var moving: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            moving.map(NotificationCenter.default.removeObserver)
            moving = nil
            guard let clip = enclosingScrollView?.contentView else { return }
            clip.postsBoundsChangedNotifications = true
            moving = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.moved() }
            }
        }

        override func layout() {
            super.layout()
            guard restoring, let scroll = enclosingScrollView, let document = scroll.documentView else {
                return
            }
            guard let target = memory?.offsets[key], target != .zero else { return restoring = false }
            // Content often arrives after the first layout; wait until it is tall enough to hold the position.
            guard document.frame.height - scroll.contentView.bounds.height >= target.y else { return }
            scroll.contentView.scroll(to: target)
            scroll.reflectScrolledClipView(scroll.contentView)
            restoring = false
        }

        private func moved() {
            guard let clip = enclosingScrollView?.contentView else { return }
            if restoring {
                // Someone scrolled before the saved position came back; theirs wins.
                guard clip.bounds.origin != .zero else { return }
                restoring = false
            }
            memory?.offsets[key] = clip.bounds.origin
        }
    }
}

/// Reports `false` when the hosting window closes or has been out of sight (covered, minimized, on another Space,
/// or with the display asleep) for `away`, and `true` when it can be seen again. While a sheet is open the views
/// stay, since freeing them would end what the sheet was doing.
struct WindowPresence: NSViewRepresentable {
    var away: TimeInterval = 300
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> Watcher { Watcher(away: away, changed: changed) }
    func updateNSView(_ view: Watcher, context: Context) {}

    final class Watcher: NSView {
        let away: TimeInterval
        let changed: (Bool) -> Void
        private var observation: NSKeyValueObservation?
        private var observers: [NSObjectProtocol] = []
        private var timer: Timer?

        init(away: TimeInterval, changed: @escaping (Bool) -> Void) {
            self.away = away
            self.changed = changed
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            timer?.invalidate()
            guard let window else { return observation = nil }
            observation = window.observe(\.isVisible, options: .new) { [weak self] _, change in
                guard change.newValue == true else { return }
                DispatchQueue.main.async { self?.changed(true) }
            }
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) {
                    [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.timer?.invalidate()
                        self?.changed(false)
                    }
                },
                center.addObserver(
                    forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.occlusionChanged() }
                },
            ]
            // A window that starts out of sight (an app launched hidden) never reports a change.
            occlusionChanged()
        }

        private func occlusionChanged() {
            guard let window else { return }
            if window.occlusionState.contains(.visible) {
                timer?.invalidate()
                timer = nil
                changed(true)
            } else if timer == nil {
                wait()
            }
        }

        private func wait() {
            let timer = Timer(timeInterval: away, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.expired() }
            }
            timer.tolerance = away / 10
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }

        private func expired() {
            timer = nil
            guard let window, !window.occlusionState.contains(.visible) else { return }
            if window.attachedSheet != nil { return wait() }
            changed(false)
        }
    }
}
