import RxCodeCore
import RxCodeChatKit
import RxCodeSync
import SwiftUI

/// Keep draft edits local so typing does not rebuild the transcript or refresh
/// its collection view cells. MobileInputBar clears the draft before sending.
struct MobileChatComposer: View {
    @Environment(\.isAgentConversation) private var isAgentConversation
    @EnvironmentObject private var state: MobileAppState
    @Environment(MobileCloudState.self) private var cloud
    let sessionID: String
    let attachment: MobileAgentAttachmentDraft
    let attachmentAgent: AgentHubAgent?
    @Binding var replyQuote: String?
    let isStreaming: Bool
    let onSend: (String, [UUID], [String]) async -> Bool
    let onStop: () -> Void
    let onResume: (() -> Void)?
    @State private var text = ""
    @State private var selectedProjectMentions: [ProjectMentionSelection] = []
    @State private var deliveryFailed = false

    private var projectCandidates: [ProjectMentionCandidate] {
        guard cloud.projectSearchAccountID == nil else { return [] }
        return ProjectMentionCandidate.from(projects: state.projects, scopeID: state.pairedDesktopPubkey)
    }

    var body: some View {
        VStack(spacing: 6) {
            if isAgentConversation, let quote = replyQuote {
                AgentReplyComposerPreview(quote: quote) {
                    MobileHaptics.buttonTap()
                    withAnimation(.snappy(duration: 0.2)) { replyQuote = nil }
                }
                .padding(.horizontal, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            MobileInputBar(text: $text, isStreaming: isStreaming, onSend: { message in
                let quote = isAgentConversation ? replyQuote : nil
                let reconciled = ProjectMentionMatcher.reconcileSelections(selectedProjectMentions, in: message)
                let projectIDs = reconciled.filter { $0.scope == .macWorkspace }.compactMap(\.uuid)
                let cloudProjectIDs = reconciled.filter {
                    $0.scope == .flowcyAccount && $0.scopeID == cloud.projectSearchAccountID
                }.map(\.id)
                selectedProjectMentions = []
                if !attachment.files.isEmpty, let agent = attachmentAgent {
                    // The message moves into the transcript as a pending bubble,
                    // which reports progress and offers a retry if it fails.
                    if quote != nil { withAnimation(.snappy(duration: 0.2)) { replyQuote = nil } }
                    let caption = quote.map { AgentMessageMarkup.reply(to: $0, text: message) } ?? message
                    Task { _ = try? await attachment.send(caption: caption, to: agent, referencedProjectIDs: projectIDs, referencedCloudProjectIDs: cloudProjectIDs, in: state) }
                    return
                }
                if quote != nil { withAnimation(.snappy(duration: 0.2)) { replyQuote = nil } }
                Task {
                    if !(await onSend(quote.map { AgentMessageMarkup.reply(to: $0, text: message) } ?? message, projectIDs, cloudProjectIDs)), isAgentConversation {
                        text = text.isEmpty ? message : message + "\n" + text
                        selectedProjectMentions = reconciled
                        replyQuote = quote
                        deliveryFailed = true
                        MobileHaptics.connectionError()
                    }
                }
            }, onStop: onStop, onResume: onResume, canSendWithoutText: attachment.hasAttachments,
               attachmentDraft: attachmentAgent == nil ? nil : attachment,
               projectCandidates: projectCandidates, projectSearchAccountID: cloud.projectSearchAccountID,
               selectedProjectMentions: $selectedProjectMentions,
               messageHistory: isAgentConversation ? {
                   ComposerMessageHistory.agentMessages(in: state.messages(sessionID: sessionID))
               } : nil)
        }
        .mobileAttachmentFeedback(attachment)
        .animation(.snappy(duration: 0.2), value: replyQuote)
        .alert("Could Not Send Message", isPresented: $deliveryFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Your draft is saved in the composer. Reconnect to your Mac to send it.")
        }
    }
}
