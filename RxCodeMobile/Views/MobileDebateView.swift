import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

struct MobileDebateView: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.scenePhase) private var scenePhase
    let sessionID: String

    private enum Tab: Hashable { case debate, plan }

    @State private var snapshot: DebateSnapshot?
    @State private var messages: [DebateMessage] = []
    @State private var versions: [DebatePlanVersion] = []
    @State private var tab = Tab.debate
    /// Nil follows the live plan, then the approved or latest version.
    @State private var selectedVersionID: UUID?
    @AppStorage private var draft: String
    @AppStorage private var draftID: String
    @State private var comments: [PlanSelectionComment] = []
    @State private var commentTarget: MobilePlanCommentTarget?
    @State private var showingComments = false
    @State private var working: String?
    @State private var refreshID = UUID()
    @State private var readError: String?
    @State private var sendError: String?
    @State private var status: String?
    @State private var question: PendingQuestionPayload?
    @State private var scrollToBottom = false
    @State private var editingHost = false
    @State private var editingReviewer: DebateReviewer?
    @State private var participantModels: [AgentModelSection] = []
    @State private var showingImplement = false
    @State private var startedImplementation: SessionSummary?

    init(sessionID: String) {
        self.sessionID = sessionID
        let draftKey = "debate.messageDraft.\(sessionID.lowercased())"
        self._draft = AppStorage(wrappedValue: "", draftKey)
        self._draftID = AppStorage(wrappedValue: "", "\(draftKey).requestID")
    }

    private var draftBinding: Binding<String> {
        Binding(get: { draft }, set: {
            guard $0 != draft else { return }
            draftID = ""
            draft = $0
        })
    }

    private var canSync: Bool { state.isDesktopTaskSyncReady && scenePhase == .active }
    private var questions: [PendingQuestionPayload] { state.pendingQuestions(sessionID: sessionID) }
    private var canComment: Bool { snapshot?.approved == false }

    private var live: MobileDebateLiveTurn? {
        guard let snapshot, let speaker = snapshot.speaker else { return nil }
        return MobileDebateLiveTurn(
            speaker: speaker, model: snapshot.speakerModel,
            display: snapshot.liveDisplay ?? (snapshot.liveWritesPlan == true ? "" : snapshot.liveText ?? ""),
            tools: snapshot.liveTools ?? [], writesPlan: snapshot.liveWritesPlan == true)
    }

    private var planPage: MobileDebatePlanView.Page {
        if selectedVersionID == nil, let snapshot, snapshot.liveWritesPlan == true,
           let text = snapshot.liveText, !text.isEmpty {
            return .live(text)
        }
        let id = selectedVersionID ?? snapshot?.approvedVersionID ?? versions.last?.id
        guard let index = versions.firstIndex(where: { $0.id == id }) ?? versions.indices.last else { return .waiting }
        return .version(versions[index], number: index + 1)
    }

    var body: some View {
        Group {
            if let snapshot {
                content(snapshot)
            } else if readError == nil && canSync {
                ProgressView("Loading debate…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("Debate unavailable", systemImage: "person.3",
                                       description: Text(readError ?? "Connect to the paired Mac to view this debate."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Debate")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .sheet(isPresented: $editingHost) {
            DebateHostSheet(host: snapshot?.hostOverride, planner: snapshot?.planner, sections: participantModels) { host in
                MobileHaptics.buttonTap()
                do {
                    let request = DebateRequest.updateHost(sessionID: sessionID, host: host)
                    _ = try await state.autopilotSend(.debates, .debate, body: request, as: Bool.self)
                    refreshID = UUID()
                    status = String(localized: "Host updated")
                } catch {
                    MobileHaptics.connectionError()
                    throw error
                }
            }
            .mobileSheetPresentation([.medium, .large])
        }
        .sheet(item: $editingReviewer) { reviewer in
            DebateReviewerSheet(reviewer: reviewer, sections: participantModels, existing: false) { updated in
                guard let updated else { return }
                let request = DebateRequest.updateReviewer(sessionID: sessionID, reviewer: updated)
                _ = try await state.autopilotSend(.debates, .debate, body: request, as: Bool.self)
                refreshID = UUID()
                status = String(localized: "Reviewer updated")
            }
            .mobileSheetPresentation([.large])
        }
        .sheet(item: $question) { request in
            MobileQuestionSheet(request: request, remainingCount: max(0, questions.count - 1), onSubmit: { answers in
                Task { await state.answerQuestion(toolUseID: request.toolUseID, answers: answers) }
            }, onSkipAll: {
                Task { await state.skipQuestion(toolUseID: request.toolUseID) }
            })
        }
        .sheet(item: $commentTarget) { target in
            MobilePlanCommentSheet(target: target) { comment in
                withAnimation(.easeInOut(duration: 0.2)) { comments.append(comment) }
                status = String(localized: "Comment added to your next message")
            }
            .mobileSheetPresentation([.large])
        }
        .sheet(isPresented: $showingImplement, onDismiss: openStartedImplementation) {
            if let versionID = implementVersionID {
                MobileDebateImplementSheet(sessionID: sessionID, versions: versions, versionID: versionID,
                                           planner: snapshot?.planner) { startedImplementation = $0 }
                    .mobileSheetPresentation([.large])
            }
        }
        .sheet(isPresented: $showingComments) {
            MobileDebateCommentsSheet(comments: $comments)
                .mobileSheetPresentation([.medium, .large])
        }
        .onChange(of: questions) { _, pending in
            if let question, !pending.contains(where: { $0.id == question.id }) { self.question = nil }
        }
        .overlay {
            if let working {
                ProgressView(working)
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .mobileStatusToast($status)
        .mobileStatusToast($sendError)
        .task(id: canSync ? refreshID : nil) {
            guard canSync else { return }
            await refreshWhileVisible()
        }
    }

    // MARK: - Content

    private func content(_ snapshot: DebateSnapshot) -> some View {
        Group {
            switch tab {
            case .debate:
                MobileDebateTranscript(
                    goal: snapshot.goal, messages: messages, versions: versions, live: live,
                    error: snapshot.error,
                    shouldScrollToBottom: scrollToBottom
                ) { id in
                    selectedVersionID = id
                    withAnimation(.easeInOut(duration: 0.2)) { tab = .plan }
                }
            case .plan:
                MobileDebatePlanView(sessionID: sessionID, page: planPage, canComment: canComment) { block, markdown, number in
                    commentTarget = MobilePlanCommentTarget(block: block, markdown: markdown, versionNumber: number)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom, spacing: 0) { composer(snapshot) }
    }

    @ViewBuilder private func composer(_ snapshot: DebateSnapshot) -> some View {
        VStack(spacing: 4) {
            if !questions.isEmpty {
                questionBanner.padding(.horizontal, 12)
            }
            if snapshot.approved {
                implementationBar(snapshot)
            } else {
                if !comments.isEmpty {
                    commentsPill.padding(.horizontal, 12)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                MobileInputBar(
                    text: draftBinding,
                    isStreaming: snapshot.speaker != nil,
                    onSend: send,
                    onStop: { Task { await perform(.stop(sessionID: sessionID), status: String(localized: "Stopping…")) } },
                    onResume: snapshot.canResume == true
                        ? { Task { await perform(.resume(sessionID: sessionID), status: String(localized: "Resuming…")) } } : nil,
                    prompt: String(localized: "Message the debate…"),
                    canSendWithoutText: !comments.isEmpty,
                    clearsTextOnSend: false
                )
                .disabled(!canSync || working != nil)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: comments.count)
        .animation(.easeInOut(duration: 0.2), value: questions.count)
    }

    private var questionBanner: some View {
        Button {
            MobileHaptics.buttonTap()
            question = questions.first
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "questionmark.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(ClaudeTheme.accent)
                Text(questions.count == 1 ? "1 question pending" : "\(questions.count) questions pending")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                Spacer(minLength: 8)
                Text("Answer")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background(ClaudeTheme.accent, in: Capsule())
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(ClaudeTheme.accentSubtle))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(ClaudeTheme.accent.opacity(0.35), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("debate-question-banner")
    }

    private var commentsPill: some View {
        Button {
            MobileHaptics.buttonTap()
            showingComments = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "text.bubble.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ClaudeTheme.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text("^[\(comments.count) comment](inflect: true) queued")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if let last = comments.last {
                        Text(last.comment).font(.callout).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.regularMaterial))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.secondary.opacity(0.15), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("^[\(comments.count) queued comment](inflect: true). Tap to review.")
        .accessibilityIdentifier("debate-queued-comments")
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if snapshot != nil {
            ToolbarItem(placement: .principal) {
                Picker("View", selection: $tab.animation(.easeInOut(duration: 0.2))) {
                    Text("Debate").tag(Tab.debate)
                    Text("Plan").tag(Tab.plan)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityIdentifier("debate-tab-picker")
            }
        }
        if let reviewers = snapshot?.reviewers, snapshot?.canEditHost == true || !reviewers.isEmpty {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("Debate Participants", systemImage: "person.2") {
                    if snapshot?.canEditHost == true {
                        Button("Edit Host…", systemImage: "person.wave.2") {
                            Task { await loadParticipantModels { editingHost = true } }
                        }
                    }
                    ForEach(Array(reviewers.enumerated()), id: \.element.id) { index, reviewer in
                        Button("Reviewer \(index + 1) · \(reviewer.model.displayName)") {
                            Task {
                                await loadParticipantModels {
                                    var selection = reviewer
                                    if let match = participantModels.flatMap(\.models).first(where: { $0.key == reviewer.model.key }) {
                                        selection.model = match
                                    }
                                    editingReviewer = selection
                                }
                            }
                        }
                    }
                }
                .disabled(!canSync || working != nil)
            }
        }
        if tab == .plan, !versions.isEmpty {
            ToolbarItem(placement: .topBarTrailing) { versionsMenu }
        }
        if snapshot?.canImplement == true, !versions.isEmpty {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Implement", systemImage: "play.fill") {
                    MobileHaptics.buttonTap()
                    showingImplement = true
                }
                .disabled(!canSync || working != nil)
                .accessibilityIdentifier("debate-implement")
            }
        }
        if readError != nil {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Retry", systemImage: "arrow.clockwise") { refreshID = UUID() }
            }
        }
    }

    /// The version shown in the Plan tab, or the approved or latest version.
    private var implementVersionID: UUID? {
        if case let .version(version, _) = planPage { return version.id }
        return snapshot?.approvedVersionID ?? versions.last?.id
    }

    private func openStartedImplementation() {
        guard let summary = startedImplementation else { return }
        startedImplementation = nil
        state.pendingDeepLink = MobileDeepLink(sessionID: summary.id, projectID: summary.projectId)
    }

    @ViewBuilder private func implementationBar(_ snapshot: DebateSnapshot) -> some View {
        let threads = (snapshot.implementationThreadIDs ?? []).compactMap { id in
            state.sessions.first { $0.id == id }
        }
        Group {
            if threads.count == 1, let thread = threads.first {
                Button {
                    open(thread)
                } label: {
                    implementationLabel("Open Implementation", indicator: "chevron.forward")
                }
                .buttonStyle(MobileCardButtonStyle())
                .accessibilityIdentifier("debate-open-implementation")
            } else if !threads.isEmpty {
                Menu {
                    ForEach(threads) { thread in
                        Button(thread.title) { open(thread) }
                    }
                } label: {
                    implementationLabel("Implementations", indicator: "chevron.up.chevron.down")
                        .mobileCardSurface()
                }
                .accessibilityIdentifier("debate-open-implementation")
            } else {
                implementationLabel("Plan approved")
                    .mobileCardSurface()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func implementationLabel(_ title: LocalizedStringKey, indicator: String? = nil) -> some View {
        HStack(spacing: 12) {
            MobileCardIconTile(systemImage: "checkmark", tint: ClaudeTheme.statusSuccess)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                if indicator != nil {
                    Text("Plan approved")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let indicator {
                Image(systemName: indicator)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func open(_ thread: SessionSummary) {
        MobileHaptics.buttonTap()
        state.pendingDeepLink = MobileDeepLink(sessionID: thread.id, projectID: thread.projectId)
    }

    private var versionsMenu: some View {
        Menu {
            Picker("Version", selection: $selectedVersionID) {
                Text(snapshot?.liveWritesPlan == true ? "Follow Live Plan" : "Latest").tag(nil as UUID?)
                ForEach(Array(versions.enumerated().reversed()), id: \.element.id) { index, version in
                    Text("v\(index + 1) · \(version.title)").tag(Optional(version.id))
                }
            }
        } label: {
            Label("Versions", systemImage: "clock.arrow.circlepath")
        }
        .accessibilityIdentifier("debate-plan-versions")
    }

    // MARK: - Sync

    private func refreshWhileVisible() async {
        do {
            while !Task.isCancelled {
                let request = DebateRequest.read(sessionID: sessionID, knownRevision: snapshot?.revision)
                let update = try await state.autopilotSend(.debates, .debate, body: request, as: DebateSnapshot.self)
                try Task.checkCancellation()
                let isFirst = snapshot == nil
                if let history = update.messages { messages = history }
                if let plans = update.versions { versions = plans }
                snapshot = update
                readError = nil
                if isFirst { requestScrollToBottom() }
                if update.approved { return }
                try await Task.sleep(for: .seconds(update.speaker == nil ? 8 : 2))
            }
        } catch {
            if !Task.isCancelled {
                readError = error.localizedDescription
                if snapshot != nil { sendError = error.localizedDescription }
            }
        }
    }

    private func requestScrollToBottom() {
        scrollToBottom = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            scrollToBottom = false
        }
    }

    private func send(_ text: String) {
        guard canSync, working == nil else { return }
        // Reuse the request ID if the Mac saved the message before the reply was lost.
        let id = UUID(uuidString: draftID) ?? UUID()
        draftID = id.uuidString
        let submittedDraft = draft
        let message = PlanSelectionComment.message(comments, draft: text)
        let sent = comments
        working = String(localized: "Sending…")
        Task {
            defer { working = nil }
            do {
                _ = try await state.autopilotSend(.debates, .debate,
                                                  body: DebateRequest.message(sessionID: sessionID, id: id, text: message),
                                                  as: UUID.self)
                if draftID == id.uuidString, draft == submittedDraft {
                    draft = ""
                    draftID = ""
                }
                comments.removeAll { sent.contains($0) }
                withAnimation(.easeInOut(duration: 0.2)) { tab = .debate }
                requestScrollToBottom()
                refreshID = UUID()
            } catch {
                MobileHaptics.connectionError()
                sendError = error.localizedDescription
            }
        }
    }

    private func loadParticipantModels(then present: () -> Void) async {
        guard canSync, working == nil else { return }
        MobileHaptics.buttonTap()
        working = String(localized: "Loading models…")
        defer { working = nil }
        do {
            participantModels = try await state.autopilotSend(.debates, .debate, body: DebateRequest.models, as: [AgentModelSection].self)
            present()
        } catch {
            MobileHaptics.connectionError()
            sendError = error.localizedDescription
        }
    }

    private func perform(_ request: DebateRequest, status label: String) async {
        guard canSync, working == nil else { return }
        working = label
        defer { working = nil }
        MobileHaptics.buttonTap()
        do {
            _ = try await state.autopilotSend(.debates, .debate, body: request, as: Bool.self)
            refreshID = UUID()
        } catch {
            MobileHaptics.connectionError()
            sendError = error.localizedDescription
        }
    }
}
