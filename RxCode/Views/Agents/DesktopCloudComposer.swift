import AppKit
import RxAuthSwift
import RxCodeChatKit
import RxCodeCore
import SwiftUI
import UniformTypeIdentifiers

struct DesktopCloudDraft {
    var text = ""
    var attachments: [CloudMessageAttachment] = []
    var attachmentThumbnails: [String: NSImage] = [:]
    var selectedProjects: [ProjectMentionSelection] = []
    var replyQuote: String?
    var replyToMessageID: String?
}

/// Keeps the suggestion menu over the transcript while the native editor retains focus.
struct DesktopCloudComposer<Transcript: View>: View {
    @Binding var draft: DesktopCloudDraft
    let mentionMembers: [CloudConversationMember]
    let accountID: String?
    let waitingForSync: Bool
    let stopped: Bool
    let isBusy: Bool
    let conversationID: String
    let allowsSending: Bool
    private var canSend: Bool {
        allowsSending && (!draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !draft.attachments.isEmpty)
    }
    let send: () -> Void
    let upload: ([URL], Data?) -> Void
    @ViewBuilder var transcript: () -> Transcript

    @State private var mention: CloudAgentMention?
    @State private var focused = false
    @State private var voice = ComposerVoiceSession()
    @State private var focusTrigger: UUID?
    @State private var marked = false
    @State private var highlightedMention = 0
    @Environment(AppState.self) private var app
    @State private var editor = ChatInputEditor()
    @State private var projectResults: CloudMentionSearch.Results?
    @State private var isDragOver = false

    var body: some View {
        VStack(spacing: 0) {
            transcript()
                .overlay(alignment: .bottom) {
                    AgentMentionMenu(matches: mentionMatches, highlighted: highlightedMention, onSelect: insertMention)
                        .padding(8)
                }
            composer
        }
        .task(id: projectSearch) { await loadMentionProjects() }
        .onChange(of: conversationID) { voice.reset() }
        .onChange(of: accountID) {
            voice.reset()
            draft.selectedProjects = []
            projectResults = nil
            mention = nil
        }
    }

    private var chipNames: [String] {
        mentionMembers.flatMap { [$0.name, $0.mentionHandle] } + draft.selectedProjects.map(\.name)
    }

    private var projectSearch: CloudMentionSearch? {
        CloudMentionSearch(accountID: accountID, mention: mention)
    }

    private func loadMentionProjects() async {
        guard let search = projectSearch, app.rxAuth.user?.id == search.accountID else { return }
        do {
            try await Task.sleep(for: .milliseconds(250))
            let projects = try await app.projectCloud.searchProjects(search.query)
            guard !Task.isCancelled, projectSearch == search, app.rxAuth.user?.id == search.accountID else { return }
            projectResults = .init(search, ProjectMentionCandidate.from(cloudProjects: projects, scopeID: search.accountID))
        } catch {
            // Keep cached project matches and member suggestions available offline.
        }
    }

    private var mentionMatches: [CloudMentionOption] {
        guard let mention else { return [] }
        let projects = projectResults?.matches(projectSearch) ?? []
        let cached = ProjectMentionCandidate.from(cloudProjects: app.cloudProjects, scopeID: accountID)
        let matches = projects.isEmpty ? ProjectMentionMatcher.matchingCandidates(for: mention.token.query, in: cached) : projects
        return mention.options(members: mentionMembers, projects: matches)
    }

    private func updateMention() {
        guard let view = editor.textView, !marked, !view.hasMarkedText(),
              view.selectedRange().length == 0, view.string == draft.text else {
            mention = nil
            return
        }
        let active = CloudAgentMention(draft: draft.text, cursor: view.selectedRange().location,
                                       members: mentionMembers, projects: draft.selectedProjects)
        if active != mention {
            mention = active
            highlightedMention = 0
        }
    }

    private func moveMention(_ delta: Int) -> Bool {
        let count = mentionMatches.count
        guard count > 0 else { return false }
        highlightedMention = (highlightedMention + delta + count) % count
        return true
    }

    private func acceptMention() -> Bool {
        let matches = mentionMatches
        guard matches.indices.contains(highlightedMention) else { return false }
        insertMention(matches[highlightedMention])
        return true
    }

    private func insertMention(_ option: CloudMentionOption) {
        guard let active = mention, let view = editor.textView, view.string == active.draft,
              view.selectedRange() == NSRange(location: NSMaxRange(active.token.utf16Range), length: 0),
              !view.hasMarkedText() else { return }
        mention = nil
        let result = active.completing(option, projects: draft.selectedProjects)
        draft.selectedProjects = result.projects
        let replaced = active.token.utf16Range
        let inserted = NSRange(location: replaced.location, length: replaced.length + result.text.utf16.count - active.draft.utf16.count)
        view.insertText((result.text as NSString).substring(with: inserted), replacementRange: replaced)
        view.setSelectedRange(NSRange(location: result.cursor, length: 0))
    }

    private var composer: some View {
        VStack(spacing: 0) {
            if let replyQuote = draft.replyQuote {
                AgentReplyComposerPreview(quote: replyQuote) {
                    withAnimation(.easeOut(duration: 0.2)) {
                        draft.replyQuote = nil
                        draft.replyToMessageID = nil
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if waitingForSync || stopped {
                HStack {
                    Text(waitingForSync ? "Message sent. Waiting for sync…" : "Exchange stopped")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 4)
            }

            VStack(alignment: .leading, spacing: 10) {
                if !draft.attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(draft.attachments) { attachment in
                                attachmentChip(attachment)
                            }
                        }
                    }
                }

                DesktopChatInputField(
                    text: $draft.text, isFocused: $focused, hasMarkedText: $marked,
                    focusTrigger: focusTrigger, placeholder: String(localized: "Type a message..."),
                    onReturn: { if !acceptMention(), canSend { send() } },
                    onUpArrow: { moveMention(-1) },
                    onDownArrow: { moveMention(1) },
                    onTab: acceptMention,
                    onEscape: {
                        guard !mentionMatches.isEmpty else { return false }
                        mention = nil
                        return true
                    },
                    accessibilityIdentifier: "desktop-cloud-composer",
                    onTextViewReady: { [editor] in editor.attach(to: $0, serverNames: []) },
                    onAdd: { attachment, _ in
                        if !attachment.path.isEmpty {
                            upload([URL(fileURLWithPath: attachment.path)], nil)
                        } else if let data = attachment.imageData {
                            upload([URL(fileURLWithPath: attachment.name)], data)
                        }
                        return nil
                    }
                )
                .onChange(of: draft.text) {
                    draft.selectedProjects = ProjectMentionMatcher.reconcileSelections(draft.selectedProjects, in: draft.text)
                    editor.updateMentionChips(names: chipNames)
                    updateMention()
                }
                .onChange(of: chipNames) { editor.updateMentionChips(names: chipNames) }
                .onChange(of: marked) { updateMention() }
                .onChange(of: focused) { if !focused { mention = nil } }
                .onReceive(NotificationCenter.default.publisher(for: NSTextView.didChangeSelectionNotification)) { event in
                    if event.object as? NSTextView === editor.textView { updateMention() }
                }

                HStack(spacing: 10) {
                    Button(action: attachFiles) {
                        Image(systemName: "plus")
                            .font(.system(size: ClaudeTheme.size(15)))
                            .foregroundStyle(ClaudeTheme.textTertiary)
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.borderless)
                    .disabled(draft.attachments.count >= 10)
                    .help("Attach files or images (up to 10)")
                    Spacer()
                    if !canSend && !marked && allowsSending {
                        DesktopVoiceButton(session: voice, draft: draft.text)
                    } else {
                        ClaudeSendButton(isEnabled: canSend, action: send)
                            .keyboardShortcut(.return, modifiers: .command)
                    }
                }
                .frame(height: 32)
            }
            .desktopVoiceInput(session: voice, text: $draft.text, canSend: allowsSending, onSend: send) {
                focusTrigger = UUID()
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 10)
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
        .frame(maxWidth: .infinity)
        .disabled(isBusy)
    }

    private func attachmentChip(_ attachment: CloudMessageAttachment) -> some View {
        HStack(spacing: 6) {
            if let thumbnail = draft.attachmentThumbnails[attachment.id] {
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
                draft.attachments.removeAll { $0.id == attachment.id }
                draft.attachmentThumbnails.removeValue(forKey: attachment.id)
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

    private func attachFiles() {
        guard !isBusy else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            upload(panel.urls, nil)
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
                upload(urls, nil)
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
}
