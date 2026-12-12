import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct CodingPlanWorkspace: View {
    @Environment(AppState.self) var appState
    @Environment(WindowState.self) private var window
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    let room: CodingPlanRoom
    let returnToChat: (() -> Void)?
    @State var compactPane = 1
    @State var selectedVersionID: UUID?
    @State private var newestArrival: UUID?
    @State private var revision: CodingPlan.Version?
    @State var storyboard: StoryboardTarget?
    @State private var implementing: CodingPlan.Version?
    @State private var showingReviewers = false
    @State private var newReviewer: CodingPlan.Reviewer?
    @State private var debateError: String?
    @AppStorage private var messageDraft: String
    @State private var debateAtBottom = true
    @State private var debateScrollToBottom = true
    @State private var debateFraction: CGFloat = 0.5
    @State private var radio = CodingPlanRadioPlayer()
    @State private var showingQueuedComments = false
    @State private var status: String?
    @GestureState private var dividerTranslation: CGFloat = 0

    init(room: CodingPlanRoom, returnToChat: (() -> Void)?) {
        self.room = room
        self.returnToChat = returnToChat
        self._messageDraft = AppStorage(wrappedValue: "", "debate.messageDraft.\(room.plan.id.uuidString.lowercased())")
    }

    struct StoryboardTarget: Identifiable {
        let versionID: UUID
        var sceneID: UUID?
        var refining = false
        var id: UUID { versionID }
    }

    var plan: CodingPlan { room.plan }
    private var cwd: String {
        appState.threadStore.fetch(id: window.currentSessionId ?? "")?.worktreePath ?? window.selectedProject?.path ?? ""
    }
    var version: CodingPlan.Version? {
        if let id = selectedVersionID ?? plan.approvedVersionID { return plan.versions.first { $0.id == id } }
        return plan.versions.last
    }
    var followsLive: Bool { selectedVersionID == nil && room.runID != nil }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                if geometry.size.width >= 510 {
                    splitWorkspace(width: geometry.size.width)
                } else {
                    VStack(spacing: 0) {
                        Picker("Planning workspace", selection: $compactPane) {
                            Text("Debate").tag(0)
                            Text("Plan").tag(1)
                        }
                        .pickerStyle(.segmented).labelsHidden().padding(8)
                        if compactPane == 0 {
                            debatePane()
                        } else {
                            documentPane(documentPage)
                                .safeAreaInset(edge: .bottom, spacing: 0) { composerBar }
                        }
                    }
                }
            }
            Divider()
            actionBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ClaudeTheme.background)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("coding-plan-workspace")
        .overlay {
            if room.isHandingOff { PlanningProgress(label: "Starting implementation…") }
            else if room.generatingImage {
                PlanningProgress(label: "Generating plan image…").allowsHitTesting(false)
            }
        }
        .onChange(of: plan.lastError, initial: true) { _, error in debateError = error }
        .planningError($debateError)
        .sheet(isPresented: $showingReviewers) {
            CodingPlanReviewersSheet(room: room, updateHost: { host in
                try appState.updateCodingPlanHost(host, in: room, cwd: cwd)
            }, addReviewer: addReviewer) { reviewer in
                try appState.updateCodingPlanReviewer(reviewer, in: room, cwd: cwd)
            }
        }
        .sheet(isPresented: $showingQueuedComments) {
            CodingPlanQueuedCommentsSheet(room: room)
        }
        .sheet(item: $newReviewer) { reviewer in
            CodingPlanReviewerSheet(reviewer: reviewer, title: "Add Reviewer", save: addReviewer)
        }
        .sheet(item: $revision) { version in
            CodingPlanRevisionSheet(version: version) { text, askHost, comment in
                try appState.reviseCodingPlan(room, base: version.id, text: text, askHost: askHost, comment: comment, cwd: cwd)
                selectedVersionID = nil
            }
        }
        .sheet(item: $storyboard) { target in
            PlanStoryboardSheet(room: room, versionID: target.versionID, cwd: cwd, sourcePlan: returnToChat == nil,
                                initialRefinement: target.refining ? target.sceneID : nil,
                                selection: target.refining ? nil : target.sceneID)
        }
        .onChange(of: plan.versions.last?.id) { _, id in newestArrival = id }
        .onChange(of: room.dispatch?.id) {
            if let update = room.dispatch { radio.receive(update.text) }
        }
        .onChange(of: plan.id) { radio.stop() }
        .onDisappear { radio.stop() }
        .task(id: plan.id) { if returnToChat == nil { appState.loadDesigns(room) } }
    }

    private func splitWorkspace(width: CGFloat) -> some View {
        let page = documentPage
        let dividerWidth: CGFloat = 7
        let maximum = width - dividerWidth - 260
        let start = min(max(width * debateFraction, 180), maximum)
        func debateWidth(_ translation: CGFloat) -> CGFloat {
            min(max(start + translation, 180), maximum)
        }
        return HStack(spacing: 0) {
            debatePane(visibleExplanations: Set(page.explanations.map(\.id))).frame(width: debateWidth(dividerTranslation))
            Color.clear
                .frame(width: dividerWidth)
                .overlay { Divider() }
                .contentShape(Rectangle())
                .pointerStyle(.columnResize)
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .updating($dividerTranslation) { value, translation, transaction in
                        translation = value.translation.width
                        transaction.animation = nil
                    }
                    .onEnded { debateFraction = debateWidth($0.translation.width) / width })
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Debate room width")
                .accessibilityValue("\(Int(100 * start / width)) percent")
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: debateFraction = debateWidth(24) / width
                    case .decrement: debateFraction = debateWidth(-24) / width
                    @unknown default: break
                    }
                }
            documentPane(page).frame(minWidth: 0, maxWidth: .infinity)
        }
        .frame(width: width)
    }

    private func debatePane(visibleExplanations: Set<String> = []) -> some View {
        let turnStart = room.runID == nil ? plan.contributions.endIndex : room.turnStartIndex
        let activeSpeaker = room.runID.flatMap { run in plan.nextStep.map { _ in "debate-live-\(run)-\(turnStart)" } }
        let goal = ChatTranscriptListItem.accessory(.init(id: "debate-goal", kind: .custom))
        let contributions = plan.contributions.map {
            ChatTranscriptListItem.accessory(.init(id: $0.id.uuidString, kind: .custom))
        }
        let live = activeSpeaker.map { ChatTranscriptListItem.accessory(.init(id: $0, kind: .custom)) }
        var items = [goal] + contributions
        if let live { items.insert(live, at: min(turnStart, contributions.count) + 1) }
        let records = Dictionary(plan.contributions.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { first, _ in first })
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Label("Debate Room", systemImage: "bubble.left.and.bubble.right").font(.headline).lineLimit(1)
                    .layoutPriority(1)
                debateHeaderControls
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).frame(height: 46)
            Divider()
            ChatTranscriptList(
                items: items,
                shouldScrollToBottom: debateScrollToBottom && activeSpeaker == nil,
                scrollToItemID: live?.id,
                isAtBottom: $debateAtBottom,
                rowPadding: EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12),
                accessibilityIdentifier: "coding-plan-messages"
            ) { accessory in
                if accessory.id == "debate-goal" {
                    contribution(role: "You", model: nil) { CodingPlanUserMessage(text: plan.goal) }
                } else if accessory.id == activeSpeaker, let step = plan.nextStep {
                    liveContribution(step, visibleExplanations: visibleExplanations)
                } else if let message = records[accessory.id] {
                    recordedContribution(message, visibleExplanations: visibleExplanations)
                }
            }
            .environment(\.isAgentConversation, false)
            .task(id: plan.contributions.last?.id) {
                debateScrollToBottom = false
                guard let last = plan.contributions.last, last.isUserMessage || plan.nextStep == nil else { return }
                try? await Task.sleep(for: .milliseconds(40))
                if !Task.isCancelled { debateScrollToBottom = true }
            }
            composerBar
        }
        .background(ClaudeTheme.surfaceSecondary.opacity(0.55))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("coding-plan-debate")
    }

    private var debateHeaderControls: some View {
        ViewThatFits(in: .horizontal) {
            debateHeaderButtons.fixedSize()
            debateHeaderButtons.labelStyle(.iconOnly)
        }
        .controlSize(.small)
        .disabled(room.isHandingOff || room.designRunID != nil)
    }

    private var debateHeaderButtons: some View {
        HStack(spacing: 6) {
            CodingPlanRadioControl(room: room, player: radio).id(plan.id)
            reviewerButtons
        }
    }

    private var composerBar: some View {
        VStack(alignment: .leading, spacing: 0) {
            PermissionQueueBanner(horizontalInset: 0)
                .lineLimit(1)
                .accessibilityIdentifier("coding-plan-pending-question")
            if plan.approvedVersionID == nil {
                messageComposer
                    .padding(.bottom, 12)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: room.queuedComments.count)
            }
        }
        .frame(maxWidth: 640)
        .padding(.horizontal, 12)
    }

    private var reviewerButtons: some View {
        HStack(spacing: 6) {
            Button("Participants", systemImage: "person.2") { showingReviewers = true }
                .accessibilityIdentifier("coding-plan-reviewers")
                .help("View the debate host and reviewers")
            if room.canEditParticipants {
                Button("Add Reviewer…", systemImage: "person.badge.plus") {
                    newReviewer = .init(model: plan.configuration.planner, prompt: "")
                }
                .accessibilityIdentifier("coding-plan-composer-add-reviewer")
                .help("Add a reviewer to this plan")
            }
        }
    }

    private func addReviewer(_ reviewer: CodingPlan.Reviewer) throws {
        try appState.addCodingPlanReviewer(reviewer, to: room, cwd: cwd)
    }

    private var canSend: Bool {
        !room.queuedComments.isEmpty || !messageDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var queuedCommentsButton: some View {
        Button { showingQueuedComments = true } label: {
            HStack(spacing: 6) {
                Image(systemName: "text.bubble.fill").accessibilityHidden(true)
                Text("^[\(room.queuedComments.count) comment](inflect: true) queued").monospacedDigit()
                Image(systemName: "chevron.up").imageScale(.small).accessibilityHidden(true)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(ClaudeTheme.accentText)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(ClaudeTheme.accent.opacity(0.12), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Review comments that will be sent with your message")
        .accessibilityIdentifier("coding-plan-queued-comments")
    }

    private var messageComposer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !room.queuedComments.isEmpty {
                queuedCommentsButton.transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            messageInputRow
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .rect(cornerRadius: ClaudeTheme.cornerRadiusPill))
        .disabled(room.isHandingOff)
    }

    private var messageInputRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            MarkdownDescriptionEditor(
                text: $messageDraft,
                placeholder: String(localized: "Message the debate…"),
                isDisabled: room.isHandingOff,
                identifierPrefix: "coding-plan-message",
                editorIdentifier: "coding-plan-message",
                layout: .composer(onSubmit: sendMessage)
            )
            Button(action: sendMessage) {
                Image(systemName: "arrow.up.circle.fill").font(.title2)
            }
            .buttonStyle(.plain)
            .foregroundStyle(ClaudeTheme.accent)
            .disabled(!canSend)
            .accessibilityLabel("Send message")
            .accessibilityIdentifier("coding-plan-send")
            .help("Send to the next speaker")
        }
    }

    private func sendMessage() {
        guard canSend else { return }
        do {
            try appState.sendCodingPlanDraft(messageDraft, to: room, cwd: cwd)
            messageDraft = ""
        } catch {
            debateError = error.localizedDescription
        }
    }

    private func documentPane(_ page: DocumentPage) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("Implementation Plan", systemImage: "doc.text").font(.headline).lineLimit(1)
                Spacer(minLength: 4)
                if !page.edits.isEmpty {
                    Text("^[\(page.edits.count) change](inflect: true)")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        .lineLimit(1)
                        .help("Dotted underlines mark changes. Click one to see the original text and comments.")
                        .accessibilityIdentifier("coding-plan-change-count")
                }
                if !room.queuedComments.isEmpty, plan.approvedVersionID == nil {
                    Button { showingQueuedComments = true } label: {
                        Label("\(room.queuedComments.count)", systemImage: "text.bubble")
                            .monospacedDigit()
                    }
                    .fixedSize()
                    .help("Review queued comments")
                    .accessibilityLabel("^[\(room.queuedComments.count) queued comment](inflect: true)")
                    .accessibilityIdentifier("coding-plan-header-queued-comments")
                }
                if !plan.versions.isEmpty { versionsMenu }
                CodingPlanDownloadMenu(
                    planID: plan.id,
                    markdown: page.versionID.flatMap { id in plan.versions.first { $0.id == id } }?.portableMarkdown ?? page.markdown,
                    versionNumber: plan.versions.firstIndex { $0.id == page.versionID }.map { $0 + 1 }
                )
            }
            .padding(.horizontal, 16).frame(height: 46)
            Divider()
            ZStack(alignment: .topLeading) {
                Group {
                    if page.id == .waiting {
                        ContentUnavailableView("Awaiting the Draft", systemImage: "doc.text", description: Text("The planner’s response will appear here."))
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                ForEach(page.explanations) { PlanExplanationCard($0) }
                                if case .writing = page.id {
                                    LivePlanDocumentView(markdown: page.markdown, fadeNewText: !reduceMotion)
                                } else {
                                    PlanDocumentView(markdown: page.markdown, edits: page.edits, reviewer: page.reviewer,
                                        animateEdits: page.animateEdits, addComment: commentAction(for: page.versionID),
                                        queueComment: queueAction(for: page)) { visualCard($0) }
                                    ForEach(unplacedVisuals(in: page), id: \.self) { visualCard($0) }
                                }
                            }
                            .frame(maxWidth: 820, alignment: .leading)
                            .padding(22)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(page.id)
                .transition(.opacity)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: page.id)
        }
        .overlay(alignment: .top) { statusOverlay }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("coding-plan-document")
    }

    @ViewBuilder private func visualCard(_ kind: PlanVisualBlock.Kind) -> some View {
        switch kind {
        case .storyboard:
            if let version {
                StoryboardPlanCard(room: room, version: version, cwd: cwd,
                                   editable: returnToChat == nil && plan.approvedVersionID == nil && !room.isHandingOff) { scene, refining in
                    storyboard = .init(versionID: version.id, sceneID: scene, refining: refining)
                }
            }
        case .designStudio:
            DesignStudioCard(room: room, cwd: cwd, editable: returnToChat == nil)
        }
    }

    /// Visuals made for plans without a block, such as a storyboard requested in the debate, follow the text.
    private func unplacedVisuals(in page: DocumentPage) -> [PlanVisualBlock.Kind] {
        let placed = PlanVisualBlock.find(in: page.markdown).map(\.kind)
        return PlanVisualBlock.Kind.allCases.filter { kind in
            guard !placed.contains(kind) else { return false }
            switch kind {
            case .storyboard: return page.versionID == version?.id && (version?.storyboard != nil || version?.pendingStoryboardPrompts != nil)
            case .designStudio: return returnToChat == nil && (!room.designVersions.isEmpty || room.designRunID != nil)
            }
        }
    }

    struct DocumentPage {
        enum ID: Hashable {
            case waiting, writing(UUID, CodingPlan.Step), proposal(UUID), version(UUID)
        }
        let id: ID
        let markdown: String
        var explanations: [PlanExplanation] = []
        var edits: [CodingPlanReview.Edit] = []
        var reviewer: String?
        var versionID: UUID?
        var animateEdits = false
    }

    private var documentPage: DocumentPage {
        documentPage(for: version, followsLive: followsLive)
    }

    func documentPage(for version: CodingPlan.Version?, followsLive: Bool) -> DocumentPage {
        if followsLive, let run = room.runID, let step = plan.nextStep {
            let explanations = room.liveTurn.toolCalls.compactMap(PlanExplanation.init)
            if step.proposesEdits, let base = plan.versions.last {
                let proposal = CodingPlanReview(room.liveText).applying(to: base.markdown)
                if !proposal.edits.isEmpty {
                    return DocumentPage(id: .proposal(base.id), markdown: proposal.markdown,
                                        explanations: explanations, edits: proposal.edits,
                                        reviewer: plan.speaker(for: step).role, animateEdits: true)
                }
            } else if step.writesPlan, !room.liveText.isEmpty || !explanations.isEmpty {
                return DocumentPage(id: .writing(run, step), markdown: room.liveText, explanations: explanations)
            }
        }
        guard let version else { return DocumentPage(id: .waiting, markdown: "") }
        let author = plan.contributions.first { $0.versionID == version.id }
        let reviewer = author?.model != nil ? author?.role : nil
        var id = DocumentPage.ID.version(version.id)
        if author?.isReview == true, let index = plan.versions.firstIndex(where: { $0.id == version.id }), index > 0 {
            id = .proposal(plan.versions[index - 1].id)
        }
        let explanations = author?.toolCalls?.compactMap(PlanExplanation.init) ?? []
        return DocumentPage(id: id, markdown: version.markdown, explanations: explanations,
                            edits: version.edits, reviewer: reviewer,
                            versionID: version.id, animateEdits: selectedVersionID == nil && newestArrival == version.id)
    }

    private func queueAction(for page: DocumentPage) -> ((String, NSRange?, String) -> Void)? {
        guard plan.approvedVersionID == nil, !room.isHandingOff else { return nil }
        let versionNumber = page.versionID.flatMap { id in plan.versions.firstIndex { $0.id == id } }.map { $0 + 1 }
        let markdown = page.markdown
        return { quote, range, comment in
            room.queuedComments.append(CodingPlanQueuedComment(
                quote: quote, lines: CodingPlanQueuedComment.lines(for: range, in: markdown),
                versionNumber: versionNumber, comment: comment))
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                status = String(localized: "Comment added to your next message")
            }
        }
    }

    @ViewBuilder private var statusOverlay: some View {
        if let status {
            Label(status, systemImage: "checkmark.circle.fill")
                .font(.callout.weight(.medium))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .glassEffect(.regular, in: .capsule)
                .padding(.top, 54)
                .transition(.opacity.combined(with: .move(edge: .top)))
                .accessibilityIdentifier("coding-plan-status")
                .task(id: status) {
                    try? await Task.sleep(for: .seconds(1.8))
                    guard !Task.isCancelled else { return }
                    withAnimation(reduceMotion ? nil : .easeIn(duration: 0.2)) { self.status = nil }
                }
        }
    }

    private func commentAction(for versionID: UUID?) -> ((Int, String) throws -> Void)? {
        guard let versionID, plan.approvedVersionID == nil else { return nil }
        return { index, text in try appState.addCodingPlanComment(text, to: index, in: versionID, room: room) }
    }

    private var versionsMenu: some View {
        Menu {
            if room.runID != nil { Button("Follow Live Plan") { selectedVersionID = nil }; Divider() }
            ForEach(Array(plan.versions.enumerated().reversed()), id: \.element.id) { index, item in
                Button {
                    selectedVersionID = item.id
                } label: {
                    let label = "v\(index + 1) · \(item.title)"
                    if version?.id == item.id { Label(label, systemImage: "checkmark") } else { Text(label) }
                }
            }
        } label: {
            if followsLive { Text("Live") }
            else if let index = plan.versions.firstIndex(where: { $0.id == version?.id }) { Text("v\(index + 1)") }
        }
        .fixedSize()
        .help("Plan versions")
        .accessibilityIdentifier("coding-plan-versions")
    }

    private var actionBar: some View {
        HStack(spacing: 10) {
            if let returnToChat {
                Button { returnToChat() } label: { Label("Implementation Chat", systemImage: "chevron.left") }
            }
            Spacer(minLength: 0)
            if room.runID != nil {
                Button("Stop Debate", systemImage: "stop.fill") { room.stop() }
            } else if plan.nextStep != nil {
                Button("Resume Debate", systemImage: "play.fill") { appState.resumeCodingPlan(room, cwd: cwd) }
                    .accessibilityIdentifier("coding-plan-resume")
            } else if let version {
                if plan.approvedVersionID == nil {
                    Button("Revise…", systemImage: "pencil") { revision = version }
                        .disabled(version.id != plan.versions.last?.id)
                        .accessibilityIdentifier("coding-plan-revise")
                } else if returnToChat == nil {
                    implementationLinks
                }
                Button("Implement…", systemImage: "play.fill") { implementing = version }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("coding-plan-implement")
                    .disabled(room.storyboardProgress != nil)
                    .popover(item: $implementing) { chosen in
                        CodingPlanImplementationPopover(model: plan.configuration.planner,
                            versionNumber: (plan.versions.firstIndex { $0.id == chosen.id } ?? 0) + 1,
                            designNumber: room.designVersions.first { $0.id == plan.approvedDesignVersionID }?.number) { model, effort in
                            implementing = nil
                            Task { await appState.implementCodingPlan(room, versionID: chosen.id, model: model, effort: effort, in: window) }
                        }
                    }
            }
        }
        .disabled(room.isHandingOff || (room.designRunID != nil && !room.isDraftingDesign))
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    @ViewBuilder
    private var implementationLinks: some View {
        let runs = appState.threadStore.implementationThreads(for: plan.id)
        if runs.count == 1, let run = runs.first {
            Button("Open Implementation") { open(run) }
        } else if !runs.isEmpty {
            Menu("Implementations") {
                ForEach(runs) { run in
                    Button("\(run.title) · \(appState.modelDisplayLabel(run.model ?? "", provider: run.agentProvider))") { open(run) }
                }
            }
            .fixedSize()
        }
    }

    private func open(_ run: ChatSession.Summary) {
        appState.selectSession(id: run.id, inAgents: window.generalRoute == .agents && window.showsWorkspaceConversation, in: window)
    }
}
