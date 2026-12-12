import RxCodeCore
import SwiftUI
import UniformTypeIdentifiers

nonisolated private struct InspectorThreadItem: InspectorTabTransfer {
    let id: String
    let windowID: UUID
    static let contentType = UTType(exportedAs: "com.rxlab.rxcode.inspector-thread")
}

/// Only windows with an inspector offer this destination.
@Observable
final class InspectorThreadDrag {
    var state = InspectorTabDragState<String>()
}

extension View {
    func threadContextMenu<Menu: View>(
        for id: String, onOpenInInspector: (() -> Void)? = nil, @ViewBuilder menu: @escaping () -> Menu
    ) -> some View {
        modifier(InspectorThreadSource(id: id, onOpen: onOpenInInspector, menu: menu))
    }
}

private struct InspectorThreadSource<Menu: View>: ViewModifier {
    let id: String
    let onOpen: (() -> Void)?
    @ViewBuilder let menu: () -> Menu
    @Environment(InspectorThreadDrag.self) private var drag: InspectorThreadDrag?
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var window

    func body(content: Content) -> some View {
        if let drag {
            content
                .draggable(InspectorThreadItem.self, item: InspectorThreadItem(id: id, windowID: window.id))
                .onDragSessionUpdated { drag.state.update($0, tabID: id) }
                .contextMenu {
                    Button("Open in Right Sidebar", systemImage: "sidebar.right") {
                        appState.openThreadInInspector(id, in: window)
                        onOpen?()
                    }
                    Divider()
                    menu()
                }
        } else {
            content.contextMenu(menuItems: menu)
        }
    }
}

/// Covers native inspector content only while a thread is being dragged.
struct InspectorThreadDropTarget: View {
    var paneID: UUID?
    @Environment(InspectorThreadDrag.self) private var drag: InspectorThreadDrag?
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var window
    @State private var targeted = false

    var body: some View {
        if let drag, let id = drag.state.tabID {
            RoundedRectangle(cornerRadius: 12)
                .fill(.regularMaterial)
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(ClaudeTheme.accent.opacity(targeted ? 1 : 0.5),
                                      style: StrokeStyle(lineWidth: 2, dash: targeted ? [] : [5, 4]))
                        .background(ClaudeTheme.accent.opacity(targeted ? 0.12 : 0))
                }
                .overlay {
                    Label("Open in Right Sidebar", systemImage: "sidebar.right")
                        .font(.headline)
                        .foregroundStyle(ClaudeTheme.textPrimary)
                }
                .padding(6)
                .contentShape(Rectangle())
                .dropDestination(for: InspectorThreadItem.self) { items, _ in
                    guard let item = items.first, item.windowID == window.id, item.id == id else { return false }
                    drag.state.finish()
                    appState.openThreadInInspector(id, paneID: paneID, in: window)
                    return true
                } isTargeted: { targeted = $0 }
        }
    }
}
