import RxCodeCore
import RxCodeChatKit
import SwiftUI
import UIKit

/// Liquid-glass message composer. Renders a send button while idle and a stop
/// button while the desktop reports the session as streaming. Sending while
/// streaming is allowed: the host view buffers the text into a local queue
/// (mirroring the macOS app) and flushes the next entry when the current turn
/// completes.
struct MobileInputBar: View {
    @Binding var text: String
    var isStreaming: Bool
    var onSend: (String) -> Void
    var onStop: () -> Void
    var onResume: (() -> Void)? = nil
    /// Replaces the default "Message…" prompt.
    var prompt: String? = nil
    /// Allows sending an empty draft, for example when comments are queued with it.
    var canSendWithoutText = false
    var clearsTextOnSend = true
    var attachmentDraft: MobileAgentAttachmentDraft?
    var projectCandidates: [ProjectMentionCandidate] = []
    var projectSearchAccountID: String? = nil
    var selectedProjectMentions: Binding<[ProjectMentionSelection]>? = nil
    var messageHistory: (() -> [String])? = nil
    var cloudMembers: [CloudConversationMember]? = nil
    @Environment(MobileCloudState.self) private var cloud
    @State private var projectResults: CloudMentionSearch.Results?
    var sendEnabled = true
    var fieldIdentifier = "chat-input"
    var sendIdentifier = "send-button"

    @State private var borderAnimationProgress: CGFloat = 0
    @State private var shimmerOffset: CGFloat = -1
    @State private var voiceSession = MobileVoiceInputSession()
    @State private var textSelection: TextSelection?
    @State private var fallbackSelectedMentions: [ProjectMentionSelection] = []
    @State private var isInputFocused = false
    @State private var historyNavigation = ComposerMessageHistory()

    /// Subtle warm gradient that mirrors the streaming glow.
    private let gradientColors: [Color] = [
        Color(red: 0.95, green: 0.6, blue: 0.4),
        Color(red: 0.85, green: 0.5, blue: 0.55),
        Color(red: 0.65, green: 0.5, blue: 0.7),
        Color(red: 0.5, green: 0.55, blue: 0.75),
        Color(red: 0.55, green: 0.65, blue: 0.7),
        Color(red: 0.7, green: 0.65, blue: 0.55),
        Color(red: 0.9, green: 0.65, blue: 0.45),
        Color(red: 0.95, green: 0.6, blue: 0.4),
    ]

    private var hasText: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Send is disabled when there's nothing to send. We *do* allow sending
    /// while streaming — the host enqueues the message instead.
    private var isSendDisabled: Bool { !hasText && !canSendWithoutText }
    private var isPreparingAttachments: Bool { attachmentDraft?.isPreparing == true }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if voiceSession.isPresented {
                MobileVoiceCancelButton { text = voiceSession.discard() }
                    .transition(.move(edge: .leading).combined(with: .opacity))
            } else if let attachmentDraft {
                MobileAgentAttachmentMenu(draft: attachmentDraft)
            }

            composer
                .frame(maxWidth: .infinity)
                .projectMentionSuggestions(
                    text: $text,
                    selection: $textSelection,
                    selectedMentions: selectedProjectMentions ?? $fallbackSelectedMentions,
                    candidates: projectCandidates,
                    cloudAccountID: cloudMembers == nil ? projectSearchAccountID : nil,
                    isEnabled: cloudMembers == nil && isInputFocused && voiceSession.mode == .idle
                )

            if isStreaming {
                stopButton
                    .transition(.scale.combined(with: .opacity))
            } else if let onResume {
                Button("Resume", systemImage: "play.fill") {
                    MobileHaptics.buttonTap()
                    onResume()
                }
                .buttonStyle(.glass)
                .accessibilityIdentifier("resume-interrupted-turn")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .mobileKeyboardAvoidanceFallback(isActive: isInputFocused)
        .animation(.easeInOut(duration: 0.15), value: isStreaming)
        .animation(.spring(duration: 0.35, bounce: 0.15), value: voiceSession.mode)
        .anchorPreference(key: MobileAgentMentionPreference.self, value: .bounds) { bounds in
            agentSuggestions(at: bounds)
        }
        .task(id: projectSearch) {
            guard let search = projectSearch else { return }
            do {
                try await Task.sleep(for: .milliseconds(250))
                let matches = try await cloud.searchProjectMentions(search.query, accountID: search.accountID)
                guard !Task.isCancelled, projectSearch == search else { return }
                projectResults = .init(search, matches)
            } catch {
                // Member suggestions and cached account projects remain available.
            }
        }
        .mobileVoiceInput(session: voiceSession, text: $text)
        .onChange(of: voiceSession.mode) { _, mode in
            if mode != .idle { isInputFocused = false }
        }
        .onChange(of: isStreaming) { _, newValue in
            if newValue {
                startBorderAnimation()
                startShimmerAnimation()
            } else {
                borderAnimationProgress = 0
                shimmerOffset = -1
            }
        }
        .onAppear {
            if isStreaming {
                startBorderAnimation()
                startShimmerAnimation()
            }
        }
    }

    private var activeAgentMention: CloudAgentMention? {
        guard let cloudMembers, isInputFocused, voiceSession.mode == .idle,
              textSelection?.isInsertion != false, text.contains("@") else { return nil }
        let cursor = MobileProjectMentionHelper.cursorUTF16Offset(in: text, selection: textSelection)
        return CloudAgentMention(draft: text, cursor: cursor, members: cloudMembers, projects: selectedProjects)
    }

    private var projectSearch: CloudMentionSearch? {
        guard cloudMembers != nil else { return nil }
        return CloudMentionSearch(accountID: projectSearchAccountID, mention: activeAgentMention)
    }

    private var selectedProjects: [ProjectMentionSelection] {
        selectedProjectMentions?.wrappedValue ?? fallbackSelectedMentions
    }

    private func agentSuggestions(at bounds: Anchor<CGRect>) -> MobileAgentMentionPreference.Suggestions? {
        guard let active = activeAgentMention else { return nil }
        let remote = projectResults?.matches(projectSearch) ?? []
        let cached = ProjectMentionCandidate.from(cloudProjects: cloud.projects, scopeID: projectSearchAccountID)
        let projects = remote.isEmpty ? ProjectMentionMatcher.matchingCandidates(for: active.token.query, in: cached) : remote
        let matches = active.options(members: cloudMembers ?? [], projects: projects)
        guard !matches.isEmpty else { return nil }
        return .init(bounds: bounds, matches: matches) { option in
            guard active == activeAgentMention else { return }
            MobileHaptics.buttonTap()
            let result = active.completing(option, projects: selectedProjects)
            selectedProjectMentions?.wrappedValue = result.projects
            text = result.text
            textSelection = TextSelection(insertionPoint: String.Index(utf16Offset: result.cursor, in: result.text))
        }
    }

    // MARK: - Buttons

    private var sendButton: some View {
        MobileComposerButton("Send", systemImage: "arrow.up", style: .accent) {
            sendIfPossible()
        }
        .disabled(isSendDisabled || isPreparingAttachments || !sendEnabled)
        .accessibilityIdentifier(sendIdentifier)
    }

    private var stopButton: some View {
        MobileComposerSideButton(title: "Stop", systemImage: "stop.fill", tint: Color(red: 0.9, green: 0.4, blue: 0.4)) {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onStop()
        }
        .accessibilityIdentifier("stop-button")
    }

    // MARK: - Composer

    /// iMessage-style capsule: the text field and its trailing Mic/Send button are swapped for
    /// recording or review content, while the surrounding bar stays in place.
    private var composer: some View {
        Group {
            switch voiceSession.mode {
            case .idle:
                MobileAttachmentComposerContent(draft: attachmentDraft) {
                    HStack(alignment: .bottom, spacing: 8) {
                        inputField
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if !isSendDisabled {
                            sendButton
                                .transition(.scale.combined(with: .opacity))
                        } else {
                            MobileVoiceMicButton(text: $text, session: voiceSession)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .animation(.snappy(duration: 0.2), value: !isSendDisabled)
                }
                .transition(.blurReplace)
            case .recording:
                MobileVoiceRecordingContent(session: voiceSession)
                    .transition(.blurReplace)
            case .review:
                MobileVoiceReviewContent(session: voiceSession, canSend: sendEnabled && !isPreparingAttachments) {
                    text = voiceSession.draft
                    voiceSession.endReview()
                    sendIfPossible()
                } onEdit: {
                    text = voiceSession.draft
                    voiceSession.endReview()
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        isInputFocused = true
                    }
                }
                .transition(.blurReplace)
            }
        }
        .padding(.leading, voiceSession.mode == .idle ? 6 : 18)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .frame(minHeight: 48)
        // The transcript yields space to the bounded composer as the keyboard opens.
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(isStreaming ? AnyShapeStyle(animatedBackgroundGradient) : AnyShapeStyle(.clear))
        )
        .glassEffect(in: .rect(cornerRadius: 24))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(animatedBorderGradient, lineWidth: 4)
                .blur(radius: 8)
                .opacity(isStreaming ? 0.6 : 0)
        )
        .shadow(
            color: isStreaming
                ? gradientColors[Int(borderAnimationProgress * 7) % 8].opacity(0.4)
                : .clear,
            radius: 12,
            x: 0,
            y: 0
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(voiceSession.mode == .recording ? "voice-input-recording-bar" : "mobile-chat-composer-panel")
    }

    private var inputField: some View {
        let recall: MobileComposerHistoryAction?
        if messageHistory != nil {
            recall = { isUp in self.historyAction(isUp: isUp) }
        } else {
            recall = nil
        }
        return MobileMentionTextField(
            placeholder: placeholder,
            text: $text,
            selection: $textSelection,
            mentions: selectedProjects,
            agentNames: cloudMembers?.flatMap { [$0.name, $0.mentionHandle] } ?? [],
            isFocused: $isInputFocused,
            accessibilityIdentifier: fieldIdentifier,
            historyAction: recall,
            photoAttachments: attachmentDraft
        )
        .padding(.vertical, 7)
    }

    private var placeholder: String {
        if attachmentDraft?.hasAttachments == true { return String(localized: "Add a caption or send") }
        if let prompt { return prompt }
        return isStreaming
            ? String(localized: "Queue a message...")
            : String(localized: "Message…")
    }

    private var animatedBorderGradient: AnyShapeStyle {
        AnyShapeStyle(
            AngularGradient(
                colors: gradientColors,
                center: .center,
                angle: .degrees(borderAnimationProgress * 360)
            )
        )
    }

    private var animatedBackgroundGradient: LinearGradient {
        LinearGradient(
            colors: gradientColors.map { $0.opacity(0.15) },
            startPoint: UnitPoint(x: borderAnimationProgress, y: 0),
            endPoint: UnitPoint(x: borderAnimationProgress + 0.5, y: 1)
        )
    }

    // MARK: - Actions

    private func historyAction(isUp: Bool) -> (@MainActor () -> Void)? {
        guard let messageHistory else { return nil }
        let messages = messageHistory()
        var navigation = historyNavigation
        let recalled = isUp
            ? navigation.previous(in: messages, currentText: text)
            : navigation.next(in: messages)
        guard let recalled else { return nil }
        return {
            historyNavigation = navigation
            text = recalled
            textSelection = TextSelection(insertionPoint: recalled.endIndex)
        }
    }

    private func sendIfPossible() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard sendEnabled, !isPreparingAttachments, !trimmed.isEmpty || canSendWithoutText else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        historyNavigation = ComposerMessageHistory()
        if clearsTextOnSend { text = "" }
        onSend(trimmed)
    }

    private func startBorderAnimation() {
        borderAnimationProgress = 0
        withAnimation(.linear(duration: 2).repeatForever(autoreverses: false)) {
            borderAnimationProgress = 1
        }
    }

    private func startShimmerAnimation() {
        shimmerOffset = -1
        withAnimation(.linear(duration: 1.5).repeatForever(autoreverses: false)) {
            shimmerOffset = 2
        }
    }
}

struct MobileAgentMentionPreference: PreferenceKey {
    struct Suggestions {
        let bounds: Anchor<CGRect>
        let matches: [CloudMentionOption]
        let select: (CloudMentionOption) -> Void
    }

    static var defaultValue: Suggestions? { nil }

    static func reduce(value: inout Suggestions?, nextValue: () -> Suggestions?) {
        value = nextValue() ?? value
    }
}
