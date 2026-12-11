import SwiftUI
import TipKit
import UniformTypeIdentifiers
import RxCodeCore

#if os(macOS)

public extension EnvironmentValues {
    @Entry var offersCodingPlan = false
}

private struct MCPMentionLookup: Equatable {
    let directory: String?
    let pickerOpen: Bool
}

private struct FileMentionLookup: Equatable {
    let directory: String
    let query: String
}

struct ComposerExpandedWidthPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Measures the action row's unconstrained (expanded) horizontal width without
/// duplicating its interactive controls or affecting its laid-out geometry.
struct ComposerActionRowIdealWidthLayout: Layout {
    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let row = subviews.first else { return .zero }
        return row.sizeThatFits(proposal)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let row = subviews.first else { return }
        row.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        if subviews.count > 1 {
            let idealWidth = row.sizeThatFits(
                ProposedViewSize(width: nil, height: bounds.height)
            ).width
            subviews[1].place(
                at: bounds.origin,
                proposal: ProposedViewSize(width: idealWidth, height: 0)
            )
        }
    }
}

struct InputBarView<Accessory: View, TopAccessory: View>: View {
    @Environment(\.isAgentConversation) var isAgentConversation
    @Environment(\.offersCodingPlan) private var offersCodingPlan
    @Environment(ChatBridge.self) private var environmentChatBridge: ChatBridge?
    @Environment(WindowState.self) private var environmentWindowState: WindowState?
    @State var isInputFocused: Bool = false
    @State var inputFocusTrigger: UUID? = nil
    @State var inputEditor = ChatInputEditor()

    private let accessory: Accessory
    private let leadingAccessory: AnyView?
    private let footerAccessory: AnyView?
    private let topAccessory: TopAccessory
    private let injectedChatBridge: ChatBridge?
    private let injectedWindowState: WindowState?

    @State private var showFilePicker = false
    @State var showSlashPopup = false
    @State var slashSelectedIndex = 0
    @State private var slashDetailCommand: SlashCommand?
    @State private var imagePreviewAttachment: Attachment?
    @State private var isDragOver = false
    @State var showAtPopup = false
    @State private var atPopupPlacement: AtMentionPopupPlacement?
    @State var atCategory: AtMentionCategory = .all
    @State var atSelectedID: AtMentionSuggestion.ID?
    @State var activeAtMention: ActiveAtMention?
    @State var completedMentionDraft: String?
    @State private var fileMatches: (lookup: FileMentionLookup, entries: [AtFileEntry])?
    @State private var loadedServers: (directory: String, names: [String])?
    @State private var shortcuts: [ChatShortcut] = []
    @State var messageHistory = ComposerMessageHistory()
    @State var recalledHistoryText: String?
    @State var textFieldLayoutID = 0
    @State var measuredInputHeight: CGFloat = 20
    @State var inputHasMarkedText = false
    /// Queued messages whose "steer now" was declined by the running turn.
    /// Non-private because the queue UI lives in an InputBarView extension in
    /// another file; it renders these as an inline "still queued" note.
    @State var steerDeclinedIDs: Set<UUID> = []
    @State private var expandedActionRowWidth: CGFloat = 0

    /// Horizontal padding outside `composerActionRow` (inner 14pt * 2 + outer 8pt * 2)
    /// plus a small rounding margin so `ViewThatFits` reliably expands at the threshold.
    private static var composerHorizontalChrome: CGFloat { 48 }

    init(
        leadingAccessory: AnyView? = nil,
        footerAccessory: AnyView? = nil,
        accessory: Accessory,
        @ViewBuilder topAccessory: () -> TopAccessory
    ) {
        self.leadingAccessory = leadingAccessory
        self.footerAccessory = footerAccessory
        self.accessory = accessory
        self.topAccessory = topAccessory()
        self.injectedChatBridge = nil
        self.injectedWindowState = nil
    }

    init(
        windowState: WindowState,
        chatBridge: ChatBridge,
        accessory: Accessory,
        @ViewBuilder topAccessory: () -> TopAccessory
    ) {
        self.leadingAccessory = nil
        self.footerAccessory = nil
        self.accessory = accessory
        self.topAccessory = topAccessory()
        self.injectedChatBridge = chatBridge
        self.injectedWindowState = windowState
    }

    var chatBridge: ChatBridge {
        injectedChatBridge ?? environmentChatBridge!
    }

    var windowState: WindowState {
        injectedWindowState ?? environmentWindowState!
    }

    var body: some View {
        let fileLookup = fileMentionLookup
        VStack(spacing: 0) {
            if let parent = implicitStudioParent {
                HStack {
                    StudioImplicitParentCard(path: parent) {
                        imagePreviewAttachment = Attachment(type: .image, name: URL(fileURLWithPath: parent).lastPathComponent, path: parent)
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
            }

            if !isAgentConversation, !windowState.messageQueue.isEmpty {
                queuedMessagePreviews
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            topAccessory

            if isAgentConversation, let quote = windowState.agentReplyQuote {
                AgentReplyComposerPreview(quote: quote) {
                    withAnimation(.easeOut(duration: 0.2)) { windowState.agentReplyQuote = nil }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            VStack(spacing: 0) {
                inputComposer
                    .padding(.horizontal, 14)
                    .padding(.top, 16)
                    .padding(.bottom, 10)
                if let footerAccessory, !isAgentConversation {
                    composerFooter(footerAccessory)
                }
            }
            .background(ClaudeTheme.inputBackground)
            .clipShape(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusPill))
            .overlay(
                RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusPill)
                    .strokeBorder(ClaudeTheme.inputBorder, lineWidth: 1)
            )
            .padding(.horizontal, 8)
            .padding(.top, 0)
            .padding(.bottom, 12)
            .sheet(item: $slashDetailCommand) { cmd in
                CommandDetailSheet(command: cmd)
                    .mobileSheetPresentation()
            }
            .sheet(item: $imagePreviewAttachment) { attachment in
                ImagePreviewSheet(attachment: attachment)
                    .mobileSheetPresentation()
            }
            .onDrop(of: [.fileURL, .image], isTargeted: $isDragOver) { providers in
                processItemProviders(providers)
                return true
            }
            .overlay { dragOverlay }
        }
        .overlay(alignment: .top) {
            VStack {
                if showSlashPopup && !slashFilteredCommands.isEmpty {
                    SlashCommandPopup(
                        query: slashQuery,
                        agent: chatBridge.agentProvider,
                        onSelect: { cmd in selectSlashCommand(cmd) },
                        selectedIndex: $slashSelectedIndex
                    )
                    .transition(.offset(y: 10).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .offset(y: -4)
            .alignmentGuide(.top) { $0[.bottom] }
        }
        .onGeometryChange(for: AtMentionPopupPlacement.self) { proxy in
            AtMentionPopupPlacement(
                composerHeight: proxy.size.height,
                viewport: proxy.bounds(of: .named(AtMentionPopupPlacement.coordinateSpace))
            )
        } action: { atPopupPlacement = $0 }
        .overlay(alignment: .top) {
            if showAtPopup, let atPopupPlacement, atPopupPlacement.height > 0 {
                let sections = atSections
                AtMentionPopup(
                    height: atPopupPlacement.height,
                    category: atCategory,
                    sections: sections,
                    selectedID: selectedAtSuggestion(in: sections.flatMap(\.suggestions))?.id,
                    isSearchingFiles: isSearchingMentionFiles,
                    onSelectCategory: selectAtCategory,
                    onSelectSuggestion: selectAtSuggestion
                )
                .padding(.horizontal, 16)
                .offset(y: atPopupPlacement.top)
                .transition(.opacity)
            }
        }
        .zIndex(showAtPopup ? 1 : 0)
        .onChange(of: showAtPopup) { _, isOpen in
            if isOpen {
                inputEditor.startMentionArrowNavigation { step in
                    guard showAtPopup, let activeAtMention,
                          currentAtMention(in: windowState.inputText) == activeAtMention else { return false }
                    selectAtCategory(atCategory.offset(by: step))
                    return true
                }
            } else {
                inputEditor.stopMentionArrowNavigation()
            }
        }
        .onDisappear { inputEditor.stopMentionArrowNavigation() }
        .onChange(of: windowState.requestInputFocus) { _, newValue in
            if newValue {
                inputFocusTrigger = UUID()
                windowState.requestInputFocus = false
            }
        }
        .onChange(of: windowState.currentSessionId) { _, _ in
            messageHistory = ComposerMessageHistory()
            recalledHistoryText = nil
            showAtPopup = false
            activeAtMention = nil
            // Queue auto-flush is owned by AppState (`flushNextQueuedMessageIfNeeded`)
            // so the macOS and mobile paths share one arbiter — no duplicate sends.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                inputFocusTrigger = UUID()
            }
        }
        .onAppear {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                inputFocusTrigger = UUID()
            }
            shortcuts = ChatShortcutRegistry.currentShortcuts
        }
        .task(id: fileMentionDirectory) {
            if let directory = fileMentionDirectory {
                AtFileSearch.prefetch(projectPath: directory)
            }
        }
        .task(id: fileLookup) {
            guard let fileLookup, fileMatches?.lookup != fileLookup else { return }
            let entries = await AtFileSearch.search(query: fileLookup.query, projectPath: fileLookup.directory)
            guard !Task.isCancelled else { return }
            fileMatches = (fileLookup, entries)
        }
        .task(id: MCPMentionLookup(directory: mcpMentionDirectory, pickerOpen: showAtPopup)) {
            guard let directory = mcpMentionDirectory else { return }
            guard showAtPopup || loadedServers?.directory != directory else { return }
            let names = await chatBridge.mcpMentionNamesHandler?(directory) ?? []
            guard !Task.isCancelled else { return }
            loadedServers = (directory, names)
        }
        .onReceive(NotificationCenter.default.publisher(for: .chatShortcutsDidChange)) { _ in
            shortcuts = ChatShortcutRegistry.currentShortcuts
        }
        .frame(maxWidth: .infinity)
        .preference(
            key: ComposerExpandedWidthPreferenceKey.self,
            value: expandedActionRowWidth > 0 ? expandedActionRowWidth + Self.composerHorizontalChrome : 0
        )
        .rxCodeAttachmentPreviews()
        .contentShape(Rectangle())
        .onTapGesture { inputFocusTrigger = UUID() }
    }

    // MARK: - Input Composer

    private var awaitingPlanDecision: Bool {
        chatBridge.hasPendingPlanDecision && chatBridge.interruptedSessionID == nil
    }

    private var needsVideoStartImage: Bool {
        chatBridge.isVideoModel && chatBridge.videoRequiresStartImage
            && !windowState.attachments.contains(where: { $0.type == .image })
    }

    @ViewBuilder
    private var inputComposer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if needsVideoStartImage {
                Button { showFilePicker = true } label: {
                    Label("Attach a required start image", systemImage: "photo.badge.plus")
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("video-start-image-required")
            }
            inputTextField
            ComposerActionRowIdealWidthLayout {
                composerActionRow
                Color.clear
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        ceil(proxy.size.width)
                    } action: { width in
                        expandedActionRowWidth = width
                    }
            }
        }
        .disabled(awaitingPlanDecision)
        .opacity(awaitingPlanDecision ? 0.55 : 1.0)
        .animation(.easeInOut(duration: 0.15), value: awaitingPlanDecision)
    }

    /// Context strip docked to the bottom of the composer card — where and how
    /// the next turn runs (project, branch, permission mode), kept apart from
    /// the send-side controls in the action row.
    private func composerFooter(_ content: AnyView) -> some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(ClaudeTheme.inputBorder.opacity(0.7))
                .frame(height: 1)
            content
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                .background(ClaudeTheme.surfaceSecondary.opacity(0.35))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer-context-footer")
    }

    private var composerActionRow: some View {
        HStack(spacing: leadingAccessory == nil ? 10 : 6) {
            attachButton

            if chatBridge.studioKind.isStudio {
                studioControls
                studioModeChip
                    .transition(.scale(scale: 0.95).combined(with: .opacity))
                StudioSetupButton(kind: chatBridge.studioKind)
            }

            if windowState.sessionPlanMode {
                planModeChip
                    .transition(.scale(scale: 0.95).combined(with: .opacity))
            }

            if isAgentConversation {
                Spacer(minLength: 0)
            } else if leadingAccessory != nil {
                Spacer(minLength: 0)
                accessory
                // Model and thinking-level pickers sit just left of the send button.
                leadingAccessory
            } else {
                accessory
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            sendOrStopControls
        }
        .frame(height: 32)
        .animation(.easeInOut(duration: 0.15), value: windowState.sessionPlanMode)
        .animation(.easeInOut(duration: 0.15), value: chatBridge.studioKind)
    }

    private var hasComposerContent: Bool {
        !windowState.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || inputHasMarkedText
            || !windowState.attachments.isEmpty
    }

    @ViewBuilder
    private var sendOrStopControls: some View {
        HStack(spacing: 8) {
            if !isAgentConversation, let id = chatBridge.interruptedSessionID {
                Button {
                    Task { await chatBridge.resumeInterruptedTurnHandler?(id) }
                } label: {
                    Label("Resume", systemImage: "play.fill")
                }
                .controlSize(.small)
                .help("Resume the interrupted conversation")
                .accessibilityIdentifier("resume-interrupted-turn")
            }
            // While streaming, show the send button only when the user has typed
            // something to enqueue. When idle, always show send (disabled when empty).
            if isAgentConversation || (!chatBridge.isStreaming && chatBridge.interruptedSessionID == nil) || hasComposerContent {
                if !showSlashPopup {
                    ClaudeSendButton(
                        isEnabled: hasComposerContent && !needsVideoStartImage,
                        action: sendMessage
                    )
                    .keyboardShortcut(.return, modifiers: .command)
                    .accessibilityLabel(chatBridge.isVideoModel ? "Generate Video" : "Send Message")
                } else {
                    ClaudeSendButton(isEnabled: false, action: {}).disabled(true)
                }
            }

            if !isAgentConversation, chatBridge.isStreaming {
                ClaudeStopButton(action: stopGeneration)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.15), value: chatBridge.isStreaming)
    }

    private func stopGeneration() {
        Task { await chatBridge.cancelStreaming() }
    }

    private var attachButton: some View {
        Menu {
            Button {
                showFilePicker = true
            } label: {
                Label("Attach file…", systemImage: "paperclip")
            }

            Divider()

            if offersCodingPlan {
                Button {
                    windowState.chatCreationIntent = ChatCreationIntent(.plan, sessionID: windowState.currentSessionId, goal: windowState.inputText)
                } label: {
                    Label("Plan Mode…", systemImage: "list.bullet.rectangle")
                }
                .accessibilityIdentifier("composer-plan-mode")
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: ClaudeTheme.size(15), weight: .regular))
                .foregroundStyle(windowState.sessionPlanMode ? ClaudeTheme.accent : ClaudeTheme.textTertiary)
                .frame(width: 32, height: 32)
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Add")
        .accessibilityIdentifier("composer-add-menu")
        .popoverTip(ChatFeatureTips.PlanModeTip(), arrowEdge: .top)
        .fileImporter(
            isPresented: $showFilePicker,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            handleFileImport(result)
        }
    }

    private var planModeChip: some View {
        Button {
            Task { await chatBridge.togglePlanMode() }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "checklist")
                    .font(.system(size: ClaudeTheme.size(10), weight: .semibold))

                Text("Plan", bundle: .module)
                    .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                    .lineLimit(1)

                Image(systemName: "xmark")
                    .font(.system(size: ClaudeTheme.size(8), weight: .bold))
            }
            .foregroundStyle(ClaudeTheme.accent)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(ClaudeTheme.accentSubtle, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(ClaudeTheme.accent.opacity(0.35), lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(String(localized: "Turn off plan mode", bundle: .module))
        .accessibilityIdentifier("plan-mode-chip")
    }

    /// The selected studio's quality and generation settings.
    @ViewBuilder
    private var studioControls: some View {
        switch chatBridge.studioKind {
        case .video:
            VideoQualityPicker()
        case .image:
            ImageQualityPicker()
            StudioModelConfigControl(kind: .image)
        case .audio:
            AudioSettingsPicker()
            StudioModelConfigControl(kind: .audio)
        case .decision: DecisionSettingsPicker()
        case .chat: EmptyView()
        }
    }

    /// Shown while the selected model is a studio model. Not a toggle: the
    /// model itself decides it, so it is informational and switches with the
    /// picker. An attached image turns the image chip into Refine.
    private var studioModeChip: some View {
        let kind = chatBridge.studioKind
        let isRefining = kind == .image && windowState.attachments.contains { $0.type == .image }
        return HStack(spacing: 5) {
            Image(systemName: isRefining ? "wand.and.stars" : kind.systemImage)
                .font(.system(size: ClaudeTheme.size(10), weight: .semibold))

            Text(isRefining ? String(localized: "Refine", bundle: .module) : kind.title)
                .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(ClaudeTheme.accentText)
        .padding(.horizontal, 9)
        .frame(height: 26)
        .background(ClaudeTheme.accentSubtle, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(ClaudeTheme.accent.opacity(0.35), lineWidth: 1)
        )
        .help(studioChipHelp(kind, isRefining: isRefining))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(kind == .video ? "video-mode-chip" : "studio-mode-chip")
    }

    private func studioChipHelp(_ kind: LocalStudioKind, isRefining: Bool) -> String {
        switch kind {
        case .video: String(localized: "This model generates a video from your message", bundle: .module)
        case .image: isRefining
            ? String(localized: "The attached image is refined with your message", bundle: .module)
            : String(localized: "This model generates an image from your message", bundle: .module)
        case .audio: String(localized: "This model speaks your message, or transcribes an attached audio file", bundle: .module)
        case .decision: String(localized: "This model judges your question against the options above", bundle: .module)
        case .chat: ""
        }
    }

    var composerPlaceholder: String {
        switch chatBridge.studioKind {
        case .video: String(localized: "Describe a video…", bundle: .module)
        case .image: String(localized: "Describe an image…", bundle: .module)
        case .audio: String(localized: "Type what to say, or attach audio to transcribe…", bundle: .module)
        case .decision: String(localized: "Ask a question to decide…", bundle: .module)
        case .chat: String(localized: "Type a message...", bundle: .module)
        }
    }

    // MARK: - Slash / At Queries

    private var slashQuery: String {
        let text = windowState.inputText
        guard !text.contains(" ") else { return "" }
        guard text.hasPrefix("/") else { return "" }
        return text
    }

    var slashFilteredCommands: [SlashCommand] {
        SlashCommandRegistry.filtered(by: slashQuery, agent: chatBridge.agentProvider)
            .filter { !isAgentConversation || $0.name != "model" }
    }

    var userMessageHistory: [String] {
        if isAgentConversation { return ComposerMessageHistory.agentMessages(in: chatBridge.messages) }
        return chatBridge.messages.filter { $0.role == .user }.map(\.content)
    }

    private var fileMentionDirectory: String? {
        chatBridge.workingDirectory ?? windowState.selectedProject?.path
    }

    private var fileMentionLookup: FileMentionLookup? {
        guard showAtPopup, atCategory.includes(.files), let directory = fileMentionDirectory,
              let activeAtMention else { return nil }
        return FileMentionLookup(directory: directory, query: activeAtMention.query.lowercased())
    }

    private var isSearchingMentionFiles: Bool {
        guard let lookup = fileMentionLookup else { return false }
        return fileMatches?.lookup != lookup
    }

    private var mcpMentionDirectory: String? {
        guard windowState.inputText.contains("@"), chatBridge.agentProvider.staticCapabilities.contains(.mcpServers),
              !chatBridge.studioKind.isStudio else { return nil }
        return chatBridge.workingDirectory ?? windowState.selectedProject?.path
    }

    var serverNames: [String] {
        guard let loadedServers, loadedServers.directory == mcpMentionDirectory else { return [] }
        return loadedServers.names
    }

    private var atSections: [AtMentionSection] {
        guard let query = activeAtMention?.query else { return [] }
        func matches(_ text: String) -> Bool {
            query.isEmpty || text.localizedCaseInsensitiveContains(query)
        }

        // Keep shortcuts first in All so an existing shortcut stays the first selection.
        let categories: [AtMentionCategory] = [.shortcuts, .mcp, .files, .projects]
        return categories.filter { atCategory.includes($0) }.compactMap { category in
            let suggestions: [AtMentionSuggestion]
            switch category {
            case .all:
                return nil
            case .shortcuts:
                let matching = query.isEmpty
                    ? Array(shortcuts.prefix(20))
                    : shortcuts.filter { matches($0.name) || matches($0.message) }
                suggestions = matching.map(AtMentionSuggestion.shortcut)
            case .mcp:
                suggestions = serverNames.filter(matches).map(AtMentionSuggestion.server)
            case .files:
                guard let fileMatches, fileMatches.lookup == fileMentionLookup else { return nil }
                suggestions = fileMatches.entries.map(AtMentionSuggestion.file)
            case .projects:
                let candidates = projectMentionCandidates
                let details = ProjectMentionCandidate.displayDetails(for: candidates)
                suggestions = ProjectMentionMatcher.matchingCandidates(for: query, in: candidates).map {
                    .project($0, detail: details[$0.id] ?? nil)
                }
            }
            return suggestions.isEmpty ? nil : AtMentionSection(category: category, suggestions: suggestions)
        }
    }

    func selectSlashCommand(_ cmd: SlashCommand) {
        withAnimation(.easeOut(duration: 0.15)) { showSlashPopup = false }
        if cmd.acceptsInput && !cmd.isInteractive {
            windowState.inputText = cmd.command + " "
        } else {
            windowState.inputText = ""
            chatBridge.markUserSendRequested()
            Task { await chatBridge.sendSlashCommand(cmd.command) }
        }
    }

    private func selectAtCategory(_ category: AtMentionCategory) {
        guard category != atCategory else { return }
        atCategory = category
        atSelectedID = nil
    }

    private func selectedAtSuggestion(in suggestions: [AtMentionSuggestion]) -> AtMentionSuggestion? {
        suggestions.first { $0.id == atSelectedID } ?? suggestions.first
    }

    func moveAtSelection(by step: Int) -> Bool {
        guard showAtPopup else { return false }
        let suggestions = atSections.flatMap(\.suggestions)
        guard !suggestions.isEmpty else { return true }
        let index = suggestions.firstIndex { $0.id == atSelectedID } ?? 0
        atSelectedID = suggestions[(index + step + suggestions.count) % suggestions.count].id
        return true
    }

    func selectCurrentAtSuggestion() -> Bool {
        guard showAtPopup,
              let suggestion = selectedAtSuggestion(in: atSections.flatMap(\.suggestions)) else { return false }
        selectAtSuggestion(suggestion)
        return true
    }

    private func selectAtSuggestion(_ suggestion: AtMentionSuggestion) {
        let text = windowState.inputText
        guard let active = currentAtMention(in: text), active == activeAtMention else { return }
        withAnimation(.easeOut(duration: 0.15)) { showAtPopup = false }

        switch suggestion {
        case .shortcut(let shortcut):
            if shortcut.isTerminalCommand {
                replaceMention(active, in: text, with: "")
                guard !chatBridge.isStreaming else { return }
                Task { await chatBridge.runTerminalCommand(shortcut.message) }
            } else {
                replaceMention(active, in: text, with: shortcut.message)
            }
        case .server(let name):
            insertMentionToken(name, in: text, active: active)
        case .file(let file):
            insertMentionToken(file.relativePath, in: text, active: active)
        case .project(let project, _):
            let result = ProjectMentionMatcher.applySelection(
                project, in: text, activeMention: active, existingSelections: windowState.selectedProjectMentions
            )
            windowState.selectedProjectMentions = result.selections
            applyMentionEdit(active, in: text, updated: result.text, cursor: result.cursorUTF16Offset)
        }
    }

    private func insertMentionToken(_ name: String, in text: String, active: ActiveAtMention) {
        let result = ProjectMentionMatcher.applyToken(name, in: text, activeMention: active)
        applyMentionEdit(active, in: text, updated: result.text, cursor: result.cursorUTF16Offset)
    }

    private func replaceMention(_ active: ActiveAtMention, in text: String, with replacement: String) {
        var updated = text
        updated.replaceSubrange(active.range, with: replacement)
        applyMentionEdit(active, in: text, updated: updated, cursor: active.utf16Range.location + replacement.utf16.count)
    }

    private func applyMentionEdit(_ active: ActiveAtMention, in text: String, updated: String, cursor: Int) {
        completedMentionDraft = updated
        if let editor = inputEditor.textView, editor.string == text {
            let replacementRange = NSRange(
                location: active.utf16Range.location,
                length: active.utf16Range.length + updated.utf16.count - text.utf16.count
            )
            let replacement = (updated as NSString).substring(with: replacementRange)
            editor.insertText(replacement, replacementRange: active.utf16Range)
            editor.setSelectedRange(NSRange(location: cursor, length: 0))
        }
        if windowState.inputText != updated { windowState.inputText = updated }
    }

    private var projectMentionCandidates: [ProjectMentionCandidate] {
        chatBridge.projectMentionCandidatesHandler?() ?? []
    }

    func currentAtMention(in text: String) -> ActiveAtMention? {
        guard text.contains("@") else { return nil }
        let editor = inputEditor.textView
        let offset: Int
        if let editor, editor.string == text {
            let selection = editor.selectedRange()
            guard !editor.hasMarkedText(), selection.length == 0 else { return nil }
            offset = selection.location
        } else {
            offset = text.utf16.count
        }
        return ProjectMentionMatcher.activeMention(
            in: text, cursorUTF16Offset: offset, candidates: projectMentionCandidates,
            selectedMentions: windowState.selectedProjectMentions
        )
    }

    // MARK: - Drag Overlay

    @ViewBuilder private var dragOverlay: some View {
        if isDragOver {
            let shape = RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusPill)
            shape
                .strokeBorder(ClaudeTheme.accent.opacity(0.6), lineWidth: 2, antialiased: true)
                .background(ClaudeTheme.accent.opacity(0.05), in: shape)
                .padding(.horizontal, 16)
                .allowsHitTesting(false)
        }
    }

    // MARK: - Attachment Previews

    /// The image studio continues from the thread's newest image unless an
    /// image is attached; shown so the parent of the next prompt is visible.
    private var implicitStudioParent: String? {
        guard chatBridge.studioKind == .image, !windowState.attachments.contains(where: { $0.type == .image }),
              let toolName = LocalStudioKind.image.toolName else { return nil }
        for message in chatBridge.messages.reversed() {
            for call in message.toolCalls.reversed() where call.name.lowercased() == toolName.lowercased() && !call.isError {
                // Same pick as the harness, even if the file is gone, so the
                // card never shows a parent the next prompt won't use.
                if let path = GenerationTake.decode(call.result)["savedPath"]?.stringValue, !path.isEmpty { return path }
            }
        }
        return nil
    }

    // MARK: - Send / Return

    private func sendMessage() {
        guard !awaitingPlanDecision, !needsVideoStartImage else { return }
        guard !windowState.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !windowState.attachments.isEmpty else { return }
        messageHistory = ComposerMessageHistory()
        recalledHistoryText = nil

        // A decision travels as its question plus the options above the composer.
        if chatBridge.studioKind == .decision {
            let request = DecisionRequest(question: windowState.inputText, options: windowState.decisionDraft.options)
            windowState.inputText = request.messageText
        }

        if !isAgentConversation && (chatBridge.isStreaming || chatBridge.queueDispatchInProgress) {
            // Sending mid-turn queues by default: the message goes out when the
            // current response finishes. The queued row is where the user
            // overrides that — steering it into the running turn, or
            // interrupting to send it straight away.
            withAnimation(.easeOut(duration: 0.2)) {
                chatBridge.enqueueMessage(text: windowState.inputText, attachments: windowState.attachments)
            }
            windowState.inputText = ""
            windowState.attachments = []
            resetIMEState()
            return
        }

        if isAgentConversation, let quote = windowState.agentReplyQuote {
            windowState.inputText = AgentMessageMarkup.reply(to: quote, text: windowState.inputText)
            windowState.agentReplyQuote = nil
        }

        chatBridge.markUserSendRequested()
        Task { await chatBridge.send() }
        resetIMEState()
    }

    func handleReturnKey() {
        // IMETextView dispatches doCommand(insertNewline:) only after the IME has finalized any
        // composing text, so windowState.inputText is already up-to-date here.
        if showSlashPopup && !slashFilteredCommands.isEmpty {
            let commands = slashFilteredCommands
            if slashSelectedIndex < commands.count {
                selectSlashCommand(commands[slashSelectedIndex])
            }
            return
        }
        if selectCurrentAtSuggestion() || isSearchingMentionFiles { return }
        sendMessage()
    }

}
#endif
