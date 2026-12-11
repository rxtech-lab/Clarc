import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI
#if DEBUG
import QuartzCore
#endif

/// Explicit inputs for the native list. Keep captured app state out of its
/// rendering closure so unrelated @Published changes cannot refresh every cell.
struct MobileChatTranscriptSnapshot: Equatable {
    var peer: String = ""
    var agentConversation = false
    let sessionID: String
    var messages: [ChatMessage]
    var isLoadingPrevious: Bool
    var showsEndLoading: Bool
    /// Messages that have not reached the Mac, in the order they were sent.
    var pendingMessages: [PendingMessage] = []
    /// Tool calls waiting for the user's approval, shown as cards after the messages.
    var permissions: [PendingConfirmationPayload] = []
    var isStreaming: Bool
    var isThinking: Bool
    var shouldScrollToBottom: Bool
    var scrollToBottomAnimated: Bool
    var hasMorePrevious: Bool
    var tailSpacer: CGFloat

    struct PendingMessage: Equatable {
        let id: UUID
        let isAttachment: Bool
    }

    @MainActor var showsTyping: Bool {
        agentConversation && pendingMessages.isEmpty && permissions.isEmpty
            && messages.last(where: { $0.role == .user })?.agentHasRead == true
            && ChatTranscriptListItem.agentShowsTyping(messages: messages, isStreaming: isStreaming)
    }

    @MainActor var items: [ChatTranscriptListItem] {
        #if DEBUG
        let start = CACurrentMediaTime()
        #endif
        var rows: [ChatTranscriptListItem] = [.accessory(.init(id: "mobile-top-padding", kind: .topPadding))]
        if isLoadingPrevious {
            rows.append(.accessory(.init(id: "mobile-loading-previous", kind: .loadingPrevious)))
        }
        rows += ChatTranscriptListItem.items(for: messages, agentConversation: agentConversation)
        rows += pendingMessages.map { pending in
            .accessory(.init(id: pending.isAttachment ? MobileChatTranscript.pendingAttachmentAccessoryID : "mobile-outgoing-text",
                             kind: pending.isAttachment ? .custom : .outgoingText, pendingUserMessageID: pending.id))
        }
        rows += permissions.map {
            .accessory(.init(id: MobileChatTranscript.permissionAccessoryPrefix + $0.id, kind: .custom))
        }
        // Keep the footer identity stable as typing and loading indicators appear.
        rows.append(.accessory(.init(id: "mobile-bottom-spacer", kind: .custom)))
        #if DEBUG
        MobileChatPerformanceDiagnostics.record("transcript_build", since: start, messages: messages.count, rows: rows.count)
        #endif
        return rows
    }
}

struct MobileChatTranscript: View, Equatable {
    let state: MobileAppState
    let snapshot: MobileChatTranscriptSnapshot
    @Binding var isAtBottom: Bool
    let loadMorePrevious: () async throws -> Void
    /// Read by the pending row itself so upload progress doesn't rebuild the list.
    var pendingAttachment: MobileAgentAttachmentDraft?
    var agentActions: AgentConversationActions?
    /// Sends a decision on a permission card; returns whether it was sent.
    var respondToPermission: (PendingConfirmationPayload, MobilePermissionDecision) async -> Bool = { _, _ in false }
    @State private var photoWarmer = MobileChatPhotoWarmer()

    static let pendingAttachmentAccessoryID = "mobile-pending-attachment"
    static let permissionAccessoryPrefix = "mobile-permission-"

    static func == (lhs: Self, rhs: Self) -> Bool {
        // The binding and paging action retain their destinations for this
        // session. Session identity is included so navigation replaces them.
        lhs.snapshot == rhs.snapshot
    }

    var body: some View {
        #if DEBUG
        let _ = MobileChatPerformanceDiagnostics.recordTranscriptBodyUpdate()
        #endif
        let items = snapshot.items
        ChatTranscriptList(
            items: items,
            isStreaming: snapshot.isStreaming,
            shouldScrollToBottom: snapshot.shouldScrollToBottom,
            scrollToBottomAnimated: snapshot.scrollToBottomAnimated,
            isAtBottom: $isAtBottom,
            hasMorePrevious: { snapshot.hasMorePrevious },
            loadMorePrevious: loadMorePrevious,
            rowPadding: EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16),
            accessibilityIdentifier: "chat-message-list",
            messageImages: { message, path in
                AnyView(photo(path, in: message)
                    .onAppear { photoWarmer.warm(around: message.id) }
                    .id("\(snapshot.peer)/\(snapshot.sessionID)/\(message.id)/\(path)"))
            },
            agentPhoto: snapshot.agentConversation ? { message, reference in
                AnyView(MobileChatImage(state: state, peer: snapshot.peer, session: snapshot.sessionID,
                                        messageID: message.id, path: reference.filename, attachmentIndex: nil,
                                        usesBubbleStyle: true, remotePhoto: reference)
                    .id(message.id))
            } : nil
        ) { accessory in
            accessoryContent(accessory)
        }
        .environment(\.agentConversationActions, agentActions)
        .onChange(of: items.map(\.id), initial: true) {
            photoWarmer.update(items.flatMap { item -> [MobileChatImage] in
                guard case .message(let message) = item.kind else { return [] }
                return message.localChatImagePaths.map { photo($0, in: message) }
            })
        }
    }

    private func photo(_ path: String, in message: ChatMessage) -> MobileChatImage {
        MobileChatImage(state: state, peer: snapshot.peer,
                        session: snapshot.sessionID, messageID: message.id, path: path,
                        attachmentIndex: message.attachmentPaths.firstIndex { $0.path == path },
                        usesBubbleStyle: message.role == .user && snapshot.agentConversation)
    }

    @ViewBuilder
    private func accessoryContent(_ accessory: ChatTranscriptAccessory) -> some View {
        switch accessory.kind {
        case .topPadding:
            Color.clear.frame(height: 8)
        case .loadingPrevious:
            HStack {
                Spacer()
                ProgressView()
                Spacer()
            }
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .transition(.opacity)
        case .loadingNext, .streamingIndicator:
            MobileStreamingIndicator(isThinking: snapshot.isThinking)
                .transition(.opacity)
        case .endActions:
            EmptyView()
        case .outgoingText:
            if let id = accessory.pendingUserMessageID {
                MobileAgentOutboxRow(outbox: state.agentOutbox, messageID: id)
            }
        case .custom:
            if accessory.id == "mobile-bottom-spacer" {
                VStack(spacing: 0) {
                    if snapshot.showsEndLoading {
                        MobileStreamingIndicator(isThinking: snapshot.isThinking)
                            .padding(.bottom, 12)
                    } else if snapshot.showsTyping {
                        AgentTypingBubble()
                            .padding(.bottom, 12)
                    }
                    Color.clear.frame(height: snapshot.tailSpacer)
                }
            } else if accessory.id == Self.pendingAttachmentAccessoryID, let pendingAttachment {
                MobileAgentPendingSendRow(state: state, draft: pendingAttachment)
            } else if let confirmation = snapshot.permissions.first(where: { Self.permissionAccessoryPrefix + $0.id == accessory.id }),
                      let permission = confirmation.permission {
                MobilePermissionCard(confirmation: confirmation, permission: permission) { decision in
                    await respondToPermission(confirmation, decision)
                }
                // UIKit can assign the same hosting cell to another request.
                .id(confirmation.id)
                .transition(.opacity)
            }
        }
    }
}
