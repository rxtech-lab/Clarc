import Foundation
import RxCodeCore

@Observable
final class CodingPlanRoom {
    private(set) var revision = UUID()
    private var keepsRevision = false
    var plan: CodingPlan { didSet { if !keepsRevision { revision = UUID() } } }
    var designRunID: UUID?
    var designProgress: String?
    var designToolCalls: [ToolCall] = []
    var designError: String?
    var designQueue: [DesignSubmission] { plan.queuedDesignSubmissions ?? [] }
    var designIsSteering = false
    var designInterruptID: UUID?
    @ObservationIgnored var designSteeringStreamID: UUID?
    @ObservationIgnored var designSteerTask: Task<Void, Never>?
    @ObservationIgnored var designSteeredSubmissions: [DesignSubmission] = []
    nonisolated struct DesignReworkRequest: Codable, Sendable {
        let baseVersionID: UUID?
        let commentIDs: Set<UUID>
        let issues: [DesignIssue]
        let message: String
        let history: String
        var settings: DesignRequestSettings?
        var comments: [DesignComment]?
        var failure: String?
    }

    var activeDesignSettings: DesignRequestSettings?
    var designFiles: [Attachment.DTO] = []
    var designFileError: String?

    func prepareDesignSettings() {
        activeDesignSettings = lastDesignReworkRequest?.settings ?? DesignRequestSettings(
            model: plan.designModel, effort: plan.designEffort, baseID: designVersions.last?.id, files: [])
    }

    var designVersions: [DesignVersion] = []
    var designComments: [DesignComment] = []
    var designSimulatorStatus: DesignSimulatorStatus = .idle
    /// Set when post-debate or manual-edit auto-drafting is waiting for the user's one-time platform choice.
    var awaitingDesignPlatform = false
    /// Preserves the creation mode (agent draft vs scratch) across retries.
    var lastDesignCreationMode: DesignCreationMode?
    @ObservationIgnored var lastDesignReworkRequest: DesignReworkRequest?
    @ObservationIgnored var designTask: Task<Void, Never>?
    @ObservationIgnored var loadedDesigns = false
    /// The agent is drawing the first mock UI from the plan. Continuing the debate or
    /// implementing the plan replaces this draft.
    var isDraftingDesign = false
    /// Set once the user stops the first draft or starts from scratch.
    @ObservationIgnored var skipsDesignDraft = false
    var resolvedDesignPlatform: DesignPlatform? { plan.designPlatform ?? designVersions.last?.platform }
    var canSubmitDesign: Bool {
        runID == nil && !isHandingOff && (designRunID != nil || (!designIsSteering && (!designVersions.isEmpty || !designQueue.isEmpty)))
    }
    var canRunDesign: Bool { runID == nil && designRunID == nil && !isHandingOff }
    var canContinuePlan: Bool { runID == nil && !isHandingOff && (designRunID == nil || isDraftingDesign) }

    /// Update studio data without sending the debate to paired phones again.
    func replacePlanKeepingRevision(_ plan: CodingPlan) {
        keepsRevision = true
        self.plan = plan
        keepsRevision = false
    }

    func didPublishDesign(_ version: DesignVersion) {
        designVersions.append(version)
        if plan.approvedDesignVersionID != nil {
            var updated = plan
            updated.approvedDesignVersionID = nil
            replacePlanKeepingRevision(updated)
        }
    }
    var liveTurn = PlanningTurn() {
        didSet {
            liveBroadcast = CodingPlanBroadcast(liveTurn.text, hostRevision: plan.nextStep?.isHostRevision == true, streaming: true)
        }
    }
    private(set) var liveBroadcast = CodingPlanBroadcast("", hostRevision: false)
    var liveText: String { liveBroadcast.body }
    private(set) var dispatch: Dispatch?
    struct Dispatch: Identifiable {
        let id: UUID
        let text: String
    }
    var turnStartIndex = 0
    /// Comments on selected plan text, sent with the next debate message.
    var queuedComments: [CodingPlanQueuedComment] = []
    var storyboardError: String?
    var storyboardProgress: String?
    /// Scene comments waiting in the storyboard sidebar.
    var storyboardRefinements: [StoryboardRefinement] = []
    @ObservationIgnored var storyboardTask: Task<Void, Never>?
    var generatingImage = false
    var isHandingOff = false
    var canEditParticipants: Bool { !isHandingOff && designRunID == nil && plan.approvedVersionID == nil }
    var runID: UUID?
    @ObservationIgnored var task: Task<Void, Never>?
    @ObservationIgnored var questions: CodingPlanQuestions?

    init(_ plan: CodingPlan) {
        self.plan = plan
        lastDesignReworkRequest = plan.failedDesignRequest
        designError = plan.failedDesignRequest?.failure
    }

    func publishBriefing(_ text: String?, role: String, turnID: UUID) {
        guard dispatch?.id != turnID, let text, !text.isEmpty else { return }
        dispatch = .init(id: turnID, text: "\(role). \(text)")
    }

    func stop() {
        generatingImage = false
        runID = nil
        questions?.close()
        task?.cancel()
        task = nil
        liveTurn = PlanningTurn()
    }
}

extension AppState {
    enum CodingPlanSource {
        case workspace(CodingPlanRoom)
        case unavailable
    }

    func codingPlanSource(for id: String, thread: ChatThread?, label: String?) -> CodingPlanSource? {
        // Implementation threads carry a copy of their source plan but open in chat.
        guard thread?.implementationPlanID == nil, label != ChatSession.implementationLabel else { return nil }
        let labeled = label == ChatSession.codingPlanLabel || thread?.threadLabel == ChatSession.codingPlanLabel
        guard let planID = UUID(uuidString: id) else { return labeled ? .unavailable : nil }
        if let room = codingPlanRooms[planID] { return .workspace(room) }
        guard labeled || thread?.readableCodingPlanData != nil else { return nil }
        guard let room = codingPlanRoom(for: id), room.plan.id == planID else { return .unavailable }
        return .workspace(room)
    }

    func codingPlanRoom(for threadID: String) -> CodingPlanRoom? {
        if let id = UUID(uuidString: threadID), let room = codingPlanRooms[id] { return room }
        guard let stored = threadStore.codingPlan(for: threadID) else { return nil }
        let room = CodingPlanRoom(stored)
        // Each implementation keeps the version approved for its own run.
        if UUID(uuidString: threadID) == stored.id { codingPlanRooms[stored.id] = room }
        return room
    }

    @discardableResult
    func startCodingPlan(
        id: UUID = UUID(), goal: String, source: String, sourceSessionID: String? = nil,
        configuration: CodingPlan.Configuration,
        project: Project, worktreePath: String?, worktreeBranch: String?, in window: WindowState?
    ) async throws -> String {
        let plan = CodingPlan(id: id, goal: goal, source: source, configuration: configuration)
        let messages = [ChatMessage(role: .user, content: goal)]
        let session = ChatSession(
            id: plan.id.uuidString, projectId: project.id, title: ChatSession.placeholderTitle(from: goal),
            messages: messages, agentProvider: configuration.planner.provider, model: configuration.planner.id,
            origin: .legacyRxCode, worktreePath: worktreePath, worktreeBranch: worktreeBranch, threadLabel: ChatSession.codingPlanLabel
        )
        if project.isGlobalChat {
            try await Task.detached {
                try FileManager.default.createDirectory(atPath: project.path, withIntermediateDirectories: true)
            }.value
        }
        await ensureTaskBoardLoaded(for: project.id)
        try await persistence.saveSession(session)
        // The chat transcript holds only the goal. The plan tracks its turns separately.
        var summary = session.summary
        summary.hasUnfinishedTurn = false
        threadStore.upsert(summary)
        do {
            try threadStore.saveCodingPlan(plan)
        } catch {
            threadStore.delete(id: session.id)
            try await persistence.deleteSession(projectId: project.id, sessionId: session.id, origin: session.origin, cwd: project.path)
            throw error
        }
        if linkedTask(forSessionId: session.id, projectId: project.id) == nil {
            let board = taskBoard(for: project.id)
            var agent = TaskAgentConfig()
            agent.configurePlan(configuration)
            let card = ProjectTask(projectId: project.id, title: TaskTitleSuggestion.fallback(from: goal),
                                   details: goal, status: (board.firstChatColumn ?? board.firstColumn).id,
                                   agent: agent, sessionKey: session.id, sourceSessionKey: sourceSessionID)
            // This session already owns the debate. A normal chat-column insert would launch another.
            upsertTask(claimedForThisDevice(card), startRun: false)
        }
        let room = CodingPlanRoom(plan)
        codingPlanRooms[plan.id] = room
        allSessionSummaries.insert(summary, at: 0)
        publishThreadCreated(summary)
        guard let window else {
            resumeCodingPlan(room, cwd: worktreePath ?? project.path)
            scheduleMobileSnapshotBroadcast()
            return session.id
        }
        let inAgents = window.generalRoute == .agents && window.showsWorkspaceConversation
        window.cancelSessionSwitchTask()
        selectProject(project, in: window)
        switchToSession(session, messages: messages, in: window)
        if inAgents { showWorkspaceConversation(in: window) }
        resumeCodingPlan(room, cwd: worktreePath ?? project.path)
        await didSwitchToSession(session)
        return session.id
    }

    func resumeCodingPlan(_ room: CodingPlanRoom, cwd: String) {
        guard room.canRunDesign, room.plan.nextStep != nil, room.plan.approvedVersionID == nil else { return }
        let run = UUID()
        room.turnStartIndex = room.plan.contributions.endIndex
        room.runID = run
        room.plan.lastError = nil
        let planID = room.plan.id.uuidString
        resumeTaskForStreamingSession(planID)
        debatingCodingPlanIDs.insert(planID)
        room.task = Task { [weak self, weak room] in
            guard let self, let room else { return }
            defer {
                if room.runID == run {
                    room.task = nil
                    room.runID = nil
                    room.liveTurn = PlanningTurn()
                    draftDesignIfRequested(room: room, cwd: cwd)
                }
                if room.runID == nil {
                    debatingCodingPlanIDs.remove(planID)
                    if let projectID = threadStore.fetch(id: planID)?.projectId {
                        finishTaskDebate(room, projectID: projectID)
                    }
                }
            }
            do {
                while let step = room.plan.nextStep, room.runID == run {
                    let turnID = UUID()
                    let storyboardCommand = room.plan.hasStoryboardCommand
                    let turnStart = room.plan.contributions.endIndex
                    room.turnStartIndex = turnStart
                    let speaker = room.plan.speaker(for: step)
                    room.liveTurn = PlanningTurn()
                    let questions = CodingPlanQuestions(appState: self, room: room, runID: run)
                    room.questions = questions
                    defer {
                        questions.close()
                        if room.questions === questions { room.questions = nil }
                    }
                    let result: Result<PlanningTurn, Error>
                    do {
                        let turn = try await planningTurn(model: speaker.model, prompt: room.plan.prompt(for: step),
                                                          cwd: cwd, questions: questions) { update in
                            guard room.runID == run else { return }
                            room.liveTurn = questions.includingExplanations(update)
                            if room.dispatch?.id != turnID {
                                room.publishBriefing(room.liveBroadcast.briefing, role: speaker.role, turnID: turnID)
                            }
                        }
                        result = .success(turn)
                    } catch {
                        result = .failure(error)
                    }
                    if try await questions.receivedAnswerAfterTurn() { continue }
                    guard room.runID == run, !Task.isCancelled else { return }
                    var response = questions.includingExplanations(try result.get())
                    if storyboardCommand, questions.storyboardPrompts == nil {
                        _ = try await questions.ideHandleToolCall(name: IDEToolRegistry.createPlanStoryboard.name,
                                                                   arguments: .object([:]), sessionKey: planID)
                    }
                    if step != .draft {
                        response.text = try await CodingPlanImages.resolve(response.text) { description in
                            guard room.runID == run else { throw CancellationError() }
                            room.generatingImage = true
                            defer { if room.runID == run { room.generatingImage = false } }
                            let media = try await self.handleMediaTool(name: "ide__generate_media",
                                arguments: .object(["kind": .string("image"), "prompt": .string(description)]),
                                sessionKey: planID)
                            guard let path = media["savedPath"]?.stringValue else {
                                throw PlanningTurnError(message: "The image provider did not return a plan image.")
                            }
                            return try await CodingPlanImages.save(path: path, planID: room.plan.id)
                        }
                        guard room.runID == run, !Task.isCancelled else { return }
                    }
                    let broadcastBody = CodingPlanBroadcast(response.text, hostRevision: step.isHostRevision).body
                    guard !broadcastBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw PlanningTurnError(message: "The agent returned a radio update without its planning response.")
                    }
                    var updated = room.plan
                    updated.finish(step, text: response.text, toolCalls: response.toolCalls, at: turnStart,
                                   storyboardPrompts: questions.storyboardPrompts)
                    try threadStore.saveCodingPlan(updated)
                    room.plan = updated
                    let message = updated.contributions[turnStart]
                    room.publishBriefing(message.radioSummary, role: speaker.role, turnID: turnID)
                    if questions.storyboardPrompts != nil { room.storyboardError = nil }
                    // Draft a storyboard block once the round settles. An explicit request draws right away.
                    if let version = updated.versions.last, version.pendingStoryboardPrompts != nil, room.storyboardError == nil,
                       questions.storyboardPrompts != nil || updated.nextStep == nil {
                        do { try await generateStoryboard(room: room, version: version, cwd: cwd) }
                        catch {
                            guard room.runID == run, !Task.isCancelled else { return }
                            room.storyboardError = error.localizedDescription
                        }
                    }
                }
            } catch {
                guard room.runID == run, !Task.isCancelled, let step = room.plan.nextStep else { return }
                let speaker = room.plan.speaker(for: step)
                room.plan.lastError = "\(speaker.role) (\(speaker.model.displayName))\n\(error.localizedDescription)"
                try? threadStore.saveCodingPlan(room.plan)
            }
        }
    }

    func updateCodingPlanHost(_ host: AgentModel?, in room: CodingPlanRoom, cwd: String) throws {
        guard room.canEditParticipants else {
            throw PlanningTurnError(message: "This plan is closed to host changes.")
        }
        var updated = room.plan
        guard updated.configuration.hostOverride != host else { return }
        updated.updateHost(host)
        let restart = updated.nextStep?.isHostTurn == true && updated.configuration.host.key != room.plan.configuration.host.key
        try saveDebateParticipants(updated, in: room, restartingTurn: restart, cwd: cwd)
    }

    func updateCodingPlanReviewer(_ reviewer: CodingPlan.Reviewer, in room: CodingPlanRoom, cwd: String) throws {
        guard room.canEditParticipants else {
            throw PlanningTurnError(message: "This plan is closed to reviewer changes.")
        }
        var updated = room.plan
        try updated.updateReviewer(reviewer)
        guard updated.configuration.reviewers != room.plan.configuration.reviewers else { return }
        let restart: Bool
        if case let .review(index) = updated.nextStep {
            restart = updated.configuration.reviewers[index].id == reviewer.id
        } else {
            restart = false
        }
        try saveDebateParticipants(updated, in: room, restartingTurn: restart, cwd: cwd)
    }

    private func saveDebateParticipants(_ updated: CodingPlan, in room: CodingPlanRoom, restartingTurn: Bool, cwd: String) throws {
        try threadStore.saveCodingPlan(updated)
        let restart = restartingTurn && room.runID != nil
        if restart { room.stop() }
        room.plan = updated
        if restart { resumeCodingPlan(room, cwd: cwd) }
    }

    func addCodingPlanReviewer(_ reviewer: CodingPlan.Reviewer, to room: CodingPlanRoom, cwd: String) throws {
        guard room.canEditParticipants else {
            throw PlanningTurnError(message: "This plan is closed to additional reviews.")
        }
        let wasReady = room.plan.nextStep == nil
        var updated = room.plan
        guard updated.addReviewer(reviewer) else { return }
        try threadStore.saveCodingPlan(updated)
        room.plan = updated
        if wasReady { resumeCodingPlan(room, cwd: cwd) }
    }

    func sendCodingPlanMessage(_ text: String, id: UUID = UUID(), to room: CodingPlanRoom, cwd: String) throws {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        cancelDesignDraft(room)
        guard room.designRunID == nil else { throw DesignFormatError("Wait for the design turn to finish.") }
        guard !room.plan.contributions.contains(where: { $0.id == id }) else { return }
        guard !room.isHandingOff, room.plan.approvedVersionID == nil else {
            throw PlanningTurnError(message: "Continue this conversation in the implementation chat.")
        }
        var updated = room.plan
        updated.addUserMessage(message, id: id)
        try threadStore.saveCodingPlan(updated)
        room.plan = updated
        resumeCodingPlan(room, cwd: cwd)
    }

    /// Sends the draft together with the room's queued selection comments.
    func sendCodingPlanDraft(_ draft: String, to room: CodingPlanRoom, cwd: String) throws {
        let text = CodingPlanQueuedComment.message(room.queuedComments, draft: draft)
        try sendCodingPlanMessage(text, to: room, cwd: cwd)
        room.queuedComments = []
    }

    func reviseCodingPlan(
        _ room: CodingPlanRoom, base: UUID, text: String, askHost: Bool, comment: String? = nil, cwd: String
    ) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, room.canContinuePlan, room.plan.nextStep == nil,
              !room.isHandingOff, room.plan.approvedVersionID == nil, room.plan.versions.last?.id == base else {
            throw PlanningTurnError(message: "The plan has changed. Reopen the latest version to revise it.")
        }
        cancelDesignDraft(room)
        var updated = room.plan
        if askHost {
            updated.contributions.append(.init(role: "You", model: nil, text: trimmed))
            updated.nextStep = .revise(trimmed)
        } else {
            updated.edit(markdown: text, comment: comment?.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        try threadStore.saveCodingPlan(updated)
        room.plan = updated
        if askHost { resumeCodingPlan(room, cwd: cwd) }
        else {
            if updated.versions.last?.pendingStoryboardPrompts != nil, room.storyboardError == nil, let version = updated.versions.last {
                draftStoryboard(room: room, versionID: version.id, cwd: cwd)
            }
            draftDesignIfRequested(room: room, cwd: cwd)
        }
    }

    func addCodingPlanComment(_ text: String, to editIndex: Int, in versionID: UUID, room: CodingPlanRoom) throws {
        let comment = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var updated = room.plan
        guard !comment.isEmpty, !room.isHandingOff, updated.approvedVersionID == nil,
              let index = updated.versions.firstIndex(where: { $0.id == versionID }),
              updated.versions[index].edits.indices.contains(editIndex) else {
            throw PlanningTurnError(message: "This change is no longer available for comments.")
        }
        var edit = updated.versions[index].edits[editIndex]
        edit.userComments = (edit.userComments ?? []) + [comment]
        updated.versions[index].edits[editIndex] = edit
        try threadStore.saveCodingPlan(updated)
        room.plan = updated
    }

    @discardableResult
    func implementCodingPlan(_ room: CodingPlanRoom, versionID: UUID, model: AgentModel, effort: String? = nil,
                             in window: WindowState) async -> UUID? {
        let sourceID = room.plan.id.uuidString
        guard let originID = window.currentSessionId,
              originID == sourceID || threadStore.fetch(id: originID)?.implementationPlanID == room.plan.id,
              room.canContinuePlan, room.plan.nextStep == nil,
              let version = room.plan.versions.first(where: { $0.id == versionID }),
              let source = threadStore.fetch(id: sourceID) else { return nil }
        let sourceRoom = codingPlanRoom(for: sourceID) ?? room
        guard sourceRoom.canContinuePlan, sourceRoom.storyboardProgress == nil else { return nil }
        cancelDesignDraft(sourceRoom)
        room.isHandingOff = true
        sourceRoom.isHandingOff = true
        defer { room.isHandingOff = false; sourceRoom.isHandingOff = false }
        let chosenEffort = await sanitizedEffort(effort, for: model.provider, model: model.id)
        guard window.currentSessionId == originID else { return nil }
        var approved = sourceRoom.plan
        var design: DesignVersion?
        var approvedFeedback: [DesignComment] = []
        var designImages: [Attachment] = []
        if let id = approved.approvedDesignVersionID {
            guard let saved = try? threadStore.designVersion(id: id), saved.planID == approved.id else {
                room.plan.lastError = String(localized: "The approved design is missing. Reopen Design Studio to approve a version.")
                return nil
            }
            if let web = saved.web {
                do {
                    try WebDesignFingerprints.verify(
                        expected: web.fileFingerprints,
                        in: URL(fileURLWithPath: web.sourceFolderPath, isDirectory: true),
                        versionNumber: saved.number
                    )
                } catch {
                    room.plan.lastError = error.localizedDescription
                    return nil
                }
                if let snapshotPath = web.snapshotPath, FileManager.default.fileExists(atPath: snapshotPath) {
                    designImages.append(Attachment(type: .image, name: "design-v\(saved.number)-preview.png", path: snapshotPath))
                }
            }
            let allVersions = (try? threadStore.designVersions(planID: approved.id)) ?? []
            let originIDs = Set(allVersions.filter { $0.number <= saved.number }.map(\.id))
            let storedComments = ((try? threadStore.designComments(planID: approved.id)) ?? [])
                .filter { originIDs.contains($0.versionID) }
            if let web = saved.web {
                approvedFeedback = WebDesignVersionMetadata.carryForward(comments: storedComments, to: web)
                    .filter { $0.status == .open || $0.status == .orphaned }
            } else if let mock = saved.mock {
                approvedFeedback = DesignMock.carryForward(comments: storedComments, to: mock)
                    .filter { $0.status == .open || $0.status == .orphaned }
            }
            design = saved
        }
        approved.approvedVersionID = versionID
        approved.implementationReview = nil
        let inAgents = window.generalRoute == .agents && window.showsWorkspaceConversation
        // The implementation always runs in its own thread, even in an agent's chat.
        beginNewChat(in: window)
        window.inputText = ""
        window.attachments = []
        window.messageQueue = []
        window.pendingWorktreePath = source.worktreePath
        window.pendingWorktreeBranch = source.worktreeBranch
        window.sessionAgentProvider = model.provider
        window.sessionModel = model.id
        window.sessionEffort = chosenEffort
        if permissionMode == .plan { window.sessionPermissionMode = .default }
        if inAgents { showWorkspaceConversation(in: window) }
        let number = (room.plan.versions.firstIndex { $0.id == version.id } ?? 0) + 1
        let display = design.map { CodingPlan.designHandoff(planNumber: number, designNumber: $0.number) }
        let images = PlanImageReference.images(in: version.markdown, planID: approved.id)
            .sorted { $0.id.uuidString < $1.id.uuidString }
            .map { reference in
                let file = CodingPlanImages.directory(for: approved.id).appending(path: "\(reference.id.uuidString).jpg")
                return Attachment(type: .image, name: file.lastPathComponent, path: file.path)
            }
        let sceneImages = (version.storyboard ?? []).filter { $0.medium == .image }.map { scene in
            Attachment(type: .image, name: scene.image.lastPathComponent, path: scene.image.path)
        }
        let attachments = images + sceneImages + designImages
        let prompt = CodingPlan.implementationPrompt(for: version, design: design, designComments: approvedFeedback)
        let stream = await sendPrompt(buildPromptWithAttachments(prompt, attachments: attachments),
                                      displayText: display ?? prompt, attachments: attachments,
                                      implementationPlan: approved, in: window)
        if stream == nil, window.currentSessionId == nil {
            selectSession(id: originID, inAgents: inAgents, in: window)
        }
        return stream
    }

    func discardCodingPlanRun(threadID: String) {
        guard let id = UUID(uuidString: threadID) else { return }
        if let room = codingPlanRooms.removeValue(forKey: id) {
            room.stop()
            room.designTask?.cancel()
            room.storyboardTask?.cancel()
        }
        debatingCodingPlanIDs.remove(id.uuidString)
    }
}
