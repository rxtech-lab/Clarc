import Combine
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

/// The Agent tab: Flowcy's cloud assistant or one of the paired Mac's agents,
/// picked from the dropdown in the navigation bar.
struct MobileAssistantView: View {
    static let selectionKey = "flowcy.assistant.selection"

    @EnvironmentObject private var state: MobileAppState
    /// The selected agent's id, or empty for Flowcy.
    @AppStorage(Self.selectionKey) private var selection = ""
    var onPair: () -> Void
    @State private var editing: MobileAgentEditorDraft?
    @State private var deleting: AgentHubAgent?
    @State private var status: String?
    @State private var error: String?

    private var selectedAgent: AgentHubAgent? {
        guard state.isPaired, let id = UUID(uuidString: selection) else { return nil }
        return state.agentHub.agent(id: id)
    }

    var body: some View {
        let selectedAgent = selectedAgent
        Group {
            if let agent = selectedAgent {
                MobileAgentConversationView(
                    agent: agent,
                    onEdit: { editing = MobileAgentEditorDraft(profile: agent.profile, isNew: false) },
                    onDelete: { deleting = agent }
                )
                .id(agent.id)
                .id(state.pairedDesktopPubkey)
            } else {
                FlowcyAgentView()
                    .toolbar { FlowcyRemoteToolbar() }
            }
        }
        .toolbar {
            ToolbarItem(placement: selectedAgent == nil ? .principal : .topBarLeading) {
                MobileAssistantPicker(
                    selectedID: selectedAgent?.id,
                    agents: state.isPaired ? state.agentHub.agents : [],
                    isPaired: state.isPaired,
                    desktopName: state.pairedDesktopName,
                    desktopKey: state.pairedDesktopPubkey,
                    onSelect: { selection = $0 },
                    onNewAgent: newAgent,
                    onPair: onPair
                )
            }
            .sharedBackgroundVisibility(selectedAgent == nil ? .automatic : .hidden)
        }
        .onChange(of: selection) { _, _ in MobileHaptics.buttonTap() }
        .task(id: state.pairedDesktopPubkey) {
            if state.isPaired { try? await state.sendAgentPayload(.agentRequest(.init(operation: .refresh))) }
        }
        .sheet(item: $editing) { draft in
            MobileAgentEditorSheet(draft: draft) { saved in
                if draft.isNew { selection = saved.uuidString }
            }
            .environmentObject(state)
            .mobileSheetPresentation([.large])
        }
        .confirmationDialog(
            "Delete agent and its schedules, memory, and jobs?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible,
            presenting: deleting
        ) { agent in
            Button("Delete \(agent.profile.displayName)", role: .destructive) { delete(agent) }
        } message: { _ in
            Text("Its conversations stay in history and search on your Mac.")
        }
        .alert("Could Not Delete Agent", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
        .overlay {
            if let status {
                ProgressView(status)
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    private func newAgent() {
        let count = state.agentHub.agents.count
        let profile = AgentProfile(name: "", colorHex: AgentProfile.palette[count % AgentProfile.palette.count])
        editing = MobileAgentEditorDraft(profile: profile, isNew: true)
    }

    private func delete(_ agent: AgentHubAgent) {
        deleting = nil
        status = String(localized: "Deleting \(agent.profile.displayName)…")
        Task {
            do {
                _ = try await state.performAgentRequest(.init(operation: .deleteAgent, agentID: agent.id))
                if selection == agent.id.uuidString { selection = "" }
                MobileHaptics.connected()
            } catch {
                self.error = error.localizedDescription
                MobileHaptics.connectionError()
            }
            status = nil
        }
    }
}

/// The navigation-bar dropdown that switches between Flowcy and the Mac's agents.
private struct MobileAssistantPicker: View {
    let selectedID: UUID?
    let agents: [AgentHubAgent]
    let isPaired: Bool
    let desktopName: String
    let desktopKey: String
    let onSelect: (String) -> Void
    let onNewAgent: () -> Void
    let onPair: () -> Void
    @State private var showingOptions = false

    var body: some View {
        let selectedAgent = agents.first { $0.id == selectedID }
        let name = selectedAgent?.profile.displayName ?? String(localized: "Flowcy")
        Button {
            MobileHaptics.buttonTap()
            showingOptions = true
        } label: {
            HStack(spacing: 6) {
                if let agent = selectedAgent {
                    MobileAgentAvatar(profile: agent.profile, picture: MobileAgentPictures.image(agent, host: desktopKey), size: 40)
                        .clipShape(Circle())
                } else {
                    Image(systemName: "sparkles").foregroundStyle(.tint)
                }
                Text(name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Choose assistant")
        .accessibilityValue(name)
        .accessibilityIdentifier("assistant-picker")
        .popover(isPresented: $showingOptions, arrowEdge: .top) {
            // The popover owns its scroll view while the conversation updates.
            ViewThatFits(in: .vertical) {
                options
                ScrollView { options }
            }
            .frame(idealWidth: 280, maxHeight: 480)
            .presentationCompactAdaptation(.popover)
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 0) {
            assistantRow(id: nil, name: String(localized: "Flowcy")) {
                Image(systemName: "sparkles").foregroundStyle(.tint)
            }
            if !agents.isEmpty {
                Divider()
                Text(desktopName.isEmpty ? String(localized: "Agents") : desktopName)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    .accessibilityAddTraits(.isHeader)
                ForEach(agents) { agent in
                    assistantRow(id: agent.id, name: agent.profile.displayName) {
                        MobileAgentAvatar(profile: agent.profile, picture: MobileAgentPictures.image(agent, host: desktopKey))
                    }
                }
            }
            Divider()
            Button {
                showingOptions = false
                MobileHaptics.buttonTap()
                if isPaired { onNewAgent() } else { onPair() }
            } label: {
                Label(isPaired ? "New Agent…" : "Connect a Mac to Use Agents",
                      systemImage: isPaired ? "plus" : "laptopcomputer")
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(8)
    }

    private func assistantRow<Icon: View>(id: UUID?, name: String, @ViewBuilder icon: () -> Icon) -> some View {
        Button {
            showingOptions = false
            onSelect(id?.uuidString ?? "")
        } label: {
            HStack(spacing: 8) {
                icon().frame(width: 28)
                Text(name)
                Spacer(minLength: 8)
                if selectedID == id {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selectedID == id ? .isSelected : [])
    }
}

@MainActor
enum MobileAgentPictures {
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 100
        return cache
    }()

    static func image(_ agent: AgentHubAgent, host: String) -> UIImage? {
        image(agent.avatarPNG, agentID: agent.id, host: host)
    }

    static func image(_ png: Data?, agentID: UUID, host: String) -> UIImage? {
        guard let data = png, data.count <= AgentHubAgent.maximumAvatarBytes else { return nil }
        let digest = Data(SHA256.hash(data: data)).base64EncodedString()
        let key = "\(host)/\(agentID)/\(digest)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, (1...256).contains(width),
              let height = props[kCGImagePropertyPixelHeight] as? Int, (1...256).contains(height),
              let frame = CGImageSourceCreateImageAtIndex(source, 0, nil),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        let image = UIImage(cgImage: frame, scale: CGFloat(max(width, height)) / 28, orientation: .up)
        cache.setObject(image, forKey: key)
        return image
    }
}

struct MobileAgentAvatar: View {
    let symbol: String
    let colorHex: String
    let picture: UIImage?
    let size: CGFloat

    var body: some View {
        Group {
            if let picture { Image(uiImage: picture).resizable().scaledToFit() }
            else { Image(systemName: symbol) }
        }
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(Color(hex: colorHex))
            .frame(width: size, height: size)
            .background(Color(hex: colorHex).opacity(0.16), in: Circle())
            .accessibilityHidden(true)
    }
}

extension MobileAgentAvatar {
    init(profile: AgentProfile, picture: UIImage? = nil, size: CGFloat = 28) {
        self.init(symbol: profile.symbol, colorHex: profile.colorHex, picture: picture, size: size)
    }
}

// MARK: - Conversation

private enum MobileAgentPage: Hashable, Identifiable {
    case subagents, activity, memory, schedules, messages
    var id: Self { self }
}

/// One agent's ongoing conversation. Like the Mac's Agents tab it never ends:
/// every message continues the same thread, which the Mac shares too.
private struct MobileAgentConversationView: View {
    @EnvironmentObject private var state: MobileAppState
    let agent: AgentHubAgent
    let onEdit: () -> Void
    let onDelete: () -> Void
    /// The thread the first message started, until the Mac's hub update links it.
    @State private var startedSessionID: String?
    @State private var page: MobileAgentPage?
    @State private var confirmsClear = false
    @State private var showingEvents = false

    private var sessionID: String? { agent.primarySessionId ?? startedSessionID }

    var body: some View {
        Group {
            if let sessionID {
                MobileChatView(sessionID: sessionID, showsThreadToolbar: false, attachmentAgent: agent)
                    .id(sessionID)
            } else {
                MobileAgentFirstMessageView(agent: agent) { startedSessionID = $0 }
            }
        }
        .toolbar {
            if let desktop = state.activePairedDesktop, desktop.voiceCalls?.supports(.phone) == true,
               let sessionID, let session = state.sessionSummary(sessionID: sessionID),
               !session.isArchived, let provider = session.voiceProvider {
                ToolbarItem(placement: .topBarTrailing) {
                    MobileVoiceCallButton(target: .init(
                        conversation: .thread(projectID: session.projectId, sessionID: session.id,
                                              provider: provider, workspaceID: session.voiceWorkspaceID),
                        title: session.title, agentProfileID: agent.id
                    ), name: agent.profile.displayName, desktop: desktop)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Edit Agent…", systemImage: "slider.horizontal.3") {
                        MobileHaptics.buttonTap()
                        onEdit()
                    }
                    Button("View Mac Screen", systemImage: "display") {
                        MobileHaptics.buttonTap()
                        state.showingAgentScreen = true
                    }
                    .disabled(!state.agentHub.remoteAccess.allowsViewing)
                    Divider()
                    pageButton(.subagents, title: "Subagents", systemImage: "person.2")
                    pageButton(.activity, title: "Activity", systemImage: "waveform.path.ecg")
                    pageButton(.memory, title: "Memory", systemImage: "brain")
                    pageButton(.schedules, title: "Schedules", systemImage: "calendar.badge.clock")
                    if state.agentHub.hooks != nil {
                        Button("Events…", systemImage: "bell") {
                            MobileHaptics.buttonTap()
                            showingEvents = true
                        }
                        .accessibilityIdentifier("agent-events")
                    }
                    if !agent.profile.phoneMessages.isEmpty {
                        pageButton(.messages, title: "Messages from Agent", systemImage: "bell.badge")
                    }
                    Divider()
                    Button("Clear All Messages…", systemImage: "trash", role: .destructive) {
                        MobileHaptics.buttonTap()
                        confirmsClear = true
                    }
                    Button("Delete Agent…", systemImage: "trash", role: .destructive) {
                        MobileHaptics.buttonTap()
                        onDelete()
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("Agent actions")
                .accessibilityIdentifier("agent-actions-menu")
            }
        }
        .confirmClearingAgentMessages(isPresented: $confirmsClear, agentName: agent.profile.displayName) {
            var request = AgentRequestPayload(operation: .clearMessages, agentID: agent.id)
            request.previousMessageClearID = agent.profile.lastMessageClearID
            _ = try await state.performAgentRequest(request)
            state.agentOutbox.removeAll(for: agent.id)
            startedSessionID = nil
        }
        .onChange(of: agent.profile.lastMessageClearID) { startedSessionID = nil }
        .onChange(of: state.agentOutbox.conversations[agent.id]) { _, session in
            if let session { startedSessionID = session }
        }
        .navigationDestination(item: $page) { page in
            switch page {
            case .subagents: MobileAgentJobsView(agentID: agent.id, assignments: true)
            case .activity: MobileAgentJobsView(agentID: agent.id)
            case .memory: MobileAgentMemoryView(agentID: agent.id)
            case .schedules: MobileAgentSchedulesView(agentID: agent.id)
            case .messages: MobileAgentMessagesView(agentID: agent.id)
            }
        }
        .sheet(isPresented: $showingEvents) {
            MobileAgentEventsSheet(agentID: agent.id)
                .environmentObject(state)
                .mobileSheetPresentation([.large])
        }
        .onChange(of: agent.primarySessionId) { _, id in
            if id != nil { startedSessionID = nil }
        }
    }

    private func pageButton(_ target: MobileAgentPage, title: LocalizedStringKey, systemImage: String) -> some View {
        Button(title, systemImage: systemImage) {
            MobileHaptics.buttonTap()
            page = target
        }
    }
}

/// Shown until the agent's conversation exists; the first message starts it.
private struct MobileAgentFirstMessageView: View {
    @EnvironmentObject private var state: MobileAppState
    let agent: AgentHubAgent
    let onStarted: (String) -> Void
    @State private var attachment = MobileAgentAttachmentDraft()
    @State private var text = ""
    @State private var sending = false
    @FocusState private var focused: Bool

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            let pendingTexts = state.agentOutbox.messages(for: agent.id)
            if pendingTexts.isEmpty {
                introduction
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        introduction
                            .padding(.vertical, 32)
                        ForEach(pendingTexts) { MobileAgentOutboxRow(outbox: state.agentOutbox, messageID: $0.id) }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                }
                .defaultScrollAnchor(.bottom)
            }
            if attachment.pending != nil {
                MobileAgentPendingSendRow(state: state, draft: attachment, onDelivered: onStarted)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { focused = false }
        .safeAreaBar(edge: .bottom) { composer }
        .mobileAttachmentFeedback(attachment)
    }

    private var introduction: some View {
        VStack(spacing: 14) {
            MobileAgentAvatar(profile: agent.profile, picture: MobileAgentPictures.image(agent, host: state.pairedDesktopPubkey), size: 72)
            Text(agent.profile.displayName).font(.title2.bold())
            Text(agent.profile.roleSummary.isEmpty
                 ? String(localized: "Say hello to start the conversation. It carries on between your Mac and this phone.")
                 : agent.profile.roleSummary)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            if !agent.modelLabel.isEmpty {
                Label(agent.modelLabel, systemImage: "cpu")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            MobileAgentAttachmentMenu(draft: attachment)
                .disabled(sending)
            MobileAttachmentComposerContent(draft: attachment) {
                HStack(alignment: .bottom, spacing: 8) {
                    TextField(attachment.hasAttachments ? String(localized: "Add a caption or send") : String(localized: "Message \(agent.profile.displayName)…"), text: $text, axis: .vertical)
                        .lineLimit(1...6)
                        .textFieldStyle(.plain)
                        .padding(.vertical, 7)
                        .focused($focused)
                        .accessibilityIdentifier("agent-first-message-composer")
                    if !trimmed.isEmpty || attachment.hasAttachments {
                        MobileComposerButton("Send", systemImage: "arrow.up", style: .accent) { send() }
                            .disabled(sending || attachment.isPreparing)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
            }
            .animation(.snappy(duration: 0.2), value: trimmed.isEmpty)
            .padding(.leading, 6)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .frame(minHeight: 48)
            .glassEffect(.regular, in: .rect(cornerRadius: 24))
        }
        .frame(maxWidth: 820)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func send() {
        let message = trimmed
        guard !sending, !attachment.isPreparing, !message.isEmpty || !attachment.files.isEmpty else { return }
        MobileHaptics.buttonTap()
        focused = false
        text = ""
        guard !attachment.files.isEmpty else {
            withAnimation(.spring(duration: 0.3, bounce: 0.1)) { state.agentOutbox.send(message, to: agent.id) }
            return
        }
        sending = true
        Task {
            // A failure stays on the pending bubble, which offers a retry.
            if let session = try? await attachment.send(caption: message, to: agent, in: state) { onStarted(session) }
            sending = false
        }
    }
}

// MARK: - Agent pages

private struct MobileAgentJobsView: View {
    @EnvironmentObject private var state: MobileAppState
    let agentID: UUID
    var assignments = false
    @State private var retrying: AgentJob?
    @State private var cancelling: AgentJob?
    @State private var working = false
    @State private var actionError: String?

    var body: some View {
        let jobs = state.agentHub.jobs(for: agentID).filter { $0.isAssignment == assignments }
        List(jobs) { job in
            NavigationLink {
                if let key = job.sessionKey {
                    MobileChatView(sessionID: key)
                } else {
                    ScrollView {
                        MarkdownContentView(text: job.errorMessage ?? job.resultSummary ?? job.prompt).padding()
                    }
                    .navigationTitle(job.title)
                }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Label(job.title, systemImage: job.kind.systemImage)
                    if let presentation = job.presentation {
                        Text([presentation.ownerName, presentation.projectName].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                        Text(job.status.isActive ? presentation.phase.displayName : job.status.displayName)
                            .font(.caption)
                        if let detail = presentation.statusLine(title: job.title) {
                            Text(detail).font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Text(job.status.displayName).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .contextMenu {
                if assignments && job.status.isActive {
                    if job.presentation?.phase == .deliveryUnconfirmed {
                        Button("Send Again…") { retrying = job }
                    }
                    Button("Cancel Assignment…", role: .destructive) { cancelling = job }
                }
            }
        }
        .overlay {
            if jobs.isEmpty {
                ContentUnavailableView(assignments ? "No Subagents Yet" : "No Activity Yet", systemImage: assignments ? "person.2" : "tray")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(assignments ? "Subagents" : "Activity")
        .overlay { if working { ProgressView().padding().background(.regularMaterial, in: Capsule()) } }
        .confirmationDialog("Send this assignment again?", isPresented: presented($retrying), presenting: retrying) { job in
            Button("Send Again") { perform(.retryJobDelivery, job: job) }
        } message: { _ in Text("The helper may already have acted. Check its thread before retrying.") }
        .confirmationDialog("Cancel this assignment?", isPresented: presented($cancelling), presenting: cancelling) { job in
            Button("Cancel Assignment", role: .destructive) { perform(.cancelJob, job: job) }
        }
        .alert("Could Not Update Assignment", isPresented: presented($actionError)) {
            Button("OK", role: .cancel) {}
        } message: { Text(actionError ?? "") }
    }

    private func presented<T>(_ item: Binding<T?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }

    private func perform(_ operation: AgentRequestPayload.Operation, job: AgentJob) {
        guard !working else { return }
        working = true
        MobileHaptics.buttonTap()
        Task {
            defer { working = false }
            do {
                _ = try await state.performAgentRequest(.init(operation: operation, agentID: agentID, jobID: job.id))
                MobileHaptics.connected()
            } catch {
                actionError = error.localizedDescription
                MobileHaptics.connectionError()
            }
        }
    }
}

private struct MobileAgentMemoryView: View {
    @EnvironmentObject private var state: MobileAppState
    let agentID: UUID

    var body: some View {
        let notes = state.agentHub.memory(for: agentID)
        List(notes) { MarkdownContentView(text: $0.content, style: .rxCodeCompact) }
            .overlay {
                if notes.isEmpty {
                    ContentUnavailableView("No Memory Yet", systemImage: "brain")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("Memory")
    }
}

private struct MobileAgentSchedulesView: View {
    @EnvironmentObject private var state: MobileAppState
    let agentID: UUID

    var body: some View {
        let tasks = state.agentHub.schedules(for: agentID)
        List(tasks) { task in
            LabeledContent(task.name, value: task.dueAt?.formatted() ?? task.cronExpression)
        }
        .overlay {
            if tasks.isEmpty {
                ContentUnavailableView("No Schedules", systemImage: "calendar")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Schedules")
    }
}

private struct MobileAgentMessagesView: View {
    @EnvironmentObject private var state: MobileAppState
    let agentID: UUID

    var body: some View {
        let notices = state.agentHub.agent(id: agentID)?.profile.phoneMessages ?? []
        List(notices) { notice in
            VStack(alignment: .leading, spacing: 4) {
                MarkdownContentView(text: notice.body, style: .rxCodeCompact)
                Text(notice.sentAt, format: .dateTime).font(.caption).foregroundStyle(.secondary)
                if let session = notice.sessionID {
                    NavigationLink("Open Conversation") { MobileChatView(sessionID: session) }
                }
            }
        }
        .overlay {
            if notices.isEmpty {
                ContentUnavailableView("No Messages", systemImage: "bell")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Messages from Agent")
    }
}

// MARK: - Requests

enum MobileAgentRequestError: LocalizedError {
    case timedOut
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .timedOut: String(localized: "The Mac has not confirmed the change. Check RxCode on your Mac before retrying.")
        case .failed(let message): message.isEmpty ? String(localized: "The Mac could not complete the request.") : message
        }
    }
}

extension MobileAppState {
    func sendAgentPayload(_ payload: RxCodeSync.Payload) async throws {
        guard isPaired else { throw URLError(.notConnectedToInternet) }
        try await client.send(payload, toHex: pairedDesktopPubkey)
    }

    /// Sends `request` and waits for the Mac's matching result.
    func performAgentRequest(_ request: AgentRequestPayload, timeout: Duration = .seconds(30)) async throws -> AgentResultPayload {
        let id = request.clientRequestID
        let result = try await withThrowingTaskGroup(of: AgentResultPayload?.self) { group in
            group.addTask { @MainActor in
                // `@Published` replays its current value, so a result that lands
                // before this loop subscribes is still seen.
                for await result in self.$latestAgentResult.values where result?.clientRequestID == id {
                    return result
                }
                return nil
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw MobileAgentRequestError.timedOut
            }
            defer { group.cancelAll() }
            try await sendAgentPayload(.agentRequest(request))
            guard let first = try await group.next(), let result = first else { throw MobileAgentRequestError.timedOut }
            return result
        }
        guard result.ok else { throw MobileAgentRequestError.failed(result.error ?? "") }
        return result
    }
}
