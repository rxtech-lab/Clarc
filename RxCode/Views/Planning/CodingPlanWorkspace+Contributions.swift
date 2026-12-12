import RxCodeChatKit
import RxCodeCore
import SwiftUI

extension CodingPlanWorkspace {
    func recordedContribution(_ message: CodingPlan.Contribution, visibleExplanations: Set<String>) -> some View {
        let index = message.versionID.flatMap { id in plan.versions.firstIndex { $0.id == id } }
        return contribution(role: message.role, model: message.model, review: message.isReview, tools: message.toolCalls ?? [],
                            visibleExplanations: visibleExplanations) {
            if message.isReview {
                reviewFeedback(CodingPlanReview(message.text), live: false, applied: index.map { plan.versions[$0].edits } ?? [])
            } else if index == nil {
                if message.isUserMessage {
                    CodingPlanUserMessage(text: message.debateText)
                } else {
                    agentFeedback(message.text, expandsHorizontally: false)
                }
            }
            if index != nil, !message.isReview, let briefing = message.briefing { agentFeedback(briefing) }
            if let index { planChip(versionAt: index, fromUser: message.model == nil) }
            if let id = message.storyboardVersionID, let target = plan.versions.first(where: { $0.id == id }) {
                Button("Open Storyboard", systemImage: "rectangle.split.2x2") {
                    storyboard = .init(versionID: target.id)
                }
                .accessibilityIdentifier("coding-plan-open-storyboard")
            }
        }
    }

    func liveContribution(_ step: CodingPlan.Step, visibleExplanations: Set<String>) -> some View {
        let speaker = plan.speaker(for: step)
        return contribution(role: speaker.role, model: speaker.model, review: step.proposesEdits,
                            tools: room.liveTurn.toolCalls, visibleExplanations: visibleExplanations, live: true) {
            if step.writesPlan {
                if let briefing = room.liveBroadcast.briefing { agentFeedback(briefing) }
                planChip(versionAt: nil)
            } else if step.proposesEdits {
                let review = CodingPlanReview(room.liveText)
                let edits = review.applying(to: plan.versions.last?.markdown ?? "").edits
                reviewFeedback(review, live: true, applied: edits)
                if !edits.isEmpty { planChip(versionAt: nil) }
            } else if !room.liveText.isEmpty {
                agentFeedback(room.liveText, live: true)
            }
        }
    }

    @ViewBuilder private func reviewFeedback(_ review: CodingPlanReview, live: Bool, applied: [CodingPlanReview.Edit]) -> some View {
        agentFeedback(review.commentary, live: live)
        // Suggestions without an exact match stay in the debate for the host to consider.
        let unmatched = review.edits.filter { proposal in
            !applied.contains { $0.original == proposal.original && $0.replacement == proposal.replacement }
        }
        ForEach(Array(unmatched.enumerated()), id: \.offset) { _, edit in
            TrackedPlanMarkdown(markdown: edit.replacement,
                                edits: [.init(original: edit.original, replacement: edit.replacement, offset: 0, comment: edit.comment)],
                                animateEdits: live, compact: true)
        }
    }

    @ViewBuilder private func agentFeedback(_ text: String, live: Bool = false, expandsHorizontally: Bool = true) -> some View {
        let markdown = CodingPlanReview.feedbackMarkdown(text, streaming: live)
        if !markdown.isEmpty {
            MarkdownContentView(text: markdown, style: .rxCodeCompact, fadeNewText: live && !reduceMotion,
                                expandsHorizontally: expandsHorizontally)
        }
    }

    private func planChip(versionAt index: Int?, fromUser: Bool = false) -> some View {
        let item = index.map { plan.versions[$0] }
        let title = if let index, let item { "v\(index + 1) · \(item.title)" } else { "Live plan" }
        let selected = item.map { !followsLive && version?.id == $0.id } ?? followsLive
        let tint = fromUser ? ClaudeTheme.userBubbleText : ClaudeTheme.accent
        return Button {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                selectedVersionID = item?.id
                compactPane = 1
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "doc.text")
                    .accessibilityHidden(true)
                Text(title).lineLimit(1)
                Image(systemName: "chevron.right").imageScale(.small).accessibilityHidden(true)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(fromUser ? ClaudeTheme.userBubbleText : ClaudeTheme.accentText)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(tint.opacity(selected ? 0.18 : 0.07), in: Capsule())
            .overlay { Capsule().strokeBorder(tint.opacity(selected ? 0.65 : 0.28), lineWidth: 1) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Open \(title) in the plan pane")
        .accessibilityHint("Opens this version in the plan pane")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(index.map { "coding-plan-chip-\($0 + 1)" } ?? "coding-plan-chip-live")
    }

    func contribution<Content: View>(role: String, model: AgentModel?, review: Bool = false,
                                              tools: [ToolCall] = [], visibleExplanations: Set<String> = [],
                                              live: Bool = false, @ViewBuilder content: () -> Content) -> some View {
        let otherTools = tools.filter { !visibleExplanations.contains($0.id) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: model == nil ? "person.circle" : review ? "text.bubble" : "pencil.and.outline")
                    .foregroundStyle(model == nil ? ClaudeTheme.userBubbleText : ClaudeTheme.accentText)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 7) {
                        Text(role).font(.subheadline.weight(.semibold))
                            .foregroundStyle(model == nil ? ClaudeTheme.userBubbleText : ClaudeTheme.textPrimary)
                        if live {
                            AnimatedDotsView()
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("\(role) is responding")
                                .accessibilityIdentifier("coding-plan-streaming-dots")
                        }
                    }
                    if let model {
                        Text(appState.modelDisplayLabel(model.id, provider: model.provider))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            ForEach(tools.filter { visibleExplanations.contains($0.id) }) { call in
                DisclosureGroup("Interactive overview") {
                    JSONUIToolCard(toolCall: call, isStreaming: live).padding(.top, 6)
                }
                .font(.subheadline)
            }
            if !otherTools.isEmpty { ToolActivityGroupView(tools: otherTools, isStreaming: live) }
            content()
        }
        .bubbleStyle(model == nil ? .user : .assistant)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(model == nil ? "coding-plan-user-bubble" : "coding-plan-agent-bubble")
        .padding(model == nil ? .leading : .trailing, 12)
        .frame(maxWidth: .infinity, alignment: model == nil ? .trailing : .leading)
    }
}
