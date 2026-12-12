import AppKit
import SwiftUI

/// Intercept Select All before AppKit applies it to the sidebar or history list.
struct GitFileSelectAllMonitor: NSViewRepresentable {
    let store: GitWorkflowStore

    func makeNSView(context: Context) -> MonitorView {
        MonitorView(store: store)
    }

    func updateNSView(_ view: MonitorView, context: Context) {}

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.stopMonitoring()
    }

    final class MonitorView: NSView {
        private let store: GitWorkflowStore
        private var monitor: Any?

        init(store: GitWorkflowStore) {
            self.store = store
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, event.window === window, window.attachedSheet == nil,
                      event.charactersIgnoringModifiers?.lowercased() == "a",
                      event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command else { return event }
                if let editor = window.firstResponder as? NSTextView, editor.isEditable { return event }
                guard store.operation == nil else { return nil }
                let staged = store.selection == .localChanges && isStagedListFocused(in: window)
                if store.selection != .localChanges { store.selection = .localChanges }
                store.selectAllFilesInStagedPane = staged
                return nil
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func isStagedListFocused(in window: NSWindow) -> Bool {
            guard let anchor = store.stagedFileList, anchor.window === window,
                  let responder = window.firstResponder as? NSView else { return false }
            // The table may be scrolled, so use its viewport to identify its pane.
            let focus = responder.enclosingScrollView ?? responder
            let area = anchor.convert(anchor.bounds, to: nil).insetBy(dx: -2, dy: -2)
            let focusedArea = focus.convert(focus.visibleRect, to: nil)
            // In a split view SwiftUI's scroll view can extend underneath the
            // sidebar. Its trailing edge still lines up with the file pane.
            let trailingPoint = CGPoint(x: focusedArea.maxX - 1, y: focusedArea.midY)
            return !focusedArea.isEmpty && area.contains(trailingPoint) && focusedArea.height <= area.height
        }
    }
}

struct GitStagedFileListAnchor: NSViewRepresentable {
    let store: GitWorkflowStore

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        store.stagedFileList = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
