import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

struct MobileAgentFirstMessageView: View {
    @EnvironmentObject private var state: MobileAppState
    let agent: AgentHubAgent
    let onStarted: (String) -> Void
    @State private var attachment = MobileAgentAttachmentDraft()
    @State private var text = ""
    @State private var sending = false
    @FocusState private var focused: Bool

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
        .mobileAttachmentFeedback(attachment)
    }

    private var introduction: some View {
        VStack(spacing: 14) {
            MobileAgentAvatar(profile: agent.profile, picture: MobileAgentPictures.image(agent, host: state.pairedDesktopPubkey), size: 72)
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
                    TextField(attachment.hasAttachments ? String(localized: "Add a caption or send") : String(localized: "Message \(agent.profile.displayName)…"), text: $text, axis: .vertical)
                        .lineLimit(1...6)
                        .textFieldStyle(.plain)
                        .padding(.vertical, 7)
                        .focused($focused)
                        .accessibilityIdentifier("agent-first-message-composer")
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
            .glassEffect(.regular, in: .rect(cornerRadius: 24))
        }
        .frame(maxWidth: 820)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func send() {
        let message = trimmed
        guard !sending, !attachment.isPreparing, !message.isEmpty || !attachment.files.isEmpty else { return }
        MobileHaptics.buttonTap()
        focused = false
        text = ""
        guard !attachment.files.isEmpty else {
            withAnimation(.spring(duration: 0.3, bounce: 0.1)) { state.agentOutbox.send(message, to: agent.id) }
            return
        }
        sending = true
        Task {
            // A failure stays on the pending bubble, which offers a retry.
            if let session = try? await attachment.send(caption: message, to: agent, in: state) { onStarted(session) }
            sending = false
        }
    }
}
