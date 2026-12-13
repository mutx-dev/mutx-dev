import AppKit
import SwiftUI
import Testing

@testable import MUTX

@MainActor
struct WindowMemoryTests {
    private struct Panel: View {
        @Remembered("panel.choice") private var choice = "first"
        let seen: (String) -> Void

        var body: some View {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(0..<200, id: \.self) { Text("Row \($0)").frame(height: 20) }
                }
                .remembersScroll("panel")
            }
            .frame(width: 200, height: 300)
            .onAppear {
                seen(choice)
                choice = "second"
            }
        }
    }

    /// The main window frees its views while nobody can see it. Built again from the same memory, they come back
    /// with the same choices and scroll position.
    @Test func freedViewsComeBackWhereTheyWere() async throws {
        _ = NSApplication.shared
        let memory = WindowMemory()
        var seen: [String] = []
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 300), styleMask: [.titled], backing: .buffered,
            defer: false)
        // Owned by this test, so closing it mustn't release it a second time.
        window.isReleasedWhenClosed = false
        func build() async throws -> NSScrollView {
            let host = NSHostingView(rootView: Panel { seen.append($0) }.environment(memory))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            return try #require(Self.scrollView(in: host))
        }

        let first = try await build()
        first.contentView.scroll(to: NSPoint(x: 0, y: 1000))
        first.reflectScrolledClipView(first.contentView)
        try await Task.sleep(for: .milliseconds(100))
        #expect(memory.offset("panel")?.y == 1000)

        window.contentView = nil
        let second = try await build()
        #expect(seen == ["first", "second"])
        #expect(second.contentView.bounds.origin.y == 1000)
        window.close()
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }
}
