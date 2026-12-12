#if os(macOS)
import AppKit
import SwiftUI

/// Floats `toolbar` just above a rectangle of the view it backs, in a child
/// window, so the toolbar is not clipped by scroll views or table rows.
struct SelectionToolbarAnchor<Toolbar: View>: NSViewRepresentable {
    /// The rectangle to float above, in the backed view's coordinates, or
    /// `nil` to hide the toolbar.
    let selectionBounds: CGRect?
    @ViewBuilder let toolbar: () -> Toolbar

    func makeNSView(context: Context) -> SelectionToolbarAnchorView {
        SelectionToolbarAnchorView()
    }

    func updateNSView(_ view: SelectionToolbarAnchorView, context: Context) {
        view.update(rect: selectionBounds, content: AnyView(toolbar()))
    }

    static func dismantleNSView(_ view: SelectionToolbarAnchorView, coordinator: ()) {
        view.hidePanel()
    }
}

final class SelectionToolbarAnchorView: NSView {
    /// Room around the toolbar for its shadow.
    private static let margin: CGFloat = 12
    /// Gap between the toolbar and the selection.
    private static let gap: CGFloat = 2

    private var rect: CGRect?
    private var panel: SelectionToolbarPanel?
    private var host: FirstMouseHostingView?
    private var scrollObserver: NSObjectProtocol?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(rect: CGRect?, content: AnyView) {
        self.rect = rect
        guard rect != nil else {
            hidePanel()
            return
        }
        let padded = AnyView(content.padding(Self.margin))
        if let host {
            host.rootView = padded
        } else {
            let host = FirstMouseHostingView(rootView: padded)
            let panel = SelectionToolbarPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                              backing: .buffered, defer: true)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.contentView = host
            self.host = host
            self.panel = panel
        }
        reposition()
    }

    func hidePanel() {
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        scrollObserver = nil
        guard window != nil else {
            hidePanel()
            return
        }
        if let clip = enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.reposition() }
            }
        }
        reposition()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        reposition()
    }

    private func reposition() {
        guard let rect, let window, let panel, let host else { return }
        // Hide once the selection scrolls out of view.
        if let clip = enclosingScrollView?.contentView,
           !convert(clip.bounds, from: clip).intersects(rect) {
            hidePanel()
            return
        }
        let size = host.fittingSize
        let anchor = window.convertToScreen(convert(rect, to: nil))
        let visibleFrame = window.convertToScreen(convert(visibleRect, to: nil))
        let minX = window.frame.minX - Self.margin
        let maxX = window.frame.maxX + Self.margin - size.width
        let x = min(max(anchor.midX - size.width / 2, minX), max(minX, maxX))
        // Sit just above the selection. When its top has scrolled under the
        // header, stay inside the visible transcript instead.
        let y = min(anchor.maxY + Self.gap - Self.margin, visibleFrame.maxY - size.height + Self.margin)
        panel.appearance = window.effectiveAppearance
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        if panel.parent !== window {
            panel.parent?.removeChildWindow(panel)
            window.addChildWindow(panel, ordered: .above)
        }
        panel.orderFront(nil)
    }
}

private final class SelectionToolbarPanel: NSPanel {
    // Keep the chat window key so the selection stays highlighted.
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class FirstMouseHostingView: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
#endif
