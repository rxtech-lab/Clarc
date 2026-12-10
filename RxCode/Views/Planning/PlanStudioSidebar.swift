import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// The refinement chat beside a studio. Comments left on a scene or an element queue above the
/// composer and go to the agent with the next message.
struct PlanStudioSidebar: View {
    struct ModelControl: View {
        let host: AgentModel
        let selection: AgentModel?
        let sections: [AgentModelSection]
        let isEnabled: Bool
        let select: (AgentModel?) -> Void

        var body: some View {
            let model = selection ?? host
            let title = model.provider == .codex ? "Codex · \(model.displayName)" : model.displayName
            Menu {
                Button {
                    select(nil)
                } label: {
                    if selection == nil {
                        Text("Use plan host (\(host.displayName)) ✓")
                    } else {
                        Text("Use plan host (\(host.displayName))")
                    }
                }
                Divider()
                Section("Model Picker") {
                    AgentModelMenuRows(sections: sections, selectedKey: selection?.key) { select($0) }
                }
            } label: {
                ComposerControlLabel(title: title, isAccent: false)
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: false, vertical: true)
            .disabled(!isEnabled)
            .help("Choose the model for Design Studio")
            .accessibilityLabel("Designer Model")
            .accessibilityValue(title)
            .accessibilityIdentifier("studio-chat-designer-model")
        }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var designActivity: [ToolCall]? = nil
    let messages: [PlanStudioMessage]
    let queued: [PlanStudioMessage.Item]
    let progress: String?
    /// Explains how to leave a comment in this studio.
    let hint: LocalizedStringKey
    let placeholder: LocalizedStringKey
    /// False while the plan is closed to changes or another turn is running.
    let isEnabled: Bool
    var modelControl: ModelControl? = nil
    let openItem: (UUID) -> Void
    let removeItem: (UUID) -> Void
    let stop: () -> Void
    let send: (String) -> Void
    @State private var draft = ""
    /// Returned to the composer if the agent stops before it answers.
    @State private var sent = ""
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var composerHeight: CGFloat = 0
    @FocusState private var focused: Bool

    private var text: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSend: Bool { isEnabled && progress == nil && (!text.isEmpty || !queued.isEmpty) }

    var body: some View {
        // Like the debate room, the composer floats over the transcript, which scrolls beneath it.
        transcript
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                composer
                    .padding(.horizontal, 12).padding(.bottom, 12)
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { composerHeight = $0 }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("studio-chat")
            .onChange(of: queued) { old, new in if new.count >= old.count { focused = true } }
            .onChange(of: progress == nil) { _, finished in
                guard finished else { return }
                if messages.last?.isUser == true, draft.isEmpty { draft = sent }
                sent = ""
            }
            .onChange(of: messages.last?.id) {
                guard designActivity == nil else { return }
                withAnimation(reduceMotion ? nil : .easeOut) { position.scrollTo(edge: .bottom) }
            }
    }

    @ViewBuilder private var transcript: some View {
        if messages.isEmpty, progress == nil {
            ContentUnavailableView("Refine with the Agent", systemImage: "bubble.left.and.text.bubble.right", description: Text(hint))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.bottom, composerHeight)
        } else if let designActivity {
            designTranscript(activity: designActivity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(messages) { row($0) }
                    if let progress {
                        HStack(spacing: 8) {
                            AnimatedDotsView().accessibilityHidden(true)
                            Text(progress).font(.callout).foregroundStyle(.secondary)
                        }
                        .accessibilityIdentifier("studio-chat-progress")
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, composerHeight)
            }
            .scrollPosition($position)
            .defaultScrollAnchor(.bottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func designTranscript(activity: [ToolCall]) -> some View {
        let latest = messages.lastIndex(where: \.isUser) ?? messages.startIndex
        let anchorID = messages.indices.contains(latest) ? messages[latest].id : nil
        return GeometryReader { geometry in
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(messages[..<latest]) { designRow($0) }
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(messages[latest...]) { designRow($0) }
                            if !activity.isEmpty {
                                ChatTransientToolSummaryView(tools: activity, isStreaming: progress != nil)
                            }
                            if let progress {
                                HStack {
                                    AnimatedDotsView()
                                    Text(progress).font(.callout).foregroundStyle(.secondary)
                                }
                                .accessibilityIdentifier("studio-chat-progress")
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(minHeight: max(0, geometry.size.height - composerHeight - 24), alignment: .topLeading)
                        .id(anchorID)
                    }
                    .padding(12)
                    .padding(.bottom, composerHeight)
                }
                .onChange(of: anchorID, initial: true) {
                    if anchorID != nil { reader.scrollTo(anchorID, anchor: .top) }
                }
            }
        }
    }

    private func designRow(_ message: PlanStudioMessage) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let tools = message.toolCalls, !tools.isEmpty {
                ChatTransientToolSummaryView(tools: tools)
            }
            if message.isUser && !message.items.isEmpty {
                designRefinementBubble(message)
            } else if !message.text.isEmpty {
                ChatMessageBubble(message: ChatMessage(id: message.id, role: message.isUser ? .user : .assistant, content: message.text))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(message.isUser ? "studio-chat-user" : "studio-chat-agent")
    }

    private func designRefinementBubble(_ message: PlanStudioMessage) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !message.text.isEmpty {
                MarkdownContentView(text: message.text, style: .rxCodeChatUser, expandsHorizontally: false)
            }
            ForEach(message.items) { item in
                VStack(alignment: .leading, spacing: 6) {
                    Label(item.title, systemImage: "text.bubble.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ClaudeTheme.accentText)
                        .lineLimit(2)
                        .help(item.title)
                    if !item.note.isEmpty {
                        MarkdownContentView(text: item.note, style: .rxCodeChatUser, expandsHorizontally: false)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(9)
                .background(ClaudeTheme.accent.opacity(0.10), in: .rect(cornerRadius: ClaudeTheme.cornerRadiusSmall))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("studio-chat-sent-item")
            }
        }
        .bubbleStyle(.user)
        .padding(.leading, 26)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func row(_ message: PlanStudioMessage) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(message.items) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Label(item.title, systemImage: "text.bubble").font(.caption.weight(.semibold))
                    if !item.note.isEmpty { MarkdownContentView(text: item.note, style: .rxCodeChatUser, expandsHorizontally: false) }
                }
                .foregroundStyle(ClaudeTheme.userBubbleText)
            }
            if !message.text.isEmpty {
                MarkdownContentView(text: message.text, style: message.isUser ? .rxCodeChatUser : .rxCodeCompact, expandsHorizontally: false)
            }
        }
        .bubbleStyle(message.isUser ? .user : .assistant)
        .padding(message.isUser ? .leading : .trailing, 20)
        .frame(maxWidth: .infinity, alignment: message.isUser ? .trailing : .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(message.isUser ? "studio-chat-user" : "studio-chat-agent")
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !queued.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) { ForEach(queued) { chip($0) } }
                }
                .scrollIndicators(.never)
                .disabled(!isEnabled && progress == nil)
            }
            if let modelControl {
                composerInput
                HStack(spacing: 8) {
                    modelControl
                    Spacer(minLength: 0)
                    composerAction
                }
            } else {
                HStack(alignment: .bottom, spacing: 8) {
                    composerInput
                    composerAction
                }
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .rect(cornerRadius: ClaudeTheme.cornerRadiusPill))
    }

    private var composerInput: some View {
        TextField(placeholder, text: $draft, axis: .vertical)
            .textFieldStyle(.plain)
            .lineLimit(1...7)
            .focused($focused)
            .onSubmit(submit)
            .padding(.vertical, 4)
            .disabled(!isEnabled && progress == nil)
            .accessibilityIdentifier("studio-chat-text")
    }

    private var composerAction: some View {
        Group {
            if progress != nil {
                Button("Stop", systemImage: "stop.circle.fill", action: stop)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("studio-chat-stop")
            } else {
                Button("Send", systemImage: "arrow.up.circle.fill", action: submit)
                    .foregroundStyle(ClaudeTheme.accent)
                    .disabled(!canSend)
                    .accessibilityIdentifier("studio-chat-send")
            }
        }
        .font(.title2)
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
    }

    private func chip(_ item: PlanStudioMessage.Item) -> some View {
        Button { openItem(item.id) } label: {
            Label(item.title, systemImage: "text.bubble.fill")
                .font(.caption.weight(.medium)).lineLimit(1)
                .foregroundStyle(ClaudeTheme.accentText)
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(ClaudeTheme.accent.opacity(0.14), in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .help(item.note)
        .accessibilityHint("Edit this comment")
        .accessibilityIdentifier("studio-chat-queued")
        .contextMenu { Button("Remove", systemImage: "trash", role: .destructive) { removeItem(item.id) } }
    }

    private func submit() {
        guard canSend else { return }
        sent = text
        draft = ""
        send(sent)
    }
}
