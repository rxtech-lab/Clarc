import RxCodeCore
import SwiftUI

struct RightInspectorPanel: View {
    let width: CGFloat
    let toolbarInset: CGFloat

    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @Environment(WorkspaceDesignSession.self) private var design
    @State private var terminals = InspectorTerminalStore()
    @State private var chats = InspectorChatStore()

    private var isShowing: Bool { appState.showRightSidebar }

    /// Side chats show only beside the main thread they belong to.
    private func isVisible(_ kind: InspectorTabKind) -> Bool {
        guard let chat = kind.sideChat else { return true }
        guard let current = windowState.currentSessionId else { return false }
        return appState.resolveCurrentSessionId(chat.parentSessionID) == appState.resolveCurrentSessionId(current)
    }

    var body: some View {
        InspectorPaneStack(layout: Bindable(windowState).inspectorLayout.tabs,
                           accessibilityIdentifier: "inspector-pane", minimumPaneHeight: 208) { pane, actions in
            header(for: pane, actions: actions)
        } content: { pane in
            if isShowing {
                content(for: pane)
            }
        }
        .background(ClaudeTheme.surfaceElevated)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(ClaudeTheme.divider)
                .frame(width: 0.5)
                .allowsHitTesting(false)
        }
        .frame(width: width)
        .opacity(isShowing ? 1 : 0)
        .allowsHitTesting(isShowing)
        .accessibilityHidden(!isShowing)
        .clipped()
        .onChange(of: isShowing) { _, visible in
            if !visible { windowState.inspectorExpanded = false }
        }
        .onChange(of: windowState.inspectorLayout.tabs.tabIDs) { _, ids in
            terminals.retainTabs(ids)
            chats.retainTabs(ids)
            windowState.inspectorRunTaskIDs = windowState.inspectorRunTaskIDs.filter { ids.contains($0.key) }
        }
        .onChange(of: windowState.currentSessionId, initial: true) { _, _ in
            windowState.inspectorLayout.tabs.selectVisibleTabs(where: isVisible)
        }
        .onChange(of: windowState.sideChatSelectionRequest, initial: true) { _, request in
            guard let request else { return }
            windowState.sideChatSelectionRequest = nil
            askInSideChat(request.text)
        }
    }

    @ViewBuilder
    private func content(for pane: InspectorTabLayout.Pane) -> some View {
        if let tab = pane.selectedTab, isVisible(tab.kind) {
            let isFocused = windowState.inspectorLayout.tabs.focusedPaneID == pane.id
            switch tab.kind {
            case .changes:
                ChangesView()
            case .preview:
                let preview = design.preview
                WorkspacePreviewInspector(preview: preview)
                    .id(ObjectIdentifier(preview))
            case .browser:
                WorkspaceBrowserView(isFocused: isFocused)
                    .environment(design.inspectorBrowser)
            case .tool(let tool):
                InspectorContentView(tabID: tab.id, tool: tool, isFocused: isFocused, store: terminals)
                    .id(tab.id)
            case .thread(let id):
                InspectorThreadView(tabID: tab.id, threadID: id, store: chats)
                    .id(tab.id)
            case .sideChat(let chat):
                InspectorSideChatView(tabID: tab.id, chat: chat, store: chats)
                    .id(tab.id)
            case .launcher:
                InspectorLauncherView(tabID: tab.id)
                    .id(tab.id)
            }
        } else {
            InspectorLauncherPlaceholder()
        }
    }

    private func header(for pane: InspectorTabLayout.Pane, actions: InspectorPaneTabActions<InspectorTabDrag>) -> some View {
        let isFirstPane = pane.id == windowState.inspectorLayout.tabs.panes.first?.id
        return InspectorTabStrip(pane: pane, actions: actions, isVisible: isVisible) {
            if isFirstPane {
                panelControls
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 10 + (isFirstPane ? toolbarInset : 0))
        .padding(.bottom, 10)
        .background(ClaudeTheme.surfaceSecondary.opacity(0.4))
        .overlay(alignment: .bottom) { ClaudeThemeDivider() }
    }

    /// Opens the main thread's side chat and attaches the selection to its composer.
    private func askInSideChat(_ text: String) {
        guard let parent = windowState.currentSessionId else { return }
        let tabID = windowState.inspectorLayout.tabs.revealSideChat(for: parent)
        guard case .sideChat(let chat) = windowState.inspectorLayout.tabs.tab(tabID)?.kind else { return }
        let session = chats.configuredSession(for: tabID, chat: chat, appState: appState, mainWindow: windowState)
        session.window.attachments.append(.selection(text))
        session.window.requestInputFocus = true
    }

    @ViewBuilder
    private var panelControls: some View {
        let expanded = windowState.inspectorExpanded
        HeaderIconButton(
            systemImage: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
            help: expanded ? "Exit full width" : "Expand to full width"
        ) {
            if !expanded { windowState.floatingChatMinimized = false }
            windowState.inspectorExpanded.toggle()
        }
        .accessibilityLabel(expanded ? "Exit full width" : "Expand to full width")
        .accessibilityIdentifier("inspector-expand")

        HeaderIconButton(systemImage: "sidebar.right", help: "Hide inspector") {
            windowState.inspectorExpanded = false
            appState.showRightSidebar = false
        }
        .accessibilityLabel("Hide inspector")
    }
}

/// Shown in a pane whose tabs all belong to another thread.
private struct InspectorLauncherPlaceholder: View {
    var body: some View {
        ContentUnavailableView(
            "No Tab Selected",
            systemImage: "sidebar.right",
            description: Text("Choose a tab above, or open a new one.")
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
