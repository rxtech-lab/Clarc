import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// The chat state behind one inspector chat tab. It outlives tab switches so an
/// unsent message and its attachments stay in the composer.
@MainActor
final class InspectorChatSession {
    let window = WindowState()
    let bridge = ChatBridge()
    fileprivate var isConfigured = false
}

/// Chat sessions for one inspector, keyed by tab.
@MainActor
final class InspectorChatStore {
    private var sessions: [UUID: InspectorChatSession] = [:]

    /// The session for a chat tab, created on first use.
    func session(for tabID: UUID) -> InspectorChatSession {
        if let session = sessions[tabID] { return session }
        let session = InspectorChatSession()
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
    ) -> InspectorChatSession {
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

/// Saved threads have their own project and never receive the main thread's context.
struct InspectorThreadView: View {
    let tabID: UUID
    let threadID: String
    let store: InspectorChatStore

    @Environment(AppState.self) private var appState

    var body: some View {
        let session = store.session(for: tabID)
        let id = appState.resolveCurrentSessionId(threadID)
        let available = appState.allSessionSummaries.contains { $0.id == id && !$0.isSideChat }
        Group {
            if !available || session.window.conversationOpening == .unavailable {
                ContentUnavailableView("Conversation Unavailable", systemImage: "bubble.left.and.exclamationmark.bubble.right")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if session.window.currentSessionId == nil {
                ProgressView("Opening Conversation…")
            } else {
                InspectorChatContent(session: session)
            }
        }
        .onChange(of: available, initial: true) { _, available in
            guard available, !session.isConfigured else { return }
            session.isConfigured = true
            session.window.isInspectorThread = true
            session.window.isInitialized = true
            appState.setupChatBridge(session.bridge, for: session.window)
            appState.selectSession(id: id, in: session.window)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inspector-thread")
    }
}

private struct InspectorChatContent: View {
    let session: InspectorChatSession

    var body: some View {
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
    }
}

/// A chat beside the main thread. It sees the main conversation and keeps its
/// own hidden thread, which never appears in the thread list.
struct InspectorSideChatView: View {
    let tabID: UUID
    let chat: InspectorSideChat
    let store: InspectorChatStore

    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var mainWindow

    var body: some View {
        let session = store.session(for: tabID)
        InspectorChatContent(session: session)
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
