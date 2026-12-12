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
    let groupActions: DesktopCloudGroupActions
    let onRefreshDirectory: () async -> Void
    let onRevoke: () -> Void
    let onBack: () -> Void
}

struct DesktopCloudGroupActions: View {
    let rename: () -> Void
    let editMembers: () -> Void
    let delete: () -> Void

    var body: some View {
        Button("Rename Group…", systemImage: "pencil", action: rename)
        Button("Edit Members…", systemImage: "person.2", action: editMembers)
        Button("Delete Group…", systemImage: "trash", role: .destructive, action: delete)
    }
}

struct DesktopCloudConversationView: View {
    @Binding var sidebarVisible: Bool
    let context: DesktopCloudConversationContext

    @State private var messages: [CloudMessage]
    @State private var lastReceivedSeq: Int
    @State private var lastReadSeq: Int
    @State private var connection = Connection.connecting
    @State private var isAgentTyping = false
    @State private var livePoses: [String: String] = [:]
    @State private var stopped = false
    @State private var followingLatest = true
    @State private var scrollToLatest = false
    @State private var draft = DesktopCloudDraft()
    @State private var needsSetup = false

    @State private var pending: Outgoing?
    @State private var acceptedSequence: Int?
    @State private var activity: Activity?
    @State private var error: String?
    @Environment(\.openURL) private var openURL
    @State private var confirmsArchive = false
    @State private var confirmsClear = false
    @State private var activeSheet: ConversationSheet?

    private enum Connection { case connecting, connected, reconnecting }

    private enum Activity {
        case sending, uploading, opening, archiving

        var overlayMessage: String? {
            switch self {
            case .opening: "Opening session…"
            case .archiving: "Archiving agent…"
            case .sending: nil
            case .uploading: String(localized: "Uploading attachments…")
            }
        }
    }

    private enum ConversationSheet: Identifiable {
        case editAgent(CloudAgentContact)
        case setup(CloudAgentContact)
        case memory(CloudAgentContact)
        case notebook(CloudAgentContact)
        case schedules(CloudAgentContact)
        case events(CloudAgentContact)
        case email(CloudAgentContact)
        case mcp(CloudAgentContact)

        var id: String {
            switch self {
            case .setup(let c): "setup-\(c.id)"
            case .editAgent(let c): "edit-\(c.id)"
            case .memory(let c): "memory-\(c.id)"
            case .notebook(let c): "notebook-\(c.id)"
            case .schedules(let c): "schedules-\(c.id)"
            case .events(let c): "events-\(c.id)"
            case .email(let c): "email-\(c.id)"
            case .mcp(let c): "mcp-\(c.id)"
            }
        }
    }

    private struct Outgoing: Equatable {
        let id: String
        let text: String
        let attachmentIDs: [String]
        let mentions: CloudChatMentions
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
    private var mentionMembers: [CloudConversationMember] {
        conversation.mentionMembers(contacts: context.contacts)
    }
    private var directContact: CloudAgentContact? {
        guard !isGroup, let member = members.first else { return nil }
        return context.contacts.first { $0.id == member.memberId }
    }
    private var allowsSending: Bool {
        (isGroup || directContact?.allows(.chat) == true) && activity == nil
    }
    private var canSend: Bool {
        allowsSending && (!draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !draft.attachments.isEmpty)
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
            DesktopCloudComposer(
                draft: $draft, mentionMembers: mentionMembers, accountID: context.directory.accountID,
                waitingForSync: acceptedSequence != nil, stopped: stopped, isBusy: activity != nil,
                conversationID: context.conversation.id, allowsSending: allowsSending, send: send, upload: upload
            ) {
                transcript(projection: projection)
            }
        }
        .environment(\.cloudMentionNames, CloudChatMentions.names(members: mentionMembers, messages: messages))
        .task(id: conversation.id) { await hydrateAndListen() }
        .task(id: activeSheet?.id ?? directContact?.updatedAt) {
            guard activeSheet == nil, let contact = directContact else { return }
            let needed = await contact.needsSetup(using: context.api)
            if !Task.isCancelled { needsSetup = needed }
        }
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
            livePoses.removeAll()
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
        if needsSetup { ops.register(.setup) { activeSheet = .setup(contact) } }
        ops.register(.memory) { activeSheet = .memory(contact) }
        ops.register(.notebook) { activeSheet = .notebook(contact) }
        ops.register(.schedules) { activeSheet = .schedules(contact) }
        ops.register(.events) { activeSheet = .events(contact) }
        ops.register(.email) { activeSheet = .email(contact) }
        ops.register(.mcp) { activeSheet = .mcp(contact) }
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
        return contact.managedAgent(api: context.api, operations: ops, livePose: livePoses[contact.id])
    }

    @ViewBuilder private var header: some View {
        if let contact = directContact {
            DesktopAgentHeader(agent: managed(contact), sidebarVisible: $sidebarVisible,
                               subtitle: headerSubtitle,
                               pose: isAgentTyping && !stopped ? .working : .idle, tint: ClaudeTheme.accent,
                               reconnecting: connection == .reconnecting) {
                DesktopCloudTag()
            }
        } else {
            AgentPageHeader(sidebarVisible: $sidebarVisible) {
                if isGroup {
                    CloudGroupActivityAvatars(contacts: context.contacts, poses: livePoses, api: context.api)
                }
                VStack(alignment: .leading) {
                    Text(conversation.desktopDisplayName).font(.headline).lineLimit(1)
                    if let headerSubtitle { Text(headerSubtitle).font(.caption).lineLimit(1) }
                }
            } trailing: {
                if connection == .reconnecting { Text("Reconnecting…").font(.caption) }
                if isGroup {
                    Menu {
                        context.groupActions
                            .disabled(activity != nil)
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
        case .events(let contact):
            AgentEventsSheet(agent: contact, api: context.api)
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
                .cloudGroupAvatars(contacts: isGroup ? context.contacts : [], api: context.api)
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
                    draft.replyQuote = AgentMessageMarkup.quote(bubbleText)
                    draft.replyToMessageID = CloudMessageTranscriptAdapter.findCloudMessageID(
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

    // MARK: - Networking & Cache Sync

    private func hydrateAndListen() async {
        livePoses.removeAll()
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
                    if currentDraftMatches(pending) { draft = DesktopCloudDraft() }
                    self.pending = nil
                }
                if followingLatest { triggerScrollToBottom() }
            case .agentRead(let receipt):
                if let updated = messages.last(where: { $0.id == receipt.messageId })?.applying(receipt) {
                    messages = context.directory.mergeMessages(
                        [updated], lastReceivedSeq: lastReceivedSeq, in: conversation.id
                    ).messages
                }
            case .messagesDeleted(let deletedIDs):
                let updated = context.directory.removeMessages(deletedIDs, in: conversation.id)
                messages = updated.messages
            case .cleared(let upToSeq):
                livePoses.removeAll()
                let updated = context.directory.clearMessages(upToSeq: upToSeq, in: conversation.id)
                messages = updated.messages
                lastReceivedSeq = updated.lastReceivedSeq
                isAgentTyping = false
            case .agentPoses(let poses):
                livePoses = poses
            case .typing(let active):
                isAgentTyping = active
                if active { stopped = false }
            case .connected:
                connection = .connected
            case .reconnecting:
                livePoses.removeAll()
                connection = .reconnecting
            case .stopped:
                livePoses.removeAll()
                stopped = true
                isAgentTyping = false
            case .revoked:
                livePoses.removeAll()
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
        outgoing.text == draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
            && outgoing.attachmentIDs == draft.attachments.map(\.id)
            && outgoing.mentions == mentionIDs
            && outgoing.replyToMessageID == draft.replyToMessageID
            && outgoing.replyQuote == draft.replyQuote
    }

    private var mentionIDs: CloudChatMentions {
        CloudChatMentions(text: draft.text, members: mentionMembers, projects: draft.selectedProjects, accountID: context.directory.accountID)
    }

    private func send() {
        guard canSend else { return }
        let outgoing: Outgoing
        if let pending, currentDraftMatches(pending) {
            outgoing = pending
        } else {
            outgoing = Outgoing(
                id: UUID().uuidString,
                text: draft.text.trimmingCharacters(in: .whitespacesAndNewlines),
                attachmentIDs: draft.attachments.map(\.id),
                mentions: mentionIDs,
                replyToMessageID: draft.replyToMessageID,
                replyQuote: draft.replyQuote
            )
        }
        pending = outgoing
        activity = .sending
        Task {
            defer { activity = nil }
            do {
                let metadata = CloudChatMentions.metadata(projects: outgoing.mentions.projects, replyQuote: outgoing.replyQuote)
                let receipt = try await context.api.postMessage(
                    conversationId: conversation.id,
                    text: outgoing.text,
                    attachmentIds: outgoing.attachmentIDs,
                    mentionedAgentIds: outgoing.mentions.agentIDs,
                    clientMessageId: outgoing.id,
                    replyToMessageId: outgoing.replyToMessageID,
                    metadata: metadata
                )
                let updated = context.directory.mergeMessages([receipt], lastReceivedSeq: max(lastReceivedSeq, receipt.seq), in: conversation.id)
                messages = updated.messages
                lastReceivedSeq = updated.lastReceivedSeq
                if receipt.seq > lastReceivedSeq { acceptedSequence = receipt.seq }
                if currentDraftMatches(outgoing) { draft = DesktopCloudDraft() }
                pending = nil
                stopped = false
                followingLatest = true
                if !isGroup || !outgoing.mentions.agentIDs.isEmpty || outgoing.replyToMessageID != nil {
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

    private func upload(_ urls: [URL], imageData: Data? = nil) {
        let remaining = 10 - draft.attachments.count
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
                        if let imageData { return imageData }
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
                        draft.attachmentThumbnails[attachment.id] = img
                    }
                    draft.attachments.append(attachment)
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
