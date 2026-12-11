#if os(macOS)
import AppKit
import Observation
import SwiftUI
import Testing
import RxCodeCore
@testable import RxCodeChatKit

@MainActor
@Observable
private final class MenuFixtureModel {
    var expandedWidth: CGFloat

    init(expandedWidth: CGFloat) {
        self.expandedWidth = expandedWidth
    }
}

@MainActor
struct EmptyStateComposerLayoutTests {
    private struct ResponsiveComposerMenuFixture: View {
        let model: MenuFixtureModel
        let onModeChange: (Bool) -> Void

        var body: some View {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    Color.clear
                        .frame(width: model.expandedWidth, height: 28)
                        .onAppear { onModeChange(true) }
                }
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    Color.clear
                        .frame(width: 32, height: 32)
                        .onAppear { onModeChange(false) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func pumpLayout(host: NSView, window: NSWindow) async throws {
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    @Test func emptyStateExpandsForWideMenuWhenWindowIsWideEnough() async throws {
        let state = WindowState()
        let bridge = ChatBridge()
        let menuModel = MenuFixtureModel(expandedWidth: 640)
        var isExpanded: Bool?

        let view = ChatView(showsStatusLine: false) {
            ResponsiveComposerMenuFixture(model: menuModel) { expanded in
                isExpanded = expanded
            }
        }
        .environment(state)
        .environment(bridge)

        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1020, height: 600),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        try await pumpLayout(host: host, window: window)
        #expect(isExpanded == true)
    }

    @Test func emptyStateKeepsCompactMenuWhenWindowIsTooNarrow() async throws {
        let state = WindowState()
        let bridge = ChatBridge()
        let menuModel = MenuFixtureModel(expandedWidth: 640)
        var isExpanded: Bool?

        let view = ChatView(showsStatusLine: false) {
            ResponsiveComposerMenuFixture(model: menuModel) { expanded in
                isExpanded = expanded
            }
        }
        .environment(state)
        .environment(bridge)

        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 600),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        try await pumpLayout(host: host, window: window)
        #expect(isExpanded == false)
    }

    @Test func emptyStateExpandsWhenWindowResizesFromNarrowToWide() async throws {
        let state = WindowState()
        let bridge = ChatBridge()
        let menuModel = MenuFixtureModel(expandedWidth: 640)
        var isExpanded: Bool?

        let view = ChatView(showsStatusLine: false) {
            ResponsiveComposerMenuFixture(model: menuModel) { expanded in
                isExpanded = expanded
            }
        }
        .environment(state)
        .environment(bridge)

        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 600),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        try await pumpLayout(host: host, window: window)
        #expect(isExpanded == false)

        window.setContentSize(NSSize(width: 1020, height: 600))
        try await pumpLayout(host: host, window: window)
        #expect(isExpanded == true)

        window.setContentSize(NSSize(width: 640, height: 600))
        try await pumpLayout(host: host, window: window)
        #expect(isExpanded == false)
    }

    @Test func emptyStateExpandsWhenMenuGrowsAsynchronously() async throws {
        let state = WindowState()
        let bridge = ChatBridge()
        let menuModel = MenuFixtureModel(expandedWidth: 320)
        var isExpanded: Bool?
        var measuredBottomWidth: CGFloat = 0

        let view = ChatView(showsStatusLine: false, inputAccessory: {
            ResponsiveComposerMenuFixture(model: menuModel) { expanded in
                isExpanded = expanded
            }
        }, bottomAccessory: {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: 1)
                .onGeometryChange(for: CGFloat.self, of: \.size.width) { width in
                    measuredBottomWidth = width
                }
        })
        .environment(state)
        .environment(bridge)

        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1020, height: 600),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        try await pumpLayout(host: host, window: window)
        #expect(isExpanded == true)
        #expect(measuredBottomWidth == 720)

        // Simulate branch name & reasoning levels finishing async load and widening the menu.
        menuModel.expandedWidth = 640
        try await pumpLayout(host: host, window: window)
        #expect(isExpanded == true)
        #expect(measuredBottomWidth > 720)
        #expect(measuredBottomWidth < 1020)
    }
}
#endif
