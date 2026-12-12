import AgentChatUI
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

    struct EffortControl: View {
        let levels: [ReasoningLevel]
        @Binding var selection: String?
        let isEnabled: Bool

        var body: some View {
            let items = levels.map { AgentPickerItem(id: $0.id, title: $0.displayName, subtitle: $0.levelDescription) }
            let title = levels.first { $0.id == selection }?.displayName ?? String(localized: "Thinking")
            Menu {
                Section("Effort Picker") {
                    AgentPickerRows(items: items, selection: $selection, defaultTitle: String(localized: "Agent default"))
                }
            } label: {
                ComposerControlLabel(title: title, icon: "brain", isAccent: false, isActive: selection != nil)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(!isEnabled)
            .help("Effort level: \(title)")
            .accessibilityLabel("Thinking Level")
            .accessibilityValue(title)
            .accessibilityIdentifier("studio-chat-designer-effort")
        }
    }

    struct QueueControl {
        let messages: [PlanStudioMessage]
        let isDispatching: Bool
        let sendNow: (UUID) -> Void
        let remove: (UUID) -> Void
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var designActivity: [ToolCall]? = nil
    let messages: [PlanStudioMessage]
    let queued: [PlanStudioMessage.Item]
    let progress: String?
    /// Explains how to leave a comment in this studio.
    let hint: LocalizedStringKey
    let placeholder: LocalizedStringKey
    /// Whether the studio accepts input.
    let isEnabled: Bool
    var modelControl: ModelControl? = nil
    var effortControl: EffortControl? = nil
    var fileRoom: CodingPlanRoom?
    @State private var pickingFiles = false
    @State private var importing = false
    var queueControl: QueueControl? = nil
    let openItem: (UUID) -> Void
    let removeItem: (UUID) -> Void
    let stop: () -> Void
    let send: (String) -> Bool
    @State private var draft = ""
    /// Returned to the composer if the agent stops before it answers.
    @State private var sent = ""
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var composerHeight: CGFloat = 0
    @FocusState private var focused: Bool

    private var text: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSend: Bool { isEnabled && (progress == nil || queueControl != nil) && (!text.isEmpty || !queued.isEmpty || fileRoom?.designFiles.isEmpty == false) && !importing }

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
                guard finished, queueControl == nil else { return }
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
            if message.isUser && (!message.items.isEmpty || message.settings != nil) {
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
            if let settings = message.settings {
                Label(settings.label, systemImage: "person.crop.circle").font(.caption.bold())
                ForEach(settings.files, id: \.id) { file in
                    Label(file.name, systemImage: "paperclip").font(.callout).lineLimit(2)
                        .accessibilityIdentifier("studio-chat-sent-file")
                }
            }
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
            if let queueControl, !queueControl.messages.isEmpty {
                queuedMessages(queueControl)
            }
            if !queued.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) { ForEach(queued) { chip($0) } }
                }
                .scrollIndicators(.never)
                .disabled(!isEnabled && progress == nil)
            }
            if let room = fileRoom, !room.designFiles.isEmpty || room.designFileError != nil {
                designFiles(room)
            }
            if let modelControl {
                composerInput
                HStack(spacing: 8) {
                    if let room = fileRoom {
                        Button("Attach files", systemImage: "paperclip") { pickingFiles = true }
                            .buttonStyle(.borderless).labelStyle(.iconOnly)
                            .disabled(importing || !isEnabled)
                            .accessibilityIdentifier("studio-chat-attach")
                            .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.data], allowsMultipleSelection: true) {
                                importFiles($0, room: room)
                            }
                    }
                    modelControl
                    if let effortControl { effortControl }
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
        .overlay { if importing { ProgressView().controlSize(.small) } }
    }

    private func designFiles(_ room: CodingPlanRoom) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let error = room.designFileError {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if !room.designFiles.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(room.designFiles, id: \.id) { file in
                            Button {
                                room.designFiles.removeAll { $0.id == file.id }
                                room.designFileError = nil
                            } label: {
                                HStack { Text(file.name); Image(systemName: "xmark.circle.fill") }
                            }
                            .font(.caption).buttonStyle(.plain)
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .foregroundStyle(ClaudeTheme.accentText)
                            .background(ClaudeTheme.accent.opacity(0.14), in: .capsule)
                            .help("Remove \(file.name)")
                        }
                    }
                }.scrollIndicators(.never)
            }
        }
    }

    private func importFiles(_ result: Result<[URL], Error>, room: CodingPlanRoom) {
        importing = true
        Task {
            defer { importing = false }
            do {
                let urls = try result.get()
                let files = try await Task.detached(priority: .userInitiated) {
                    try urls.map(DesignRequestSettings.load)
                }.value
                let settings = DesignRequestSettings(model: room.plan.designModel, effort: room.plan.designEffort,
                                                     baseID: nil, files: room.designFiles + files)
                try settings.validate()
                room.designFiles = settings.files
                room.designFileError = nil
            } catch { room.designFileError = error.localizedDescription }
        }
    }

    private var composerInput: some View {
        TextField(placeholder, text: $draft, axis: .vertical)
            .textFieldStyle(.plain)
            .lineLimit(1...7)
            .focused($focused)
            .onSubmit(submit)
            .padding(.vertical, 4)
            .disabled(queueControl == nil ? !isEnabled && progress == nil : !isEnabled)
            .accessibilityIdentifier("studio-chat-text")
    }

    private var composerAction: some View {
        HStack(spacing: 6) {
            if progress != nil {
                Button("Stop", systemImage: "stop.circle.fill", action: stop)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("studio-chat-stop")
            }
            if progress == nil || queueControl != nil {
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

    private func queuedMessages(_ control: QueueControl) -> some View {
        ScrollView {
            VStack(spacing: 4) {
                ForEach(control.messages) { message in
                    HStack(spacing: 8) {
                        Label {
                            Text(([message.text, message.settings?.label ?? ""] + message.items.map(\.title) + (message.settings?.files.map(\.name) ?? [])).filter { !$0.isEmpty }.joined(separator: " · "))
                                .foregroundStyle(ClaudeTheme.textPrimary)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } icon: {
                            Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
                        }
                        Button(progress == nil ? "Send now" : "Interrupt and send now", systemImage: "paperplane.fill") {
                            control.sendNow(message.id)
                        }
                        .labelStyle(.iconOnly)
                        .foregroundStyle(ClaudeTheme.accent)
                        .help(progress == nil ? "Send now" : "Interrupt and send now")
                        .accessibilityIdentifier("studio-chat-send-queued")
                        Button("Remove queued message", systemImage: "xmark") { control.remove(message.id) }
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.secondary)
                            .help("Remove queued message")
                    }
                    .font(.callout)
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 8)
                    .frame(height: 29)
                    .background(ClaudeTheme.inputBackground, in: .rect(cornerRadius: ClaudeTheme.cornerRadiusSmall))
                    .accessibilityIdentifier("studio-chat-queued-message")
                }
            }
        }
        .frame(height: CGFloat(min(control.messages.count, 3) * 33 - 4))
        .scrollBounceBehavior(.basedOnSize)
        .disabled(!isEnabled || control.isDispatching)
        .overlay(alignment: .topTrailing) {
            if control.isDispatching {
                ProgressView().controlSize(.small).padding(5)
                    .background(.regularMaterial, in: .capsule)
                    .accessibilityLabel("Sending queued instruction")
                    .allowsHitTesting(false)
            }
        }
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
        let message = text
        guard send(message) else { return }
        if queueControl == nil { sent = message }
        draft = ""
    }
}
