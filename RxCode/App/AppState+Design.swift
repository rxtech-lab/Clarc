import Foundation
import RxCodeCore

extension AppState {
    func loadDesigns(_ room: CodingPlanRoom) {
        guard !room.loadedDesigns else { return }
        do {
            room.designVersions = try threadStore.designVersions(planID: room.plan.id)
            room.designComments = try threadStore.designComments(planID: room.plan.id)
            room.loadedDesigns = true
        } catch { room.designError = error.localizedDescription }
    }

    func setDesignModel(_ model: AgentModel?, room: CodingPlanRoom) throws {
        guard room.runID == nil, !room.isHandingOff else { throw DesignFormatError("Wait for the current turn to finish.") }
        guard model?.key != room.plan.designModelOverride?.key else { return }
        var updated = room.plan
        room.designFileError = nil
        updated.designModelOverride = model
        try threadStore.saveCodingPlan(updated, notifying: false)
        room.replacePlanKeepingRevision(updated)
    }

    func setDesignEffort(_ effort: String?, room: CodingPlanRoom) throws {
        guard room.runID == nil, !room.isHandingOff else { throw DesignFormatError("Wait for the current turn to finish.") }
        guard effort != room.plan.designEffort else { return }
        let model = room.plan.designModel
        if let effort, !reasoningLevels(for: model.provider, model: model.id).contains(where: { $0.id == effort }) {
            throw DesignFormatError("The selected model no longer offers this thinking level.")
        }
        var updated = room.plan
        var efforts = updated.designEffortsByModel ?? [:]
        efforts[model.key] = effort
        updated.designEffortsByModel = efforts.isEmpty ? nil : efforts
        try threadStore.saveCodingPlan(updated, notifying: false)
        room.replacePlanKeepingRevision(updated)
    }

    func approveDesign(_ id: UUID, room: CodingPlanRoom) throws {
        guard room.canRunDesign, let saved = try threadStore.designVersion(id: id), saved.planID == room.plan.id else {
            throw DesignFormatError("Wait for the current turn and select a published design.")
        }
        guard room.plan.approvedDesignVersionID != id else { return }
        var updated = room.plan
        updated.approvedDesignVersionID = id
        try threadStore.saveCodingPlan(updated)
        room.plan = updated
    }

    func addDesignComment(_ comment: DesignComment, room: CodingPlanRoom) throws {
        guard comment.planID == room.plan.id else { throw DesignFormatError("This element belongs to another plan.") }
        try threadStore.saveDesignComment(comment)
        room.designComments = try threadStore.designComments(planID: room.plan.id)
    }

    func deleteDesignComment(_ id: UUID, room: CodingPlanRoom) throws {
        try threadStore.deleteDesignComment(id)
        room.designComments = try threadStore.designComments(planID: room.plan.id)
    }

    /// One-time platform confirmation. Synchronously checks no version or active run exists,
    /// saves the platform, reserves `designRunID`, opens/focuses the studio, and launches creation.
    @discardableResult
    func confirmDesignPlatform(
        _ platform: DesignPlatform,
        mode: DesignCreationMode,
        room: CodingPlanRoom,
        cwd: String,
        openStudio: () -> Void = {}
    ) throws -> Bool {
        loadDesigns(room)
        guard room.loadedDesigns, room.designVersions.isEmpty, room.designRunID == nil, room.canRunDesign else {
            return false
        }
        var updated = room.plan
        updated.designPlatform = platform
        try threadStore.saveCodingPlan(updated)
        room.plan = updated
        room.awaitingDesignPlatform = false
        room.lastDesignCreationMode = mode
        room.lastDesignReworkRequest = nil
        room.designError = nil

        let run = UUID()
        room.designRunID = run
        openStudio()

        switch (platform, mode) {
        case (.web, .startFromScratch):
            room.skipsDesignDraft = true
            launchWebStarterRun(run: run, room: room, clearChat: true)
        case (.web, .draftWithAgent):
            launchWebAgentRun(run: run, room: room, cwd: cwd, baseVersionID: nil, reworking: false, commentIDs: [], issues: [])
        case (_, .startFromScratch):
            do {
                try publishNativeScratchVersion(room: room, platform: platform)
            } catch {
                finishDesignRun(room)
                throw error
            }
            finishDesignRun(room)
        case (_, .draftWithAgent):
            launchNativeDesignRun(run: run, room: room, cwd: cwd, baseVersionID: nil, reworking: false, commentIDs: [], issues: [])
        }
        return true
    }

    /// The agent asked for a design by adding its block to the plan.
    /// Waits for a saved platform choice before starting asynchronous drafting.
    func draftDesignIfRequested(room: CodingPlanRoom, cwd: String) {
        guard room.canRunDesign, !room.skipsDesignDraft, room.designError == nil, room.plan.lastError == nil,
              room.plan.nextStep == nil, room.plan.approvedVersionID == nil, let version = room.plan.versions.last,
              PlanVisualBlock.first(.designStudio, in: version.markdown) != nil else { return }
        loadDesigns(room)
        guard room.loadedDesigns, room.designVersions.isEmpty else { return }
        guard let platform = room.plan.designPlatform else {
            room.awaitingDesignPlatform = true
            return
        }
        room.awaitingDesignPlatform = false
        room.lastDesignCreationMode = .draftWithAgent
        generateDesign(room: room, cwd: cwd, platform: platform)
        room.isDraftingDesign = room.designRunID != nil
    }

    /// Replaces an unfinished first draft. It starts again when the debate settles.
    func cancelDesignDraft(_ room: CodingPlanRoom) {
        guard room.isDraftingDesign else { return }
        room.designTask?.cancel()
        finishDesignRun(room)
    }

    /// The user stopped the current design turn.
    func stopDesign(_ room: CodingPlanRoom) {
        if room.isDraftingDesign { room.skipsDesignDraft = true }
        room.designInterruptID = nil
        room.designTask?.cancel()
        finishDesignRun(room)
    }

    func finishDesignRun(_ room: CodingPlanRoom, advanceQueue: Bool = false) {
        if let error = room.designError, var request = room.lastDesignReworkRequest {
            var updated = room.plan
            request.failure = error
            updated.failedDesignRequest = request
            do { try saveDesignConversation(updated, room: room) }
            catch { room.designError = "Could not save the failed refinement. " + error.localizedDescription }
        } else if room.plan.failedDesignRequest != nil && room.lastDesignReworkRequest == nil {
            var updated = room.plan
            updated.failedDesignRequest = nil
            do { try saveDesignConversation(updated, room: room) }
            catch { room.designError = error.localizedDescription }
        }
        room.activeDesignSettings = nil
        room.designRunID = nil
        room.designTask = nil
        room.designProgress = nil
        room.designToolCalls = []
        room.isDraftingDesign = false
        room.designSteeringStreamID = nil
        room.designSteeredSubmissions = []
        let nextID = room.designInterruptID
        room.designInterruptID = nil
        if advanceQueue || nextID != nil { startQueuedDesign(room, id: nextID) }
    }

    /// Publishes a blank starter for the saved platform as the next version. Earlier versions stay in the version menu.
    func startDesignFromScratch(room: CodingPlanRoom, cwd: String = "") throws {
        loadDesigns(room)
        guard room.loadedDesigns, room.canRunDesign else { throw DesignFormatError("Wait for the current turn to finish.") }
        let platform = room.resolvedDesignPlatform ?? .iOS
        room.lastDesignCreationMode = .startFromScratch
        room.lastDesignReworkRequest = nil
        room.skipsDesignDraft = true
        room.designError = nil
        if platform == .web {
            let run = UUID()
            room.designRunID = run
            launchWebStarterRun(run: run, room: room, clearChat: true)
            return
        }
        try publishNativeScratchVersion(room: room, platform: platform)
    }

    private func publishNativeScratchVersion(room: CodingPlanRoom, platform: DesignPlatform) throws {
        let screen = DesignMock.Screen(id: "screen-1", name: String(localized: "Screen 1"), root: .init(id: "screen-1-root", kind: .vstack))
        let mock = DesignMock(title: String(localized: "Untitled Mock UI"), startScreenID: screen.id, screens: [screen])
        let version = try threadStore.saveDesignVersion(mock, planID: room.plan.id, platform: platform)
        room.skipsDesignDraft = true
        room.designError = nil
        room.didPublishDesign(version)
        room.designComments = try threadStore.designComments(planID: room.plan.id)
        if room.plan.designChat != nil { try updateStudioChat(\.designChat, room: room) { $0 = nil } }
    }

    func generateDesign(room: CodingPlanRoom, cwd: String, platform: DesignPlatform? = nil) {
        guard room.canRunDesign else { return }
        loadDesigns(room)
        guard room.loadedDesigns else { return }
        let resolved = platform ?? room.resolvedDesignPlatform ?? .iOS
        room.lastDesignCreationMode = .draftWithAgent
        room.lastDesignReworkRequest = nil
        let run = UUID()
        room.designRunID = run
        if resolved == .web {
            launchWebAgentRun(run: run, room: room, cwd: cwd, baseVersionID: nil, reworking: false, commentIDs: [], issues: [])
        } else {
            launchNativeDesignRun(run: run, room: room, cwd: cwd, baseVersionID: nil, reworking: false, commentIDs: [], issues: [])
        }
    }

    /// Reuses the saved platform and requested creation mode (or failed rework request) on Retry.
    func retryDesign(room: CodingPlanRoom, cwd: String) {
        guard room.canRunDesign else { return }
        loadDesigns(room)
        guard room.loadedDesigns else { return }
        if let failedRework = room.plan.failedDesignRequest ?? room.lastDesignReworkRequest {
            guard failedRework.baseVersionID.map({ base in room.designVersions.contains { $0.id == base } }) ?? true else {
                room.designError = "The original design version is unavailable."
                return
            }
            room.lastDesignReworkRequest = failedRework
            let platform = room.resolvedDesignPlatform ?? .iOS
            let run = UUID()
            room.designRunID = run
            let reworking = failedRework.baseVersionID != nil
            if platform == .web {
                launchWebAgentRun(
                    run: run,
                    room: room,
                    cwd: cwd,
                    baseVersionID: failedRework.baseVersionID,
                    reworking: reworking,
                    commentIDs: failedRework.commentIDs,
                    issues: failedRework.issues,
                    message: failedRework.message,
                    history: failedRework.history
                )
            } else {
                launchNativeDesignRun(
                    run: run,
                    room: room,
                    cwd: cwd,
                    baseVersionID: failedRework.baseVersionID,
                    reworking: reworking,
                    commentIDs: failedRework.commentIDs,
                    issues: failedRework.issues,
                    message: failedRework.message,
                    history: failedRework.history
                )
            }
            return
        }
        let mode = room.lastDesignCreationMode ?? .draftWithAgent
        switch mode {
        case .startFromScratch:
            do { try startDesignFromScratch(room: room, cwd: cwd) }
            catch { room.designError = error.localizedDescription }
        case .draftWithAgent:
            generateDesign(room: room, cwd: cwd)
        }
    }

    @discardableResult
    func reworkDesign(
        room: CodingPlanRoom,
        baseVersionID: UUID? = nil,
        commentIDs: Set<UUID>,
        issues: [DesignIssue] = [],
        message: String = "",
        cwd: String
    ) -> Bool {
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard room.canSubmitDesign, !commentIDs.isEmpty || !issues.isEmpty || !message.isEmpty || !room.designFiles.isEmpty else { return false }
        let settings = DesignRequestSettings(model: room.plan.designModel, effort: room.plan.designEffort,
                                             baseID: baseVersionID ?? room.designVersions.last?.id, files: room.designFiles)
        do { try settings.validate() } catch { room.designFileError = error.localizedDescription; return false }
        let pinnedBaseID = settings.baseID
        let items = room.designComments.filter { commentIDs.contains($0.id) }
            .map { PlanStudioMessage.Item(id: $0.id, title: $0.nodeLabel, note: $0.text) }
            + issues.map { PlanStudioMessage.Item(id: UUID(), title: $0.message, note: "") }
        var updated = room.plan
        let submission = DesignSubmission(baseVersionID: pinnedBaseID, message: .init(isUser: true, text: message, items: items, settings: settings),
                                          commentIDs: commentIDs, issues: issues, cwd: cwd,
                                          comments: room.designComments.filter { commentIDs.contains($0.id) })
        updated.queuedDesignSubmissions = room.designQueue + [submission]
        do { try saveDesignConversation(updated, room: room) }
        catch { room.designError = error.localizedDescription; return false }
        room.designFiles = []
        room.designFileError = nil
        if room.designRunID != nil {
            steerQueuedDesign(room)
        } else {
            startQueuedDesign(room)
        }
        return true
    }

    func removeQueuedDesign(_ id: UUID, room: CodingPlanRoom) {
        guard !room.designIsSteering, room.designInterruptID == nil else { return }
        var updated = room.plan
        updated.queuedDesignSubmissions?.removeAll { $0.id == id }
        do { try saveDesignConversation(updated, room: room) }
        catch { room.designError = error.localizedDescription }
    }

    private func saveDesignConversation(_ plan: CodingPlan, room: CodingPlanRoom) throws {
        try threadStore.saveCodingPlan(plan, notifying: false)
        room.replacePlanKeepingRevision(plan)
    }

    func interruptAndSendDesign(_ id: UUID, room: CodingPlanRoom) {
        guard room.canSubmitDesign, !room.designIsSteering, room.designInterruptID == nil,
              room.designQueue.contains(where: { $0.id == id }) else { return }
        guard let task = room.designTask else { startQueuedDesign(room, id: id); return }
        room.designInterruptID = id
        room.designSteeringStreamID = nil
        room.designProgress = String(localized: "Stopping current response…")
        task.cancel()
    }

    private func startQueuedDesign(_ room: CodingPlanRoom, id: UUID? = nil) {
        guard room.canRunDesign, !room.designIsSteering,
              let submission = (id == nil ? room.designQueue.first : room.designQueue.first { $0.id == id }) else { return }
        let targetBaseID = submission.baseVersionID ?? room.designVersions.last?.id
        let history = PlanStudioMessage.history(room.plan.designChat)
        let updated = designPlanAfterDelivery(submission, in: room)
        do { try saveDesignConversation(updated, room: room) }
        catch { room.designError = error.localizedDescription; return }

        room.lastDesignReworkRequest = .init(
            baseVersionID: targetBaseID,
            commentIDs: submission.commentIDs,
            issues: submission.issues,
            message: submission.message.text,
            history: history,
            settings: submission.message.settings,
            comments: submission.comments
        )
        let platform = room.resolvedDesignPlatform ?? .iOS
        let run = UUID()
        room.designRunID = run
        let reworking = targetBaseID != nil
        if platform == .web {
            launchWebAgentRun(
                run: run,
                room: room,
                cwd: submission.cwd,
                baseVersionID: targetBaseID,
                reworking: reworking,
                commentIDs: submission.commentIDs,
                issues: submission.issues,
                message: submission.message.text,
                history: history
            )
        } else {
            launchNativeDesignRun(
                run: run,
                room: room,
                cwd: submission.cwd,
                baseVersionID: targetBaseID,
                reworking: reworking,
                commentIDs: submission.commentIDs,
                issues: submission.issues,
                message: submission.message.text,
                history: history
            )
        }
    }

    private func steerQueuedDesign(_ room: CodingPlanRoom) {
        guard let run = room.designRunID, let streamID = room.designSteeringStreamID,
              !room.designIsSteering, room.designInterruptID == nil,
              let submission = room.designQueue.first else { return }
        let latest = room.designVersions.last?.id
        let activeBase = room.lastDesignReworkRequest?.baseVersionID ?? latest
        guard (submission.baseVersionID ?? latest) == activeBase else { return }
        guard let active = room.activeDesignSettings, let selected = submission.message.settings,
              selected.model.key == active.model.key, selected.effort == active.effort, selected.files.isEmpty else { return }
        let backend = backend(for: active.model.provider)
        let prompt = "Apply this follow-up to the current design request. Keep the requested JSON response format.\n\n"
            + submission.feedback(in: room)
        room.designIsSteering = true
        room.designSteerTask = Task {
            let outcome: ACPService.SteeringOutcome
            if let acp = backend as? ACPService {
                outcome = await acp.steer(streamId: streamID, prompt: prompt,
                    message: ChatMessage(id: submission.id, role: .user, content: submission.message.text))
            } else {
                outcome = await backend.steer(streamId: streamID, prompt: prompt) ? .injected : .declined
            }
            room.designIsSteering = false
            room.designSteerTask = nil
            guard outcome != .declined else { return }

            if outcome == .injected, room.designRunID == run {
                room.designSteeredSubmissions.append(submission)
                let current = room.lastDesignReworkRequest
                room.lastDesignReworkRequest = .init(
                    baseVersionID: current?.baseVersionID,
                    commentIDs: (current?.commentIDs ?? []).union(submission.commentIDs),
                    issues: (current?.issues ?? []) + submission.issues,
                    message: [current?.message ?? "", submission.message.text].filter { !$0.isEmpty }.joined(separator: "\n\n"),
                    history: current?.history ?? "",
                    settings: current?.settings ?? room.activeDesignSettings,
                    comments: (current?.comments ?? []) + (submission.comments ?? [])
                )
            }
            var updated = designPlanAfterDelivery(submission, in: room)
            if outcome == .unconfirmed {
                updated.designChat?.append(.init(isUser: false, text: String(localized: "The ACP client didn’t confirm delivery. Check the response before sending this instruction again.")))
            }
            do { try saveDesignConversation(updated, room: room) }
            catch {
                room.replacePlanKeepingRevision(updated)
                room.designError = error.localizedDescription
            }
            if room.designRunID == run { steerQueuedDesign(room) }
        }
    }

    private func designPlanAfterDelivery(_ submission: DesignSubmission, in room: CodingPlanRoom) -> CodingPlan {
        var updated = room.plan
        updated.queuedDesignSubmissions?.removeAll { $0.id == submission.id }
        updated.designChat = (updated.designChat ?? []) + [submission.message]
        return updated
    }

    // MARK: - Native Design Pipeline

    private func launchNativeDesignRun(
        run: UUID,
        room: CodingPlanRoom,
        cwd: String,
        baseVersionID: UUID?,
        reworking: Bool,
        commentIDs: Set<UUID>,
        issues: [DesignIssue],
        message: String = "",
        history: String = ""
    ) {
        let baseVersion = baseVersionID.flatMap { id in room.designVersions.first(where: { $0.id == id }) } ?? room.designVersions.last
        let old = reworking ? baseVersion?.mock : nil
        guard !reworking || old != nil else {
            finishDesignRun(room)
            return
        }
        room.prepareDesignSettings()
        let plan = room.plan
        let platform = room.resolvedDesignPlatform ?? .iOS
        room.designProgress = String(localized: "Writing screen outline…")
        room.designError = nil
        room.designTask = Task {
            defer { if room.designRunID == run { finishDesignRun(room, advanceQueue: !Task.isCancelled) } }
            do {
                let comments = room.lastDesignReworkRequest?.comments ?? room.designComments.filter { commentIDs.contains($0.id) }
                let carried = old.map { DesignMock.carryForward(comments: comments, to: $0) } ?? comments
                var feedback = carried.map { "Screen \($0.screenID), element \($0.nodeID) (\($0.nodeLabel)): \($0.text)" }
                feedback += issues.map { "Screen \($0.screenID ?? ""): \($0.message)" }
                if !message.isEmpty { feedback.append("Request: " + message) }
                let (mock, reply) = try await drawNativeDesign(
                    plan: plan, cwd: cwd, room: room, run: run, old: old, history: history,
                    feedback: feedback.joined(separator: "\n"), redraw: Set(carried.map(\.screenID) + issues.compactMap(\.screenID))
                )
                try Task.checkCancellation()
                guard room.designRunID == run else { return }
                let sent = commentIDs.union(room.designSteeredSubmissions.flatMap(\.commentIDs))
                let version = try threadStore.saveDesignVersion(mock, planID: plan.id, platform: platform, sending: sent)
                let hasConversation = room.lastDesignReworkRequest != nil
                room.lastDesignReworkRequest = nil
                room.didPublishDesign(version)
                room.designComments = try threadStore.designComments(planID: plan.id)
                if hasConversation || reworking || !room.designToolCalls.isEmpty {
                    let published = String(localized: "Published v\(version.number).")
                    let text = [reply, published].filter { !$0.isEmpty }.joined(separator: "\n\n")
                    try appendStudioMessage(.init(isUser: false, text: text, toolCalls: room.designToolCalls), to: \.designChat, room: room)
                }
            } catch {
                if room.designRunID == run && !Task.isCancelled { room.designError = error.localizedDescription }
            }
        }
    }

    private func drawNativeDesign(plan: CodingPlan, cwd: String, room: CodingPlanRoom, run: UUID, old: DesignMock?,
                                  history: String, feedback: String, redraw requested: Set<String>) async throws -> (DesignMock, String) {
        // Screen turns return a single screen. Revisit the outline if new feedback arrived during drawing.
        drawing: while true {
            try Task.checkCancellation()
            room.designProgress = String(localized: "Writing screen outline…")
            var redraw = requested.union(room.designSteeredSubmissions.flatMap { $0.screenIDs(in: room) })
            let notes = feedback + room.designFollowUpFeedback
            let affected = old?.screens.filter { redraw.contains($0.id) } ?? []
            let prompt = old.map { plan.designReworkPrompt(outline: .init($0), feedback: history + notes + "\n" + DesignReply.json(affected)) }
                ?? (plan.designOutlinePrompt + "\n" + history + notes)
            var outline: DesignOutline = try await designReply(prompt, plan: plan, cwd: cwd, room: room, run: run) { text in
                let outline = try DesignReply.decode(DesignOutline.self, from: text)
                try outline.check()
                return outline
            }
            let reply = outline.reply?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            outline.reply = nil
            let followUpCount = room.designSteeredSubmissions.count
            redraw.formUnion(room.designSteeredSubmissions.flatMap { $0.screenIDs(in: room) })
            redraw.formUnion(outline.redrawScreenIDs ?? [])
            var screens: [String: DesignMock.Screen] = [:]
            var used = Set<String>()
            let keys = Set(outline.initialState.keys)
            let unchangedKeys = keys.filter { old?.initialState[$0] == outline.initialState[$0] }
            let unchangedDestinations = Set(outline.screens.filter { old?.screen($0.id)?.name == $0.name }.map(\.id))
            for entry in outline.screens where !redraw.contains(entry.id) {
                guard let prior = old?.screen(entry.id), prior.name == entry.name else { continue }
                var ids = used
                let problems = DesignMock.issues(in: prior, screenIDs: unchangedDestinations, stateKeys: unchangedKeys, visited: &ids)
                if !problems.contains(where: { $0.severity == .error }) { used = ids; screens[entry.id] = prior }
            }
            let pending = outline.screens.filter { screens[$0.id] == nil }
            for (index, entry) in pending.enumerated() {
                try Task.checkCancellation()
                room.designProgress = String(localized: "Drawing screen \(index + 1) of \(pending.count)")
                let prior = old?.screen(entry.id).map(DesignReply.json) ?? ""
                let prompt = plan.designScreenPrompt(entry, outline: outline, feedback: feedback + room.designFollowUpFeedback + "\n" + prior)
                let existingIDs = used
                let screen: DesignMock.Screen = try await designReply(prompt, plan: plan, cwd: cwd, room: room, run: run) { text in
                    let screen = try DesignReply.decode(DesignMock.Screen.self, from: text)
                    guard screen.id == entry.id, screen.name == entry.name else { throw DesignFormatError("Expected screen \(entry.id) named \(entry.name).") }
                    var ids = existingIDs
                    if let error = DesignMock.issues(in: screen, screenIDs: outline.screenIDs, stateKeys: keys, visited: &ids).first(where: { $0.severity == .error }) {
                        throw DesignFormatError(error.message)
                    }
                    return screen
                }
                if room.designSteeredSubmissions.count != followUpCount { continue drawing }
                _ = DesignMock.issues(in: screen, screenIDs: outline.screenIDs, stateKeys: keys, visited: &used)
                screens[entry.id] = screen
            }
            let mock = DesignMock(title: outline.title, startScreenID: outline.startScreenID,
                                  screens: outline.screens.compactMap { screens[$0.id] }, initialState: outline.initialState)
            return (mock, reply)
        }
    }

    func designReply<T>(_ original: String, plan: CodingPlan, cwd: String, room: CodingPlanRoom, run: UUID,
                                validateText: @escaping @Sendable (String) throws -> Void = DesignReply.checkStreamingSize,
                                parse: @MainActor (String) async throws -> T) async throws -> T {
        var prompt = original
        let initialSteerCount = room.designSteeredSubmissions.count
        for attempt in 0...1 {
            try Task.checkCancellation()
            let streamID = UUID()
            do {
                let earlier = room.designToolCalls
                let settings = room.activeDesignSettings
                let images = try await Task.detached(priority: .userInitiated) {
                    try settings?.providerImages() ?? []
                }.value
                let files = (settings?.files ?? []).filter { $0.type != "image" }.map { file in
                    if let text = file.textContent {
                        return Attachment(type: .text, name: file.name, textContent: file.name + "\n" + text)
                    }
                    return Attachment(dto: file)
                }
                let request = buildPromptWithAttachments(prompt, attachments: files)
                let reply = try await planningTurn(model: settings?.model ?? plan.designModel, prompt: request, cwd: cwd,
                                                   effort: settings == nil ? plan.designEffort : settings?.effort, images: images,
                                                   validateText: validateText, streamID: streamID, onSteeringAvailable: { available in
                    guard room.designRunID == run, room.designInterruptID == nil else { return }
                    room.designSteeringStreamID = available ? streamID : nil
                    if available { self.steerQueuedDesign(room) }
                }) { turn in
                    guard room.designRunID == run else { return }
                    room.designToolCalls = earlier + turn.toolCalls
                }
                await finishDesignStream(room, run: run)
                try Task.checkCancellation()
                room.designToolCalls = earlier + reply.toolCalls
                return try await parse(reply.text)
            } catch {
                await finishDesignStream(room, run: run)
                try Task.checkCancellation()
                guard attempt == 0 else { throw error }
                let followUps = room.designSteeredSubmissions.dropFirst(initialSteerCount).map { $0.feedback(in: room) }
                prompt = CodingPlan.designRetryPrompt(([original] + followUps).joined(separator: "\n\n"), error: error)
            }
        }
        throw CancellationError()
    }

    private func finishDesignStream(_ room: CodingPlanRoom, run: UUID) async {
        guard room.designRunID == run else { return }
        room.designSteeringStreamID = nil
        await room.designSteerTask?.value
    }
}

private extension CodingPlanRoom {
    var designFollowUpFeedback: String {
        designSteeredSubmissions.map { "\n\nFollow-up: " + $0.feedback(in: self) }.joined()
    }
}

private extension DesignSubmission {
    func feedback(in room: CodingPlanRoom) -> String {
        let comments = room.designComments.filter { commentIDs.contains($0.id) }
        let notes = comments.map { note in
            let origin = note.webOriginSummary.map { " [\($0)]" } ?? ""
            return "Location \(note.screenID), element \(note.nodeID) (\(note.nodeLabel))\(origin): \(note.text)"
        }
        let findings = issues.map { "Location \($0.screenID ?? ""): \($0.message)" }
        return ([message.text] + notes + findings).filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func screenIDs(in room: CodingPlanRoom) -> [String] {
        room.designComments.filter { commentIDs.contains($0.id) }.map(\.screenID) + issues.compactMap(\.screenID)
    }
}
