import AppKit
import RxCodeChatKit
import RxCodeCore
import SwiftUI
import UniformTypeIdentifiers

struct DesktopCloudConversationContext {
    let conversation: CloudConversation
    let contacts: [CloudAgentContact]
    let api: CloudAgentClient
    let onUpdate: (CloudConversation) -> Void
    let onRevoke: () -> Void
    let onBack: () -> Void
}

struct DesktopCloudConversationView: View {
    @Binding var sidebarVisible: Bool
    let context: DesktopCloudConversationContext

    @State private var messages: [CloudMessage] = []
    @State private var lastReceivedSeq = 0
    @State private var lastReadSeq = 0
    @State private var connection = Connection.connecting
    @State private var stopped = false
    @State private var editingMembers = false
    @State private var followingLatest = true
    @State private var text = ""
    @State private var attachments: [CloudMessageAttachment] = []
    @State private var explicitMentions: Set<String> = []
    @State private var pending: Outgoing?
    @State private var acceptedSequence: Int?
    @State private var activity: String?
    @State private var error: String?

    private enum Connection { case connecting, connected, reconnecting }

    private struct Outgoing: Equatable {
        let id: String
        let text: String
        let attachmentIDs: [String]
        let mentions: [String]
    }

    private var conversation: CloudConversation { context.conversation }
    private var members: [CloudConversationMember] { conversation.members.filter { $0.memberType == "agent" } }
    private var canSend: Bool { activity == nil && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty) }
    private let bottom = "cloud-transcript-bottom"

    var body: some View {
        VStack(spacing: 0) {
            header
            ClaudeThemeDivider()
            transcript
            ClaudeThemeDivider()
            composer
        }
        .task(id: conversation.id) { await listen() }
        .task(id: lastReceivedSeq) {
            let sequence = lastReceivedSeq
            guard sequence > max(lastReadSeq, conversation.lastReadSeq) else { return }
            do {
                try await Task.sleep(for: .milliseconds(250))
                try await context.api.markRead(conversationId: conversation.id, lastReadSeq: sequence)
                if !Task.isCancelled { lastReadSeq = max(lastReadSeq, sequence) }
            } catch { return }
        }
        .sheet(isPresented: $editingMembers) {
            DesktopCloudGroupEditor(contacts: context.contacts, api: context.api, group: conversation, onSaved: context.onUpdate)
        }
        .overlay {
            if let activity { PetActionStatusOverlay(message: activity) }
        }
        .alert("Cloud Conversation", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    private var header: some View {
        AgentPageHeader(sidebarVisible: $sidebarVisible) {
            Button(action: context.onBack) {
                Label("Team", systemImage: "chevron.left")
            }
            .buttonStyle(.borderless)
            if conversation.kind == "direct", let member = members.first,
               let contact = context.contacts.first(where: { $0.id == member.memberId }) {
                DesktopCloudAgentAvatar(contact: contact, api: context.api, size: 28)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(conversation.desktopDisplayName)
                    .font(.headline)
                    .lineLimit(1)
                if conversation.kind == "group" {
                    Text(members.map(\.name).joined(separator: ", "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            DesktopCloudTag()
        } trailing: {
            if connection != .connected {
                Label(connection == .connecting ? "Connecting…" : "Reconnecting…", systemImage: "arrow.trianglehead.clockwise")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if conversation.kind == "group" {
                Button("Edit Members", systemImage: "person.2") { editingMembers = true }
                    .buttonStyle(.borderless)
                    .disabled(activity != nil)
            }
            Button("Stop", systemImage: "stop.circle", action: stop)
                .buttonStyle(.borderless)
                .disabled(activity != nil || stopped)
                .help("Stop the agent exchange")
        }
    }

    private var transcript: some View {
        Group {
            if messages.isEmpty {
                if connection == .connecting {
                    ProgressView("Loading conversation…")
                } else {
                    ContentUnavailableView("No Messages", systemImage: "bubble.left.and.bubble.right")
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(messages) { message in
                                messageRow(message)
                            }
                            Color.clear.frame(height: 1).id(bottom)
                        }
                        .padding(18)
                        .frame(maxWidth: 820)
                        .frame(maxWidth: .infinity)
                    }
                    .defaultScrollAnchor(.bottom, for: .initialOffset)
                    .onScrollGeometryChange(for: Bool.self) { geometry in
                        geometry.visibleRect.maxY >= geometry.contentSize.height - 40
                    } action: { _, atBottom in
                        followingLatest = atBottom
                    }
                    .onChange(of: messages.last?.seq) {
                        if followingLatest { proxy.scrollTo(bottom, anchor: .bottom) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("desktop-cloud-transcript")
    }

    private func messageRow(_ message: CloudMessage) -> some View {
        let sentByUser = message.senderType == "user"
        return HStack {
            if sentByUser { Spacer(minLength: 36) }
            VStack(alignment: .leading, spacing: 6) {
                Text(sentByUser ? String(localized: "You") : message.senderName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if !message.text.isEmpty {
                    MarkdownContentView(text: message.text)
                }
                ForEach(message.attachments) { attachment in
                    Button {
                        download(attachment)
                    } label: {
                        Label(attachment.filename, systemImage: "arrow.down.circle")
                    }
                    .help("Download \(attachment.filename)")
                    .disabled(activity != nil)
                }
            }
            .padding(10)
            .background(
                sentByUser ? ClaudeTheme.accent.opacity(0.10) : ClaudeTheme.surfaceSecondary,
                in: .rect(cornerRadius: ClaudeTheme.cornerRadiusMedium)
            )
            if !sentByUser { Spacer(minLength: 36) }
        }
        .accessibilityElement(children: .contain)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if acceptedSequence != nil || stopped {
                Text(acceptedSequence != nil ? "Message sent. Waiting for sync…" : "Exchange stopped")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !attachments.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(attachments) { attachment in
                            HStack {
                                Label(attachment.filename, systemImage: "paperclip")
                                    .lineLimit(1)
                                Button {
                                    attachments.removeAll { $0.id == attachment.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Remove \(attachment.filename)")
                            }
                            .padding(6)
                            .background(ClaudeTheme.surfaceSecondary, in: .rect(cornerRadius: 6))
                        }
                    }
                }
            }
            TextField("Message \(conversation.desktopDisplayName)…", text: $text, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...7)
                .accessibilityIdentifier("desktop-cloud-composer")
            HStack {
                Button("Attach Files", systemImage: "paperclip", action: attachFiles)
                    .disabled(attachments.count >= 10)
                if conversation.kind == "group" && !members.isEmpty {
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
                    }
                    .fixedSize()
                    ForEach(members.filter { explicitMentions.contains($0.memberId) }, id: \.memberId) { member in
                        Text("@\(member.name)")
                            .font(.caption)
                            .foregroundStyle(ClaudeTheme.accentText)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Button("Send", systemImage: "arrow.up.circle.fill", action: send)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!canSend)
            }
        }
        .disabled(activity != nil)
        .padding(12)
    }

    private func listen() async {
        for await event in context.api.events(conversationId: conversation.id, afterSeq: lastReceivedSeq) {
            guard !Task.isCancelled else { return }
            switch event {
            case .messages(let incoming, let position):
                messages.append(contentsOf: incoming)
                lastReceivedSeq = position
                if let acceptedSequence, position >= acceptedSequence { self.acceptedSequence = nil }
                if let pending, incoming.contains(where: { $0.clientMessageId == pending.id }) {
                    if currentDraftMatches(pending) { clearComposer() }
                    self.pending = nil
                }
            case .connected:
                connection = .connected
            case .reconnecting:
                connection = .reconnecting
            case .stopped:
                stopped = true
            case .revoked:
                context.onRevoke()
                return
            }
        }
    }

    private func currentDraftMatches(_ outgoing: Outgoing) -> Bool {
        outgoing.text == text.trimmingCharacters(in: .whitespacesAndNewlines)
            && outgoing.attachmentIDs == attachments.map(\.id) && outgoing.mentions == mentionIDs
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
                attachmentIDs: attachments.map(\.id), mentions: mentionIDs
            )
        }
        pending = outgoing
        activity = String(localized: "Sending message…")
        Task {
            defer { activity = nil }
            do {
                let receipt = try await context.api.postMessage(
                    conversationId: conversation.id, text: outgoing.text, attachmentIds: outgoing.attachmentIDs,
                    mentionedAgentIds: outgoing.mentions, clientMessageId: outgoing.id
                )
                if receipt.seq > lastReceivedSeq { acceptedSequence = receipt.seq }
                if currentDraftMatches(outgoing) { clearComposer() }
                pending = nil
                stopped = false
                followingLatest = true
            } catch {
                if pending?.id == outgoing.id { self.error = error.localizedDescription }
            }
        }
    }

    private func clearComposer() {
        text = ""
        attachments = []
        explicitMentions = []
    }

    private func stop() {
        guard activity == nil else { return }
        activity = String(localized: "Stopping exchange…")
        Task {
            defer { activity = nil }
            do {
                try await context.api.stop(conversationId: conversation.id)
                stopped = true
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

    private func upload(_ urls: [URL]) {
        let remaining = 10 - attachments.count
        guard urls.count <= remaining else {
            error = String(localized: "You can attach up to 10 files per message.")
            return
        }
        activity = String(localized: "Uploading attachments…")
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
                    attachments.append(attachment)
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func download(_ attachment: CloudMessageAttachment) {
        guard activity == nil else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (attachment.filename as NSString).lastPathComponent
        guard panel.runModal() == .OK, let url = panel.url else { return }
        activity = String(localized: "Downloading \(attachment.filename)…")
        Task {
            defer { activity = nil }
            do {
                let data = try await context.api.downloadAttachment(id: attachment.id)
                try await Task.detached(priority: .userInitiated) { try data.write(to: url, options: .atomic) }.value
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
