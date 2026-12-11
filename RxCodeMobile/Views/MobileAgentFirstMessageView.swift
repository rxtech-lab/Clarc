import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

struct MobileAgentFirstMessageView: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(MobileCloudState.self) private var cloud
    let agent: AgentHubAgent
    let onStarted: (String) -> Void
    @State private var attachment = MobileAgentAttachmentDraft()
    @State private var text = ""
    @State private var textSelection: TextSelection?
    @State private var selectedProjectMentions: [ProjectMentionSelection] = []
    @State private var sending = false
    @State private var focused = false

    private var projectCandidates: [ProjectMentionCandidate] {
        guard cloud.projectSearchAccountID == nil else { return [] }
        return ProjectMentionCandidate.from(projects: state.projects, scopeID: state.pairedDesktopPubkey)
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            let pendingTexts = state.agentOutbox.messages(for: agent.id)
            if pendingTexts.isEmpty {
                introduction
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        introduction
                            .padding(.vertical, 32)
                        ForEach(pendingTexts) { MobileAgentOutboxRow(outbox: state.agentOutbox, messageID: $0.id) }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                }
                .defaultScrollAnchor(.bottom)
            }
            if attachment.pending != nil {
                MobileAgentPendingSendRow(state: state, draft: attachment, onDelivered: onStarted)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { focused = false }
        .safeAreaBar(edge: .bottom) { composer }
        .mobileProjectMentionOverlay()
        .mobileAttachmentFeedback(attachment)
    }

    private var introduction: some View {
        VStack(spacing: 14) {
            MobileAgentAvatar(profile: agent.profile, agent: agent, state: state, size: 72)
            Text(agent.profile.displayName).font(.title2.bold())
            Text(agent.profile.roleSummary.isEmpty
                 ? String(localized: "Say hello to start the conversation. It carries on between your Mac and this phone.")
                 : agent.profile.roleSummary)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            if !agent.modelLabel.isEmpty {
                Label(agent.modelLabel, systemImage: "cpu")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            MobileAgentAttachmentMenu(draft: attachment)
                .disabled(sending)
            MobileAttachmentComposerContent(draft: attachment) {
                HStack(alignment: .bottom, spacing: 8) {
                    MobileMentionTextField(
                        placeholder: attachment.hasAttachments ? String(localized: "Add a caption or send") : String(localized: "Message \(agent.profile.displayName)…"),
                        text: $text,
                        selection: $textSelection,
                        mentions: selectedProjectMentions,
                        isFocused: $focused,
                        accessibilityIdentifier: "agent-first-message-composer",
                        photoAttachments: attachment
                    )
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if !trimmed.isEmpty || attachment.hasAttachments {
                        MobileComposerButton("Send", systemImage: "arrow.up", style: .accent) { send() }
                            .disabled(sending || attachment.isPreparing)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
            }
            .animation(.snappy(duration: 0.2), value: trimmed.isEmpty)
            .padding(.leading, 6)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .frame(minHeight: 48)
            .fixedSize(horizontal: false, vertical: true)
            .glassEffect(.regular, in: .rect(cornerRadius: 24))
            .projectMentionSuggestions(
                text: $text,
                selection: $textSelection,
                selectedMentions: $selectedProjectMentions,
                candidates: projectCandidates,
                cloudAccountID: cloud.projectSearchAccountID,
                isEnabled: focused && !sending
            )
        }
        .frame(maxWidth: 820)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .mobileKeyboardAvoidanceFallback(isActive: focused)
    }

    private func send() {
        let message = trimmed
        guard !sending, !attachment.isPreparing, !message.isEmpty || !attachment.files.isEmpty else { return }
        MobileHaptics.buttonTap()
        let reconciled = ProjectMentionMatcher.reconcileSelections(selectedProjectMentions, in: message)
        let projectIDs = reconciled.filter { $0.scope == .macWorkspace }.compactMap(\.uuid)
        let cloudProjectIDs = reconciled.filter {
            $0.scope == .flowcyAccount && $0.scopeID == cloud.projectSearchAccountID
        }.map(\.id)
        focused = false
        text = ""
        selectedProjectMentions = []
        guard !attachment.files.isEmpty else {
            withAnimation(.spring(duration: 0.3, bounce: 0.1)) {
                state.agentOutbox.send(message, to: agent.id, referencedProjectIDs: projectIDs, referencedCloudProjectIDs: cloudProjectIDs)
            }
            return
        }
        sending = true
        Task {
            // A failure stays on the pending bubble, which offers a retry.
            if let session = try? await attachment.send(caption: message, to: agent, referencedProjectIDs: projectIDs, referencedCloudProjectIDs: cloudProjectIDs, in: state) {
                onStarted(session)
            }
            sending = false
        }
    }
}
