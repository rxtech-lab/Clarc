import AgentManagementUI
import RxAgentManagement
import AppKit
import RxCodeChatKit
import RxCodeCore
import SwiftUI
import UniformTypeIdentifiers

struct DesktopCloudConversationContext {
    let conversation: CloudConversation
    let contacts: [CloudAgentContact]
    let directory: DesktopCloudAgentDirectory
    let api: CloudAgentClient
    let onUpdate: (CloudConversation) -> Void
    let onRefreshDirectory: () async -> Void
    let onRevoke: () -> Void
    let onBack: () -> Void
}

struct DesktopCloudConversationView: View {
    @Binding var sidebarVisible: Bool
    let context: DesktopCloudConversationContext

    @State private var messages: [CloudMessage]
    @State private var lastReceivedSeq: Int
    @State private var lastReadSeq: Int
    @State private var connection = Connection.connecting
    @State private var isAgentTyping = false
    @State private var stopped = false
    @State private var followingLatest = true
    @State private var scrollToLatest = false
    @State private var text = ""
    @State private var attachments: [CloudMessageAttachment] = []
    @State private var attachmentThumbnails: [String: NSImage] = [:]
    @State private var explicitMentions: Set<String> = []
    @State private var replyQuote: String?
    @State private var replyToMessageID: String?
    @State private var pending: Outgoing?
    @State private var acceptedSequence: Int?
    @State private var activity: Activity?
    @State private var error: String?
    @State private var isDragOver = false
    @Environment(\.openURL) private var openURL
    @State private var confirmsArchive = false
    @State private var confirmsClear = false
    @State private var activeSheet: ConversationSheet?

    private enum Connection { case connecting, connected, reconnecting }

    private enum Activity {
        case sending, uploading, stopping, opening, archiving

        var overlayMessage: String? {
            switch self {
            case .opening: "Opening session…"
            case .archiving: "Archiving agent…"
            case .sending: nil
            case .uploading: String(localized: "Uploading attachments…")
            case .stopping: String(localized: "Stopping exchange…")
            }
        }
    }

    private enum ConversationSheet: Identifiable {
        case editMembers
        case editAgent(CloudAgentContact)
        case setup(CloudAgentContact)
        case memory(CloudAgentContact)
        case notebook(CloudAgentContact)
        case schedules(CloudAgentContact)
        case email(CloudAgentContact)
        case mcp(CloudAgentContact)

        var id: String {
            switch self {
            case .editMembers: "edit-members"
            case .setup(let c): "setup-\(c.id)"
            case .editAgent(let c): "edit-\(c.id)"
            case .memory(let c): "memory-\(c.id)"
            case .notebook(let c): "notebook-\(c.id)"
            case .schedules(let c): "schedules-\(c.id)"
            case .email(let c): "email-\(c.id)"
            case .mcp(let c): "mcp-\(c.id)"
            }
        }
    }

    private struct Outgoing: Equatable {
        let id: String
        let text: String
        let attachmentIDs: [String]
        let mentions: [String]
        let replyToMessageID: String?
        let replyQuote: String?
    }

    init(sidebarVisible: Binding<Bool>, context: DesktopCloudConversationContext) {
        _sidebarVisible = sidebarVisible
        self.context = context
        let cached = context.directory.memoryCachedConversation(context.conversation.id)
        _messages = State(initialValue: cached?.messages ?? [])
        _lastReceivedSeq = State(initialValue: cached?.lastReceivedSeq ?? 0)
        _lastReadSeq = State(initialValue: max(cached?.lastReadSeq ?? 0, context.conversation.lastReadSeq))
    }

    private var conversation: CloudConversation { context.conversation }
    private var isGroup: Bool { conversation.kind == "group" }
    private var members: [CloudConversationMember] { conversation.members.filter { $0.memberType == "agent" } }
    private var directContact: CloudAgentContact? {
        guard !isGroup, let member = members.first else { return nil }
        return context.contacts.first { $0.id == member.memberId }
    }
    private var canSend: Bool {
        (isGroup || directContact?.allows(.chat) == true) && activity == nil && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty)
    }

    var body: some View {
        let projection = CloudMessageTranscriptAdapter.project(
            messages: messages,
            isGroup: isGroup,
            cachedAttachmentPath: { context.directory.existingAttachmentPath(for: $0) },
            showTyping: isAgentTyping && !stopped
        )
        VStack(spacing: 0) {
            header
            ClaudeThemeDivider()
            transcript(projection: projection)
            composer
        }
        .task(id: conversation.id) { await hydrateAndListen() }
        .task(id: lastReceivedSeq) {
            let sequence = lastReceivedSeq
            guard sequence > max(lastReadSeq, conversation.lastReadSeq) else { return }
            do {
                try await Task.sleep(for: .milliseconds(250))
                try await context.api.markRead(conversationId: conversation.id, lastReadSeq: sequence)
                if !Task.isCancelled {
                    lastReadSeq = max(lastReadSeq, sequence)
                    context.directory.recordLastReadSeq(lastReadSeq, in: conversation.id)
                }
            } catch { return }
        }
        .confirmationDialog("Archive Agent?", isPresented: $confirmsArchive) {
            Button("Archive Agent", role: .destructive) {
                guard let contact = directContact, contact.allows(.archiveAgent) else { return }
                activity = .archiving
                Task {
                    defer { activity = nil }
                    do {
                        try await context.api.deleteAgent(agentId: contact.id)
                        await context.onRefreshDirectory()
                        context.onBack()
                    } catch { self.error = error.localizedDescription }
                }
            }
        }
        .sheet(item: $activeSheet) { sheet in sheetContent(sheet) }
        .confirmClearingAgentMessages(isPresented: $confirmsClear, agentName: conversation.desktopDisplayName) {
            let clearedSeq = try await context.api.clearMessages(conversationId: conversation.id)
            let updated = context.directory.clearMessages(upToSeq: clearedSeq, in: conversation.id)
            messages = updated.messages
            lastReceivedSeq = updated.lastReceivedSeq
            isAgentTyping = false
        }
        .overlay {
            if let message = activity?.overlayMessage { PetActionStatusOverlay(message: message) }
        }
        .alert("Cloud Conversation", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    // MARK: - Header

    private func managed(_ contact: CloudAgentContact) -> CloudAgent {
        var ops = AgentOperations()
        ops.register(.chat, perform: triggerScrollToBottom)
        ops.register(.editAgent) { activeSheet = .editAgent(contact) }
        ops.register(.setup) { activeSheet = .setup(contact) }
        ops.register(.memory) { activeSheet = .memory(contact) }
        ops.register(.notebook) { activeSheet = .notebook(contact) }
        ops.register(.schedules) { activeSheet = .schedules(contact) }
        ops.register(.email) { activeSheet = .email(contact) }
        ops.register(.mcp) { activeSheet = .mcp(contact) }
        if !stopped { ops.register(.stop, enabled: activity == nil, perform: stop) }
        ops.register(.clearMessages, enabled: activity == nil) { confirmsClear = true }
        ops.register(.archiveAgent, enabled: activity == nil) { confirmsArchive = true }
        ops.registerCloudSessions { feature in
            guard activity == nil else { return }
            activity = .opening
            Task {
                defer { activity = nil }
                do {
                    let url = try await context.api.liveSession(agentId: contact.id, feature: feature)
                    guard directContact?.id == contact.id else { return }
                    openURL(url)
                } catch { self.error = error.localizedDescription }
            }
        }
        return contact.managedAgent(api: context.api, operations: ops)
    }

    @ViewBuilder private var header: some View {
        if let contact = directContact {
            DesktopAgentHeader(agent: managed(contact), sidebarVisible: $sidebarVisible, subtitle: headerSubtitle,
                               pose: isAgentTyping && !stopped ? .working : .idle, tint: ClaudeTheme.accent,
                               reconnecting: connection == .reconnecting) {
                DesktopCloudTag()
            }
        } else {
            AgentPageHeader(sidebarVisible: $sidebarVisible) {
                Button(action: context.onBack) { Label("Team", systemImage: "chevron.left") }
                    .buttonStyle(.borderless)
                VStack(alignment: .leading) {
                    Text(conversation.desktopDisplayName).font(.headline).lineLimit(1)
                    if let headerSubtitle { Text(headerSubtitle).font(.caption).lineLimit(1) }
                }
            } trailing: {
                if connection == .reconnecting { Text("Reconnecting…").font(.caption) }
                if isGroup {
                    if isAgentTyping && !stopped {
                        Button("Stop", systemImage: "stop.circle", action: stop).disabled(activity != nil)
                    }
                    Menu {
                        Button("Edit Members…", systemImage: "person.2") { activeSheet = .editMembers }
                        if !stopped { Button("Stop Exchange", systemImage: "stop.circle", action: stop) }
                        Button("Clear All Messages…", systemImage: "trash", role: .destructive) { confirmsClear = true }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("Group actions")
                }
            }
        }
    }

    private var headerSubtitle: String? {
        if isGroup {
            let names = members.map(\.name).joined(separator: ", ")
            return names.isEmpty ? nil : names
        }
        guard let contact = directContact else { return nil }
        let parts = [
            contact.modelId?.trimmingCharacters(in: .whitespacesAndNewlines),
            contact.bio?.trimmingCharacters(in: .whitespacesAndNewlines),
        ].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func sheetContent(_ sheet: ConversationSheet) -> some View {
        switch sheet {
        case .editMembers:
            DesktopCloudGroupEditor(contacts: context.contacts, api: context.api, group: conversation, onSaved: context.onUpdate)
        case .setup(let contact):
            CloudAgentSetupView(agent: contact, api: context.api, onUpdated: context.onRefreshDirectory)
        case .editAgent(let contact):
            CloudAgentProfileEditor(agent: contact, api: context.api, onSaved: context.onRefreshDirectory)
        case .memory(let contact):
            CloudAgentMemoryView(agent: contact, api: context.api)
        case .notebook(let contact):
            CloudAgentNotebookView(agent: contact, api: context.api)
        case .schedules(let contact):
            CloudAgentSchedulesView(agent: contact, api: context.api)
        case .email(let contact):
            CloudAgentMailboxView(agent: contact, api: context.api, onUpdated: context.onRefreshDirectory)
        case .mcp(let contact):
            CloudAgentMCPView(agent: contact, api: context.api, onUpdated: context.onRefreshDirectory)
        }
    }

    // MARK: - Transcript

    private func transcript(projection: CloudTranscriptProjection) -> some View {
        Group {
            if projection.items.isEmpty {
                if connection == .connecting && messages.isEmpty && activity != .sending {
                    ProgressView("Loading conversation…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("No Messages", systemImage: "bubble.left.and.bubble.right")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ChatTranscriptList(
                    items: projection.items,
                    isStreaming: isAgentTyping && !stopped,
                    shouldScrollToBottom: scrollToLatest,
                    isAtBottom: $followingLatest,
                    accessibilityIdentifier: "desktop-cloud-transcript",
                    messageImages: { _, path in
                        AnyView(cloudImageView(for: path, projection: projection))
                    }
                ) { accessory in
                    if accessory.kind == .streamingIndicator && accessory.id == ChatTranscriptListItem.agentTypingAccessoryID {
                        AgentTypingBubble()
                    }
                }
                .environment(\.isAgentConversation, true)
                .environment(\.showsTranscriptMessageSlider, false)
                .environment(\.agentConversationActions, conversationActions(projection: projection))
                .environment(\.openAgentAttachment, { info in
                    guard let attachment = projection.attachmentByPath[info.path] else { return }
                    let localURL = try await context.directory.downloadAndCacheAttachment(attachment, api: context.api)
                    NSWorkspace.shared.open(localURL)
                })
                .agentMessageDeletion(conversationID: conversation.id, wholeMessages: true) { deletion in
                    guard let cloud = projection.messageByChatID[deletion.messageID] else { return }
                    try await context.api.deleteMessage(conversationId: conversation.id, messageId: cloud.id)
                    let updated = context.directory.removeMessages([cloud.id], in: conversation.id)
                    messages = updated.messages
                }
                .frame(maxWidth: 820)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func cloudImageView(for path: String, projection: CloudTranscriptProjection) -> some View {
        if let attachment = projection.attachmentByPath[path] {
            let initialPath = FileManager.default.fileExists(atPath: path)
                ? path
                : context.directory.existingAttachmentPath(for: attachment)
            CloudAttachmentImagePreview(
                attachment: attachment,
                initialLocalPath: initialPath,
                download: {
                    try await context.directory.downloadAndCacheAttachment(attachment, api: context.api)
                }
            )
        } else {
            EmptyView()
        }
    }

    private func conversationActions(projection: CloudTranscriptProjection) -> AgentConversationActions {
        AgentConversationActions(
            reply: { bubbleText in
                withAnimation(.easeOut(duration: 0.2)) {
                    replyQuote = AgentMessageMarkup.quote(bubbleText)
                    replyToMessageID = CloudMessageTranscriptAdapter.findCloudMessageID(
                        forText: bubbleText,
                        ownMessageID: nil,
                        messages: messages,
                        messageByChatID: projection.messageByChatID
                    )
                }
            },
            react: { tapback, bubbleText, ownMessageID in
                let targetID = CloudMessageTranscriptAdapter.findCloudMessageID(
                    forText: bubbleText,
                    ownMessageID: ownMessageID,
                    messages: messages,
                    messageByChatID: projection.messageByChatID
                )
                sendTapback(tapback, on: bubbleText, ownMessageID: ownMessageID, targetMessageID: targetID)
            }
        )
    }

    // MARK: - Composer

    private var composer: some View {
        VStack(spacing: 0) {
            if let replyQuote {
                AgentReplyComposerPreview(quote: replyQuote) {
                    withAnimation(.easeOut(duration: 0.2)) {
                        self.replyQuote = nil
                        self.replyToMessageID = nil
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if acceptedSequence != nil || stopped {
                HStack {
                    Text(acceptedSequence != nil ? "Message sent. Waiting for sync…" : "Exchange stopped")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 4)
            }

            VStack(alignment: .leading, spacing: 8) {
                if !attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(attachments) { attachment in
                                attachmentChip(attachment)
                            }
                        }
                    }
                }

                TextField("Message \(conversation.desktopDisplayName)…", text: $text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: ClaudeTheme.size(13)))
                    .lineLimit(1...7)
                    .onKeyPress(keys: [.return], phases: .down) { press in
                        if press.modifiers.contains(.shift) {
                            return .ignored
                        }
                        if canSend {
                            send()
                            return .handled
                        }
                        return .ignored
                    }
                    .accessibilityIdentifier("desktop-cloud-composer")

                HStack(spacing: 8) {
                    Button {
                        attachFiles()
                    } label: {
                        Image(systemName: "paperclip")
                            .font(.system(size: 13))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                    }
                    .buttonStyle(.borderless)
                    .disabled(attachments.count >= 10)
                    .help("Attach files or images (up to 10)")

                    if isGroup && !members.isEmpty {
                        Menu {
                            ForEach(members, id: \.memberId) { member in
                                Toggle(member.name, isOn: Binding(
                                    get: { explicitMentions.contains(member.memberId) },
                                    set: { selected in
                                        if selected { explicitMentions.insert(member.memberId) }
                                        else { explicitMentions.remove(member.memberId) }
                                    }
                                ))
                            }
                        } label: {
                            Label("Mention", systemImage: "at")
                                .font(.system(size: ClaudeTheme.size(12)))
                                .foregroundStyle(ClaudeTheme.textSecondary)
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()

                        ForEach(members.filter { explicitMentions.contains($0.memberId) }, id: \.memberId) { member in
                            Text("@\(member.name)")
                                .font(.caption)
                                .foregroundStyle(ClaudeTheme.accentText)
                                .lineLimit(1)
                        }
                    }

                    Spacer()

                    Button(action: send) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(canSend ? ClaudeTheme.textOnAccent : ClaudeTheme.textTertiary)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(canSend ? ClaudeTheme.accent : ClaudeTheme.surfaceSecondary))
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!canSend)
                    .accessibilityLabel("Send")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(ClaudeTheme.inputBackground)
            .clipShape(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusPill))
            .overlay(
                RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusPill)
                    .strokeBorder(isDragOver ? ClaudeTheme.accent : ClaudeTheme.inputBorder, lineWidth: isDragOver ? 1.5 : 1)
            )
            .padding(.horizontal, 8)
            .padding(.bottom, 12)
            .onDrop(of: [.fileURL, .image], isTargeted: $isDragOver) { providers in
                handleDrop(providers)
                return true
            }
        }
        .frame(maxWidth: 820)
        .frame(maxWidth: .infinity)
        .disabled(activity != nil)
    }

    private func attachmentChip(_ attachment: CloudMessageAttachment) -> some View {
        HStack(spacing: 6) {
            if let thumbnail = attachmentThumbnails[attachment.id] {
                Image(nsImage: thumbnail)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 28, height: 28)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
                Image(systemName: attachment.contentType.hasPrefix("image/") ? "photo" : "doc")
                    .font(.caption)
                    .foregroundStyle(ClaudeTheme.textSecondary)
            }
            Text(attachment.filename)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 160)
            Button {
                attachments.removeAll { $0.id == attachment.id }
                attachmentThumbnails.removeValue(forKey: attachment.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Remove \(attachment.filename)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Networking & Cache Sync

    private func hydrateAndListen() async {
        if let cached = await context.directory.hydrateConversation(conversation.id), !Task.isCancelled {
            if cached.lastReceivedSeq >= lastReceivedSeq {
                messages = cached.messages
                lastReceivedSeq = cached.lastReceivedSeq
                lastReadSeq = max(lastReadSeq, cached.lastReadSeq)
            }
        }

        let startCursor = lastReceivedSeq
        for await event in context.api.events(conversationId: conversation.id, afterSeq: startCursor) {
            guard !Task.isCancelled else { return }
            switch event {
            case .messages(let incoming, let position):
                let updated = context.directory.mergeMessages(incoming, lastReceivedSeq: position, in: conversation.id)
                messages = updated.messages
                lastReceivedSeq = updated.lastReceivedSeq
                if incoming.contains(where: { $0.senderType == "agent" && !$0.isDeleted }) {
                    isAgentTyping = false
                }
                if let acceptedSequence, position >= acceptedSequence { self.acceptedSequence = nil }
                if let pending, incoming.contains(where: { $0.clientMessageId == pending.id }) {
                    if currentDraftMatches(pending) { clearComposer() }
                    self.pending = nil
                }
                if followingLatest { triggerScrollToBottom() }
            case .messagesDeleted(let deletedIDs):
                let updated = context.directory.removeMessages(deletedIDs, in: conversation.id)
                messages = updated.messages
            case .cleared(let upToSeq):
                let updated = context.directory.clearMessages(upToSeq: upToSeq, in: conversation.id)
                messages = updated.messages
                lastReceivedSeq = updated.lastReceivedSeq
                isAgentTyping = false
            case .typing(let active):
                isAgentTyping = active
                if active { stopped = false }
            case .connected:
                connection = .connected
            case .reconnecting:
                connection = .reconnecting
            case .stopped:
                stopped = true
                isAgentTyping = false
            case .revoked:
                context.onRevoke()
                return
            }
        }
    }

    private func triggerScrollToBottom() {
        scrollToLatest = true
        Task {
            try? await Task.sleep(for: .milliseconds(60))
            if !Task.isCancelled { scrollToLatest = false }
        }
    }

    // MARK: - Sending, Replies, Tapbacks, Attachments

    private func currentDraftMatches(_ outgoing: Outgoing) -> Bool {
        outgoing.text == text.trimmingCharacters(in: .whitespacesAndNewlines)
            && outgoing.attachmentIDs == attachments.map(\.id)
            && outgoing.mentions == mentionIDs
            && outgoing.replyToMessageID == replyToMessageID
            && outgoing.replyQuote == replyQuote
    }

    private var mentionIDs: [String] {
        let source = text as NSString
        return members.compactMap { member in
            if explicitMentions.contains(member.memberId) { return member.memberId }
            let handles = [member.name, member.slug].compactMap { $0 }.filter { !$0.isEmpty }
            let found = handles.contains { handle in
                let escaped = NSRegularExpression.escapedPattern(for: handle)
                let pattern = "(?<![\\p{L}\\p{N}_])@\(escaped)(?![\\p{L}\\p{N}_-])"
                return source.range(of: pattern, options: [.regularExpression, .caseInsensitive]).location != NSNotFound
            }
            return found ? member.memberId : nil
        }.sorted()
    }

    private func send() {
        guard canSend else { return }
        let outgoing: Outgoing
        if let pending, currentDraftMatches(pending) {
            outgoing = pending
        } else {
            outgoing = Outgoing(
                id: UUID().uuidString,
                text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                attachmentIDs: attachments.map(\.id),
                mentions: mentionIDs,
                replyToMessageID: replyToMessageID,
                replyQuote: replyQuote
            )
        }
        pending = outgoing
        activity = .sending
        Task {
            defer { activity = nil }
            do {
                var metadata: [String: JSONValue]? = nil
                if let quote = outgoing.replyQuote {
                    metadata = [
                        "explicitReply": .bool(true),
                        "replyQuote": .string(quote),
                    ]
                }
                let receipt = try await context.api.postMessage(
                    conversationId: conversation.id,
                    text: outgoing.text,
                    attachmentIds: outgoing.attachmentIDs,
                    mentionedAgentIds: outgoing.mentions,
                    clientMessageId: outgoing.id,
                    replyToMessageId: outgoing.replyToMessageID,
                    metadata: metadata
                )
                let updated = context.directory.mergeMessages([receipt], lastReceivedSeq: max(lastReceivedSeq, receipt.seq), in: conversation.id)
                messages = updated.messages
                lastReceivedSeq = updated.lastReceivedSeq
                if receipt.seq > lastReceivedSeq { acceptedSequence = receipt.seq }
                if currentDraftMatches(outgoing) { clearComposer() }
                pending = nil
                stopped = false
                followingLatest = true
                if !isGroup || !outgoing.mentions.isEmpty || outgoing.replyToMessageID != nil {
                    isAgentTyping = true
                }
                triggerScrollToBottom()
            } catch {
                if pending?.id == outgoing.id { self.error = error.localizedDescription }
            }
        }
    }

    private func sendTapback(
        _ tapback: AgentTapback?,
        on bubbleText: String,
        ownMessageID: UUID?,
        targetMessageID: String?
    ) {
        let formatted = AgentMessageMarkup.tapback(tapback, on: bubbleText, ownMessageID: ownMessageID)
        let reaction = tapback?.rawValue ?? "remove"
        let quote = AgentMessageMarkup.quote(bubbleText)
        let clientID = UUID().uuidString
        Task {
            do {
                let receipt = try await context.api.sendTapback(
                    conversationId: conversation.id,
                    reaction: reaction,
                    message: quote,
                    targetMessageId: targetMessageID,
                    ownMessageId: ownMessageID?.uuidString,
                    formattedText: formatted,
                    clientMessageId: clientID
                )
                let updated = context.directory.mergeMessages(
                    [receipt],
                    lastReceivedSeq: max(lastReceivedSeq, receipt.seq),
                    in: conversation.id
                )
                messages = updated.messages
                lastReceivedSeq = updated.lastReceivedSeq
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func clearComposer() {
        text = ""
        attachments = []
        attachmentThumbnails = [:]
        explicitMentions = []
        replyQuote = nil
        replyToMessageID = nil
    }

    private func stop() {
        guard activity == nil else { return }
        activity = .stopping
        Task {
            defer { activity = nil }
            do {
                try await context.api.stop(conversationId: conversation.id)
                stopped = true
                isAgentTyping = false
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func attachFiles() {
        guard activity == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            upload(panel.urls)
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) {
        Task {
            var urls: [URL] = []
            for provider in providers {
                if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    if let url = await loadDroppedURL(provider) {
                        urls.append(url)
                    }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                    if let url = await loadDroppedImageTempURL(provider) {
                        urls.append(url)
                    }
                }
            }
            if !urls.isEmpty {
                upload(urls)
            }
        }
    }

    private func loadDroppedURL(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else if let url = item as? URL {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func loadDroppedImageTempURL(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.png.identifier) { data, _ in
                guard let data, !data.isEmpty else {
                    continuation.resume(returning: nil)
                    return
                }
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("image-\(UUID().uuidString.prefix(8)).png")
                do {
                    try data.write(to: url, options: .atomic)
                    continuation.resume(returning: url)
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func upload(_ urls: [URL]) {
        let remaining = 10 - attachments.count
        guard urls.count <= remaining else {
            error = String(localized: "You can attach up to 10 files per message.")
            return
        }
        activity = .uploading
        Task {
            defer { activity = nil }
            do {
                for url in urls {
                    let data = try await Task.detached(priority: .userInitiated) {
                        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                        guard values.isRegularFile == true, let size = values.fileSize, (1...52_428_800).contains(size) else {
                            throw CocoaError(.fileReadTooLarge)
                        }
                        return try Data(contentsOf: url, options: .mappedIfSafe)
                    }.value
                    let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                    let attachment = try await context.api.uploadAttachment(
                        conversationId: conversation.id, filename: url.lastPathComponent, contentType: type, data: data
                    )
                    if let account = context.directory.accountID {
                        _ = await CloudAgentCache.shared.saveAttachmentData(
                            data,
                            accountID: account,
                            attachmentId: attachment.id,
                            filename: attachment.filename
                        )
                    }
                    if type.hasPrefix("image/"), let img = NSImage(data: data) {
                        attachmentThumbnails[attachment.id] = img
                    }
                    attachments.append(attachment)
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
