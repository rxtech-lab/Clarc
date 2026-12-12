import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// The chat state behind one side chat tab. It outlives tab switches so an
/// unsent message and its attachments stay in the composer.
@MainActor
final class InspectorSideChatSession {
    let window = WindowState()
    let bridge = ChatBridge()
    fileprivate var isConfigured = false
}

/// Side chat sessions for one inspector, keyed by tab.
@MainActor
final class InspectorSideChatStore {
    private var sessions: [UUID: InspectorSideChatSession] = [:]

    /// The session for a side chat tab, created on first use.
    func session(for tabID: UUID) -> InspectorSideChatSession {
        if let session = sessions[tabID] { return session }
        let session = InspectorSideChatSession()
        sessions[tabID] = session
        return session
    }

    /// The session for a side chat tab, set up for its main thread.
    @discardableResult
    func configuredSession(
        for tabID: UUID,
        chat: InspectorSideChat,
        appState: AppState,
        mainWindow: WindowState
    ) -> InspectorSideChatSession {
        let session = session(for: tabID)
        guard !session.isConfigured else { return session }
        session.isConfigured = true
        let window = session.window
        window.selectedProject = mainWindow.selectedProject
        window.sideChatParentSessionID = chat.parentSessionID
        appState.setupChatBridge(session.bridge, for: window)
        session.bridge.supportsSideChat = false

        let saved = chat.sessionID.map(appState.resolveCurrentSessionId)
        if let saved, let summary = appState.allSessionSummaries.first(where: { $0.id == saved }) {
            appState.switchToSession(summary.makeSession(), in: window)
        } else {
            // A new side chat works where its main thread works, with the same model.
            let parent = appState.resolveCurrentSessionId(chat.parentSessionID)
            let selection = appState.effectiveModelSelection(in: mainWindow)
            window.sessionAgentProvider = selection.provider
            window.sessionModel = selection.model
            window.sessionEffort = mainWindow.sessionEffort
            window.sessionPermissionMode = mainWindow.sessionPermissionMode
            if let summary = appState.allSessionSummaries.first(where: { $0.id == parent }),
               let worktree = summary.worktreePath {
                window.pendingWorktreePath = worktree
                window.pendingWorktreeBranch = summary.worktreeBranch
            }
        }
        return session
    }

    func retainTabs(_ ids: Set<UUID>) {
        sessions = sessions.filter { ids.contains($0.key) }
    }
}

/// A chat beside the main thread. It sees the main conversation and keeps its
/// own hidden thread, which never appears in the thread list.
struct InspectorSideChatView: View {
    let tabID: UUID
    let chat: InspectorSideChat
    let store: InspectorSideChatStore

    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var mainWindow

    var body: some View {
        let session = store.session(for: tabID)
        ChatView(showsStatusLine: false, leadingInputAccessory: {
            ChatModelControls()
        }, inputAccessory: {
            EmptyView()
        }, aboveInputAccessory: {
            PermissionQueueBanner()
        }, statusAccessory: {
            EmptyView()
        })
        .environment(\.showsTranscriptMessageSlider, false)
        .modifier(ChatDetailModifiers())
        .environment(session.window)
        .environment(session.bridge)
        .onAppear {
            store.configuredSession(for: tabID, chat: chat, appState: appState, mainWindow: mainWindow)
        }
        .onChange(of: session.window.currentSessionId, initial: true) { _, id in
            guard let id else { return }
            mainWindow.inspectorLayout.tabs.setSideChatSession(id, for: tabID)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inspector-side-chat")
    }
}
