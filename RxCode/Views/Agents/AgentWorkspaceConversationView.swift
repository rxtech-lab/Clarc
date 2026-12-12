import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct AgentWorkspaceConversationView: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var window
    @Binding var sidebarVisible: Bool
    var cloud: DesktopCloudConversationContext? = nil

    private var project: Project? { window.selectedProject }
    private var namedConversation: Bool {
        guard let project else { return false }
        return appState.agentOwning(projectId: project.id)?.role == .conversation
    }

    var body: some View {
        Group {
            if let cloud {
                DesktopCloudConversationView(sidebarVisible: $sidebarVisible, context: cloud)
            } else {
                workspaceConversation
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agents-conversation-view")
    }

    private var workspaceConversation: some View {
        let sessionID = window.currentSessionId
        return VStack(spacing: 0) {
            AgentPageHeader(sidebarVisible: $sidebarVisible) {
                if let project, !project.isGlobalChat {
                    Label(project.name, systemImage: "folder")
                        .lineLimit(1)
                        .help(project.path)
                } else {
                    Text("Conversations").font(.headline)
                }
            } trailing: {
                if !namedConversation, project?.isGlobalChat == false {
                    BranchPickerChip()
                }
                if !sidebarVisible { AgentWorkspaceNewChatButton() }
                ChatCreationMenu()
            }
            ClaudeThemeDivider()
            ChatView(leadingInputAccessory: {
                ChatModelControls()
            }, inputAccessory: {
                ChatPermissionMenu()
            }, aboveInputAccessory: {
                VStack(spacing: 8) {
                    AgentConfirmationBanner()
                    PermissionQueueBanner()
                    ComputerUsePreviewBanner()
                    if project?.isGlobalChat == false { ThreadDiffBanner() }
                }
            }, statusAccessory: {
                ThreadUsageStatusAccessory()
            })
            .environment(\.isAgentConversation, namedConversation)
            .environment(\.showsTranscriptMessageSlider, false)
            .modifier(DesktopAgentPhotoRendering())
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .agentMessageDeletion(conversationID: sessionID, enabled: namedConversation && sessionID != nil) { deletion in
                guard let sessionID else { return }
                try await appState.deleteAgentConversationMessage(deletion, in: sessionID)
            }
            .modifier(ChatDetailModifiers())
        }
    }
}

struct AgentWorkspaceNewChatButton: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var window

    var body: some View {
        Button {
            appState.startWorkspaceChat(in: window)
        } label: {
            Label("New Chat", systemImage: "square.and.pencil")
                .labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .help("New Chat")
        .accessibilityIdentifier("agents-new-chat")
    }
}

struct ConversationOpeningView: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var window

    var body: some View {
        Group {
            if window.conversationOpening == .benchmarkMemberUnavailable {
                ContentUnavailableView(
                    "Conversation Unavailable", systemImage: "bubble.left.and.exclamationmark.bubble.right",
                    description: Text("Choose another agent from the benchmark history.")
                )
                .accessibilityIdentifier("conversation-unavailable")
            } else if window.conversationOpening == .unavailable {
                ContentUnavailableView {
                    Label("Conversation Unavailable", systemImage: "bubble.left.and.exclamationmark.bubble.right")
                } description: {
                    Text("Choose another conversation from history or start a new chat.")
                } actions: {
                    Button("New Chat") { appState.startWorkspaceChat(in: window) }
                }
                .accessibilityIdentifier("conversation-unavailable")
            } else {
                ProgressView("Opening Conversation…")
                    .accessibilityIdentifier("conversation-loading")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
