import SwiftUI
import RxCodeCore

/// A pane's tabs: the fixed Changes tab, then the tabs the user opened, and a
/// New Tab button.
struct InspectorTabStrip<Trailing: View>: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tabToClose: InspectorPanelTab?
    let pane: InspectorTabLayout.Pane
    let actions: InspectorPaneTabActions<InspectorTabDrag>
    let isVisible: (InspectorTabKind) -> Bool
    @ViewBuilder let trailing: Trailing

    var body: some View {
        let tabs = pane.tabs.filter { isVisible($0.kind) }
        HStack(spacing: 4) {
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    HStack(spacing: 3) {
                        ForEach(tabs) { tab in
                            tabButton(tab, tabIDs: tabs.map(\.id)).id(tab.id)
                        }
                        InspectorTabEndDropTarget { actions.move($0, nil) }
                            .frame(minWidth: 24, maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(minHeight: 28, alignment: .leading)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .onChange(of: pane.selectedTabID, initial: true) { _, id in
                    if let id { withAnimation(reduceMotion ? nil : .smooth(duration: 0.2)) { reader.scrollTo(id) } }
                }
            }
            .frame(height: 28)

            WorkspaceTabStripButton(systemImage: "plus", help: "New Tab") {
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.22)) {
                    _ = windowState.inspectorLayout.tabs.open(.launcher, in: pane.id)
                }
            }
            .accessibilityIdentifier("inspector-new-tab")

            trailing
        }
        .alert("Close Tab?", isPresented: Binding(
            get: { tabToClose != nil },
            set: { if !$0 { tabToClose = nil } }
        ), presenting: tabToClose) { tab in
            Button("Close Tab", role: .destructive) { closeTab(tab.id) }
            Button("Cancel", role: .cancel) {}
        } message: { tab in
            let name = title(for: tab.kind)
            switch tab.kind {
            case .thread:
                Text("Closing “\(name)” will discard any unsent draft and attachments in this tab. The thread will stay in History.")
            case .sideChat:
                Text("Closing “\(name)” will discard any unsent draft and attachments in this tab.")
            case .tool(.terminal):
                Text("Closing “\(name)” will end the terminal sessions in this tab.")
            default:
                Text("Close “\(name)” in the right sidebar?")
            }
        }
    }

    private func tabButton(_ tab: InspectorPanelTab, tabIDs: [UUID]) -> some View {
        let close: (() -> Void)? = tab.kind.isClosable ? { tabToClose = tab } : nil
        return InspectorPanelTabButton(
            title: title(for: tab.kind),
            icon: tab.kind.icon,
            identifier: identifier(for: tab.kind),
            isSelected: pane.selectedTabID == tab.id,
            isFocused: windowState.inspectorLayout.tabs.focusedPaneID == pane.id,
            onSelect: { windowState.inspectorLayout.tabs.select(tab.id) },
            onClose: close
        )
        .modifier(InspectorDraggableTab(
            item: InspectorTabDrag(id: tab.id, windowID: windowState.id),
            tabIDs: tabIDs, actions: actions, onClose: close
        ))
    }

    private func closeTab(_ id: UUID) {
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.22)) {
            windowState.inspectorLayout.tabs.close(id)
            windowState.inspectorLayout.tabs.selectVisibleTabs(where: isVisible)
        }
    }

    private func title(for kind: InspectorTabKind) -> String {
        if let id = (kind.threadID ?? kind.sideChat?.sessionID).map(appState.resolveCurrentSessionId),
           let summary = appState.allSessionSummaries.first(where: { $0.id == id }),
           summary.title != ChatSession.defaultTitle, !summary.title.isEmpty {
            return summary.title
        }
        return kind.titleText
    }

    private func identifier(for kind: InspectorTabKind) -> String {
        switch kind {
        case .changes: "inspector-tab-changes"
        case .preview: "inspector-tab-preview"
        case .browser: "inspector-tab-browser"
        case .tool(let tool): "inspector-tab-\(tool.rawValue.lowercased())"
        case .sideChat: "inspector-tab-side-chat"
        case .thread: "inspector-tab-thread"
        case .launcher: "inspector-tab-new"
        }
    }
}

/// One tab in the inspector strip. Closable tabs show their close button on
/// hover and while selected.
private struct InspectorPanelTabButton: View {
    let title: String
    let icon: String
    let identifier: String
    let isSelected: Bool
    let isFocused: Bool
    let onSelect: () -> Void
    let onClose: (() -> Void)?
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(isSelected && isFocused ? ClaudeTheme.accent : ClaudeTheme.textTertiary)
                .frame(width: 14)
            Text(title)
                .font(.system(size: ClaudeTheme.size(12), weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
                .lineLimit(1)
                .frame(maxWidth: 160, alignment: .leading)
            if let onClose {
                WorkspaceTabCloseButton(isVisible: isHovered || isSelected, action: onClose)
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, onClose == nil ? 10 : 5)
        .frame(height: 28)
        .workspaceTabChip(selected: isSelected, hovered: isHovered, emphasized: isFocused)
        .contentShape(.rect(cornerRadius: 7))
        .onTapGesture(perform: onSelect)
        .onHover { isHovered = $0 }
        .help(title)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction(.default, onSelect)
        .accessibilityAction(named: "Close Tab") { onClose?() }
        .accessibilityIdentifier(identifier)
    }
}

// MARK: - HeaderIconButton

struct HeaderIconButton: View {
    let systemImage: String
    let help: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: ClaudeTheme.size(11), weight: .semibold))
                .foregroundStyle(isHovered ? ClaudeTheme.textPrimary : ClaudeTheme.textTertiary)
                .frame(width: 22, height: 22)
                .background(
                    isHovered ? ClaudeTheme.surfaceSecondary : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6)
                )
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { isHovered = $0 }
        .animation(.easeInOut(duration: 0.12), value: isHovered)
    }
}

// MARK: - Empty State Helper

struct InspectorEmptyState: View {
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "doc.badge.plus")
                .font(.system(size: ClaudeTheme.size(32)))
                .foregroundStyle(ClaudeTheme.textTertiary)
            Text(title)
                .font(.system(size: ClaudeTheme.size(14), weight: .semibold))
                .foregroundStyle(ClaudeTheme.textSecondary)
            Text(message)
                .font(.system(size: ClaudeTheme.size(12)))
                .foregroundStyle(ClaudeTheme.textTertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
