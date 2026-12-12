import AgentMessageListUI
import RxCodeCore
import SwiftUI

extension EnvironmentValues {
    @Entry public var showsTranscriptMessageSlider = true
    /// Agent Hub uses a conversation transcript and sends each message immediately.
    @Entry public var isAgentConversation = false
}

public nonisolated struct ChatTranscriptAccessory: Identifiable, Hashable, Sendable {
    public nonisolated enum Kind: String, Hashable, Sendable {
        case topPadding
        case loadingPrevious
        case loadingNext
        case streamingIndicator
        case endActions
        /// A text message that has not reached the Mac yet.
        case outgoingText
        case custom
    }

    public let id: String
    public let kind: Kind
    public let pendingUserMessageID: UUID?

    public init(id: String, kind: Kind, pendingUserMessageID: UUID? = nil) {
        self.id = id
        self.kind = kind
        self.pendingUserMessageID = pendingUserMessageID
    }
}

public nonisolated struct ChatTranscriptListItem: Identifiable, MessageListItem, Equatable, Sendable {
    public nonisolated enum Kind: Equatable, Sendable {
        case message(ChatMessage)
        case transientGroup([ChatMessage])
        case accessory(ChatTranscriptAccessory)
    }

    public let id: String
    public let kind: Kind
    /// Set on message rows of an agent conversation, which draws them as
    /// messaging-app bubbles.
    public var agentLayout: AgentBubbleLayout?

    /// The first photo row owns the stack. Other rows in the stack keep only
    /// their text and non-image attachments on screen.
    var groupedPhotos: [AgentConversationPhoto]?

    public var imageSourceMessages: [ChatMessage] {
        guard case .message(let message) = kind else { return [] }
        var seen = Set([message.id])
        return [message] + (groupedPhotos ?? []).map(\.message).filter { seen.insert($0.id).inserted }
    }

    public init(id: String, kind: Kind, agentLayout: AgentBubbleLayout? = nil) {
        self.id = id
        self.kind = kind
        self.agentLayout = agentLayout
    }

    public var isUserMessage: Bool {
        switch kind {
        case .message(let message): message.role == .user
        case .accessory(let accessory): accessory.pendingUserMessageID != nil
        case .transientGroup: false
        }
    }

    fileprivate var isPendingAttachment: Bool {
        guard case .accessory(let accessory) = kind else { return false }
        return accessory.pendingUserMessageID != nil && accessory.kind != .outgoingText
    }

    fileprivate var isAgentTypingAccessory: Bool {
        guard case .accessory(let accessory) = kind else { return false }
        return accessory.kind == .streamingIndicator && accessory.id == Self.agentTypingAccessoryID
    }

    public var isMessageListAccessory: Bool {
        guard case .accessory(let accessory) = kind else { return false }
        return accessory.pendingUserMessageID == nil
    }

    public static func message(_ message: ChatMessage) -> ChatTranscriptListItem {
        ChatTranscriptListItem(id: "message-\(message.id.uuidString)", kind: .message(message))
    }

    public static func transientGroup(_ messages: [ChatMessage]) -> ChatTranscriptListItem? {
        guard let first = messages.first else { return nil }
        return ChatTranscriptListItem(id: "group-\(first.id.uuidString)", kind: .transientGroup(messages))
    }

    public static func accessory(_ accessory: ChatTranscriptAccessory) -> ChatTranscriptListItem {
        // Delivery reconfigures the outgoing cell in place, preserving the scroll anchor.
        if let id = accessory.pendingUserMessageID {
            return ChatTranscriptListItem(id: "message-\(id.uuidString)", kind: .accessory(accessory),
                                          agentLayout: AgentBubbleLayout(startsRun: false))
        }
        return ChatTranscriptListItem(id: "accessory-\(accessory.id)", kind: .accessory(accessory))
    }

    @MainActor public static func items(
        for messages: [ChatMessage],
        transientGroupMinSize: Int = 2,
        agentConversation: Bool = false
    ) -> [ChatTranscriptListItem] {
        if agentConversation {
            return agentItems(for: AgentConversationProjection.visibleMessages(messages), groupPhotos: true)
        }
        return chatMessageGroups(messages, minGroupSize: transientGroupMinSize).compactMap { group in
            if group.isTransientGroup {
                return transientGroup(group.messages)
            }
            guard let message = group.messages.first else { return nil }
            return .message(message)
        }
    }

    /// Rows of an agent conversation whose messages are already projected.
    @MainActor static func agentItems(
        for messages: [ChatMessage], groupPhotos: Bool = false,
        groupSender: (UUID) -> (id: String, name: String)? = { _ in nil }
    ) -> [ChatTranscriptListItem] {
        let folded = foldingTapbacks(messages)
        let rows: [ChatTranscriptListItem] = folded.messages.compactMap { message in
            guard !message.hidesAgentBubble(), !message.isLegacyAgentNotice, !message.isCompactBoundary else { return nil }
            var visible = message
            // show_ui is a message to the user. Its rendered content, like
            // text and attachments, remains part of the conversation.
            visible.blocks.removeAll { block in
                if let tool = block.toolCall { return !JSONUITool.matches(tool) }
                let text = block.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return text.isEmpty || (message.role == .assistant && CLIMetaEnvelope.isNoResponseRequested(text))
            }
            // The checklist reads the original reply. Its pause signal is
            // redundant after the agent's question in the conversation.
            if visible.role == .assistant, !visible.isError,
               let index = visible.blocks.indices.last,
               let text = visible.blocks[index].text,
               let body = removingWaitingFooter(from: text) {
                if body.isEmpty {
                    visible.blocks.remove(at: index)
                } else {
                    visible.blocks[index].text = body
                }
            }
            guard !visible.blocks.isEmpty || !visible.attachmentPaths.isEmpty || visible.agentPhoto != nil else { return nil }
            visible.duration = nil
            var row = Self.message(visible)
            if let reactions = folded.reactions[message.id] {
                row.agentLayout = AgentBubbleLayout(reactions: reactions)
                row.agentLayout?.receivedTapback = folded.deliveries[message.id]
            }
            if message.role == .assistant, let sender = groupSender(message.id) {
                var layout = row.agentLayout ?? AgentBubbleLayout()
                layout.senderID = sender.id
                layout.senderName = sender.name
                row.agentLayout = layout
            }
            return row
        }
        return applyingAgentLayout(groupPhotos ? stackingAgentPhotos(rows, across: folded.messages) : rows)
    }

    /// Group explicit image attachments in the same response, including
    /// responses whose individual image sends are separated by text rows.
    private static func stackingAgentPhotos(_ rows: [Self], across messages: [ChatMessage]) -> [Self] {
        let rowIndices = Dictionary(rows.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        var result = rows
        var sources: [Int] = []
        var photos: [AgentConversationPhoto] = []
        var hidden = Set<Int>()
        var previous: ChatMessage?

        func finishStack() {
            defer {
                photos.removeAll(keepingCapacity: true)
                sources.removeAll(keepingCapacity: true)
            }
            // A single source already renders its own attachment stack.
            guard sources.count > 1, let first = sources.first else { return }
            result[first].groupedPhotos = photos
            var layout = result[first].agentLayout ?? AgentBubbleLayout()
            for index in sources.dropFirst() {
                guard case .message(let message) = rows[index].kind else { continue }
                if let reactions = rows[index].agentLayout?.reactions {
                    for (quote, reaction) in reactions where message.containsImageQuote(quote) {
                        layout.reactions[quote] = reaction
                    }
                }
                if message.agentPhoto == nil, message.blocks.isEmpty, message.attachmentPaths.allSatisfy(\.isImage) {
                    hidden.insert(index)
                } else {
                    result[index].groupedPhotos = []
                }
            }
            result[first].agentLayout = layout
        }

        for message in messages {
            defer { previous = message }
            if let previous, message.timestamp.timeIntervalSince(previous.timestamp) >= AgentBubbleLayout.timestampGap {
                finishStack()
            }
            guard message.role == .assistant, !message.isError, !message.isCompactBoundary else {
                finishStack()
                continue
            }
            if let index = rowIndices["message-\(message.id.uuidString)"], case .message(let source) = rows[index].kind {
                if let first = sources.first, rows[first].agentLayout?.senderID != rows[index].agentLayout?.senderID {
                    finishStack()
                }
                let images = source.attachmentPaths.filter { $0.isImage && !source.hidesAgentBubble(agentAttachmentBubbleID($0.path)) }
                if !images.isEmpty {
                    sources.append(index)
                    photos += images.map { AgentConversationPhoto(message: source, attachment: $0) }
                }
            }
            if message.isResponseComplete { finishStack() }
        }
        finishStack()
        return result.enumerated().compactMap { hidden.contains($0.offset) ? nil : $0.element }
    }

    /// The original text of each assistant bubble from the completed turn, in transcript order.
    @MainActor public static func agentReplyTexts(in messages: [ChatMessage], since startedAt: Date) -> [String] {
        completedAgentReplies(in: messages, since: startedAt, includingUnfinishedTail: true).flatMap(\.texts)
    }

    @MainActor public static func agentReplyReceipts(in messages: [ChatMessage]) -> [AssistantReplyReceipt] {
        completedAgentReplies(in: messages, since: .distantPast, includingUnfinishedTail: true).flatMap { messageID, texts in
            texts.enumerated().map { index, text in
                AssistantReplyReceipt(messageID: messageID, text: text, bubbleIndex: index)
            }
        }
    }

    /// Assistant text bubbles, grouped by source message in transcript order.
    @MainActor public static func completedAgentReplies(
        in messages: [ChatMessage], since startedAt: Date, includingUnfinishedTail: Bool = false
    ) -> [(messageID: UUID, texts: [String])] {
        // Project the whole conversation first: whether plain text shows
        // depends on earlier turns. Keep earlier user messages so tapbacks can
        // still find the bubbles they refer to. Streaming turns show only
        // completed messaging calls, so there is no unfinished text to trim.
        let turn = AgentConversationProjection.visibleMessages(messages).filter { message in
            message.role == .user || (message.role == .assistant && !message.isError && message.timestamp >= startedAt)
        }
        return agentItems(for: turn).compactMap { row in
            guard case .message(let message) = row.kind, message.role == .assistant else { return nil }
            let texts = agentTextParagraphs(of: message).filter { AgentMessageMarkup.parseTapback($0) == nil }
            return texts.isEmpty ? nil : (message.id, texts)
        }
    }

    private static func removingWaitingFooter(from text: String) -> String? {
        guard let end = text.lastIndex(where: { !$0.isWhitespace }) else { return nil }
        let trimmed = text[...end]
        guard trimmed.hasSuffix(TodoContinuation.waitingMessage) else { return nil }
        let lineStart = trimmed.lastIndex(where: { $0.isNewline }).map { text.index(after: $0) } ?? text.startIndex
        guard trimmed[lineStart...].trimmingCharacters(in: .whitespaces) == TodoContinuation.waitingMessage else { return nil }
        let body = text[..<lineStart]
        guard let bodyEnd = body.lastIndex(where: { !$0.isWhitespace }) else { return "" }
        return String(body[...bodyEnd])
    }
}

public struct ChatTranscriptList<AccessoryContent: View>: View {
    @Environment(\.showsTranscriptMessageSlider) private var showsMessageSlider
    @Environment(\.isAgentConversation) private var isAgentConversation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var latestAudibleTapback = Date()
    @State private var navigation = TranscriptMessageNavigation()
    #if os(macOS)
    @State private var hasAppeared = false
    #else
    @State private var initialHistoryPlaced = false
    #endif
    #if os(iOS)
    @State private var tapbackSelection: AgentTapbackSelection?
    #endif
    private let items: [ChatTranscriptListItem]
    private let isStreaming: Bool
    private let shouldScrollToBottom: Bool
    private let scrollToBottomAnimated: Bool
    private let scrollToItemID: String?
    @Binding private var isAtBottom: Bool
    private let hasMorePrevious: () -> Bool
    private let loadMorePrevious: (() async throws -> Void)?
    private let onLoadError: (MessageListLoadDirection, Error) -> Void
    private let rowPadding: EdgeInsets
    private let accessibilityIdentifier: String?
    private let messageImages: ((ChatMessage, String) -> AnyView)?
    private let agentPhoto: ((ChatMessage, AgentPhotoReference) -> AnyView)?
    private let accessoryContent: (ChatTranscriptAccessory) -> AccessoryContent

    public init(
        items: [ChatTranscriptListItem],
        isStreaming: Bool = false,
        shouldScrollToBottom: Bool = false,
        scrollToBottomAnimated: Bool = true,
        scrollToItemID: String? = nil,
        isAtBottom: Binding<Bool> = .constant(true),
        hasMorePrevious: @escaping () -> Bool = { false },
        loadMorePrevious: (() async throws -> Void)? = nil,
        onLoadError: @escaping (MessageListLoadDirection, Error) -> Void = { _, _ in },
        rowPadding: EdgeInsets? = nil,
        accessibilityIdentifier: String? = nil,
        messageImages: ((ChatMessage, String) -> AnyView)? = nil,
        agentPhoto: ((ChatMessage, AgentPhotoReference) -> AnyView)? = nil,
        @ViewBuilder accessoryContent: @escaping (ChatTranscriptAccessory) -> AccessoryContent
    ) {
        self.items = items
        self.isStreaming = isStreaming
        self.shouldScrollToBottom = shouldScrollToBottom
        self.scrollToBottomAnimated = scrollToBottomAnimated
        self.scrollToItemID = scrollToItemID
        self._isAtBottom = isAtBottom
        self.hasMorePrevious = hasMorePrevious
        self.loadMorePrevious = loadMorePrevious
        self.onLoadError = onLoadError
        self.rowPadding = rowPadding ?? Self.defaultRowPadding
        self.accessibilityIdentifier = accessibilityIdentifier
        self.messageImages = messageImages
        self.agentPhoto = agentPhoto
        self.accessoryContent = accessoryContent
    }

    public var body: some View {
        let latestUser = items.last(where: \.isUserMessage)
        let latestUserID = latestUser?.id
        let readingPosition = navigation.readingPosition(for: latestUserID)
        let readingHistory = readingPosition != nil
        #if os(macOS)
        let bottomInset: CGFloat = isAgentConversation ? 32 : (readingPosition?.reservedTailHeight ?? 0)
        let sliderPinned = !isAgentConversation && !readingHistory
            && (isStreaming || items.last(where: { !$0.isMessageListAccessory })?.isUserMessage == true)
            && navigation.surface.hasReservedTail
        let placingAttachment = false
        let placingInitialRows = isAgentConversation && !hasAppeared
        #else
        let bottomInset = readingPosition?.reservedTailHeight ?? 0
        let sliderPinned = false
        // Keep initial placement unanimated while UIKit replaces estimated
        // heights with measured heights, before enabling animated inserts.
        let latestContent = items.last(where: { !$0.isMessageListAccessory })
        let latestContentID = latestContent?.id
        // Sending a photo collapses the composer in the same layout pass.
        // Keep the measured photo anchored across that viewport change.
        let placingAttachment = isAgentConversation && isAtBottom && latestContent?.isPendingAttachment == true
        let placingInitialRows = isAgentConversation && !initialHistoryPlaced && isAtBottom
        #endif
        let followsAgentLayout = isAgentConversation && !placingInitialRows && !placingAttachment && !readingHistory && isAtBottom
        let releasesPin = !isAgentConversation && readingHistory && (readingPosition?.releasesPin == true
            || items.last(where: { !$0.isMessageListAccessory })?.isUserMessage == true)
        MessageList(
            messages: releasesPin ? rowsReleasingPin(on: latestUserID) : items,
            // Agent conversations use the native insertion animation and follow
            // changes in measured row height separately. The native streaming
            // mode otherwise jumps to the end as soon as a row is inserted.
            isStreaming: (placingInitialRows || placingAttachment || (!isAgentConversation && isStreaming)) && !readingHistory,
            shouldScrollToBottom: placingInitialRows || shouldScrollToBottom,
            scrollToBottomAnimated: scrollToBottomAnimated && !reduceMotion,
            // A conversation with an agent reads like a messaging app: new
            // messages land at the bottom instead of pinning the user's to the top.
            userMessagePinning: readingHistory || isAgentConversation ? .never : .whileStreaming,
            bottomInset: bottomInset,
            isAtBottom: Binding(
                get: { placingInitialRows || (!readingHistory && isAtBottom) },
                set: { value in
                    if navigation.readingPosition(for: latestUserID) == nil { isAtBottom = value }
                }
            ),
            hasMorePrevious: hasMorePrevious,
            loadMorePrevious: loadMorePrevious,
            onLoadError: onLoadError
        ) { item in
            rowContent(for: item)
                #if os(iOS)
                .environment(\.presentTapbackPicker, { tapbackSelection = $0 })
                #endif
                .padding(item.agentLayout != nil || (isAgentConversation && item.isAgentTypingAccessory) ? agentRowPadding : rowPadding)
                #if os(macOS)
                .modifier(TranscriptRowMeasurement(id: item.id))
                #endif
                .background {
                    TranscriptScrollReader(surface: navigation.surface)
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        }
        .overlay(alignment: .trailing) {
            if showsMessageSlider {
                TranscriptMessageSliderOverlay(items: items, navigation: navigation, isPinned: sliderPinned) { row in
                    guard let latestUserID else { return }
                    isAtBottom = navigation.select(row: row, latestUserID: latestUserID)
                }
            }
        }
        .task(id: scrollToItemID) {
            guard let scrollToItemID, let row = items.firstIndex(where: { $0.id == scrollToItemID }) else { return }
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
            isAtBottom = navigation.surface.scroll(toRow: row)
        }
        #if os(iOS)
        .task(id: latestContentID) {
            guard isAgentConversation, latestContentID != nil, !initialHistoryPlaced else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            navigation.surface.finishInitialLayout()
            initialHistoryPlaced = true
        }
        .accessibilityHidden(tapbackSelection != nil)
        .overlay {
            if let tapbackSelection {
                AgentTapbackPicker(selection: tapbackSelection) { self.tapbackSelection = nil }
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.97)))
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.26, bounce: 0.12), value: tapbackSelection != nil)
        #endif
        .onChange(of: shouldScrollToBottom) { _, requested in
            if requested { navigation.followLatest() }
        }
        .onChange(of: followsAgentLayout, initial: true) { _, follows in
            navigation.surface.liveFollow.isEnabled = follows
        }
        .onChange(of: reduceMotion, initial: true) { _, reduceMotion in
            navigation.surface.liveFollow.reduceMotion = reduceMotion
        }
        .onChange(of: latestUserID, initial: true) {
            navigation.reset(latestUserID: latestUserID, isAtBottom: $isAtBottom)
        }
        .onChange(of: showsMessageSlider, initial: true) {
            navigation.showsSlider = showsMessageSlider
        }
        .onAppear {
            latestAudibleTapback = Date()
            #if os(macOS)
            if isAgentConversation && !hasAppeared { isAtBottom = true }
            hasAppeared = true
            #endif
        }
        .onChange(of: isAgentConversation ? items.compactMap { $0.agentLayout?.receivedTapback }.max { $0.timestamp < $1.timestamp } : nil) { _, delivery in
            guard let delivery, delivery.timestamp > latestAudibleTapback else { return }
            latestAudibleTapback = delivery.timestamp
            AgentTapbackSound.play()
        }
        .onDisappear {
            navigation.surface.liveFollow.isEnabled = false
            navigation.reset()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityIdentifier ?? "")
    }

    /// MessageList retains a live turn's pin by row ID. Giving that one row a
    /// reading-mode identity releases the pin before the engine handles the
    /// end of bottom-following. The row still renders the live message.
    private func rowsReleasingPin(on latestUserID: String?) -> [ChatTranscriptListItem] {
        items.map { item in
            guard item.id == latestUserID else { return item }
            return ChatTranscriptListItem(id: "unpinned-\(item.id)", kind: item.kind, agentLayout: item.agentLayout)
        }
    }

    @ViewBuilder
    private func rowContent(for item: ChatTranscriptListItem) -> some View {
        switch item.kind {
        case .message(let message):
            ChatTranscriptMessageRow(item: item, mobileImages: messageImages, agentPhoto: agentPhoto)
                .equatable()
                // UIKit can assign the same hosting cell to another message on scroll.
                .id(message.id)
                .transition(message.agentPhoto != nil || (messageImages != nil && !message.localChatImagePaths.isEmpty)
                            ? .identity : messageFadeTransition(role: message.role))
        case .transientGroup:
            ChatTranscriptMessageRow(item: item)
                .equatable()
                .transition(messageFadeTransition(role: .assistant))
        case .accessory(let accessory):
            accessoryContent(accessory)
                .environment(\.agentMessageSelection, nil)
        }
    }

    private func messageFadeTransition(role: Role) -> AnyTransition {
        let anchor: UnitPoint = role == .user ? .bottomTrailing : .bottomLeading
        return .asymmetric(
            insertion: .opacity.combined(with: .scale(scale: 0.98, anchor: anchor))
                .animation(.spring(duration: 0.25, bounce: 0.1)),
            removal: .opacity.animation(.easeOut(duration: 0.15))
        )
    }

    /// Bubbles in a run sit close together; each bubble adds the gap between
    /// senders itself.
    private var agentRowPadding: EdgeInsets {
        EdgeInsets(top: AgentBubbleMetrics.runSpacing / 2, leading: rowPadding.leading, bottom: AgentBubbleMetrics.runSpacing / 2, trailing: rowPadding.trailing)
    }

    private static var defaultRowPadding: EdgeInsets {
        #if os(macOS)
        EdgeInsets(top: 8, leading: 20, bottom: 24, trailing: 20)
        #else
        EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16)
        #endif
    }
}

#if os(macOS)
/// AgentMessageListUI 1.5 caches heights by message ID, but its hosting cell
/// reports changes by height alone. Give a recycled cell a distinct layout
/// pass so it reports the final height even for equally tall messages.
private struct TranscriptRowMeasurement: ViewModifier {
    let id: String
    @State private var measuredID: String

    init(id: String) {
        self.id = id
        _measuredID = State(initialValue: id)
    }

    func body(content: Content) -> some View {
        content
            .padding(.bottom, measuredID == id ? 0 : 1)
            .onGeometryChange(for: String.self) { _ in id } action: { laidOutID in
                measuredID = laidOutID
            }
    }
}
#endif

/// The native list refreshes visible hosting configurations even when only a
/// streaming accessory changed. Compare complete message values so settled
/// markdown and tool history can skip that repeated rendering work.
struct ChatTranscriptMessageRow: View, Equatable {
    let item: ChatTranscriptListItem
    var mobileImages: ((ChatMessage, String) -> AnyView)? = nil
    var agentPhoto: ((ChatMessage, AgentPhotoReference) -> AnyView)? = nil

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.item == rhs.item }
    var body: some View {
        switch item.kind {
        case .message(let message):
            if let layout = item.agentLayout {
                AgentConversationBubble(message: message, layout: layout, groupedPhotos: item.groupedPhotos,
                                        imagePreview: mobileImages,
                                        agentPhotoPreview: agentPhoto.map { render in { render(message, $0) } })
            } else {
                VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 4) {
                    ChatMessageBubble(message: message)
                        .environment(\.chatImagePreview, mobileImages.map { images in { images(message, $0) } })
                    if let photo = message.agentPhoto, let agentPhoto { agentPhoto(message, photo) }
                    if let mobileImages {
                        // Images grouped into a stack already show inside the message.
                        let stacked = Self.stackedImagePaths(in: message)
                        ForEach(message.localChatImagePaths.filter { !stacked.contains($0) }, id: \.self) { path in
                            mobileImages(message, path)
                        }
                    }
                }
                .modifier(AgentMessageDeleteMenu(deletion: message.isStreaming ? nil : AgentMessageDeletion(messageID: message.id)))
            }
        case .transientGroup(let messages):
            ChatTransientGroupSummaryView(messages: messages)
        case .accessory:
            EmptyView()
        }
    }

    static func stackedImagePaths(in message: ChatMessage) -> Set<String> {
        guard message.role == .assistant else { return [] }
        return Set(message.blocks.compactMap(\.text).flatMap(MarkdownImageStacks.stackedImagePaths(in:)))
    }

}

extension ChatMessage {
    /// Older versions saved queued notices as user messages without an origin field.
    var isLegacyAgentNotice: Bool {
        guard role == .user, attachmentPaths.isEmpty, let body = blocks.first?.text, body.hasPrefix("["),
              let newline = body.firstIndex(of: "\n") else { return false }
        let header = body[..<newline]
        if header == "[RxCode event] Something you follow happened:"
            || (header.hasPrefix("[RxCode events] ") && header.hasSuffix(" things you follow happened, in this order:")) {
            return true
        }
        let reportTypes = ["[Helper update]", "[Helper question]", "[Helper needs an answer from the user]",
                           "[Helper needs the user's approval]", "[Helper finished]", "[Helper failed]",
                           "[Teammate reply]", "[Background job finished]"]
        guard reportTypes.contains(where: { header.hasPrefix($0 + " ") }),
              header.hasSuffix(")"), let start = header.range(of: " (job_id: ", options: .backwards)?.upperBound
        else { return false }
        return UUID(uuidString: String(header[start...].dropLast())) != nil
    }
}
