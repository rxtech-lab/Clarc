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

    /// The agent asked for a mock UI by adding its block to the plan, so it draws the first version.
    func draftDesignIfRequested(room: CodingPlanRoom, cwd: String) {
        guard room.canRunDesign, !room.skipsDesignDraft, room.designError == nil, room.plan.lastError == nil,
              room.plan.nextStep == nil, room.plan.approvedVersionID == nil, let version = room.plan.versions.last,
              PlanVisualBlock.first(.designStudio, in: version.markdown) != nil else { return }
        loadDesigns(room)
        guard room.loadedDesigns, room.designVersions.isEmpty else { return }
        generateDesign(room: room, cwd: cwd)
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
        room.designTask?.cancel()
        finishDesignRun(room)
    }

    private func finishDesignRun(_ room: CodingPlanRoom) {
        room.designRunID = nil
        room.designTask = nil
        room.designProgress = nil
        room.isDraftingDesign = false
    }

    /// Publishes an empty screen as the next version. Earlier versions stay in the version menu.
    func startDesignFromScratch(room: CodingPlanRoom) throws {
        loadDesigns(room)
        guard room.loadedDesigns, room.canRunDesign else { throw DesignFormatError("Wait for the current turn to finish.") }
        let screen = DesignMock.Screen(id: "screen-1", name: String(localized: "Screen 1"), root: .init(id: "screen-1-root", kind: .vstack))
        let mock = DesignMock(title: String(localized: "Untitled Mock UI"), startScreenID: screen.id, screens: [screen])
        let version = try threadStore.saveDesignVersion(mock, planID: room.plan.id)
        room.skipsDesignDraft = true
        room.designError = nil
        room.didPublishDesign(version)
        room.designComments = try threadStore.designComments(planID: room.plan.id)
        if room.plan.designChat != nil { try updateStudioChat(\.designChat, room: room) { $0 = nil } }
    }

    func generateDesign(room: CodingPlanRoom, cwd: String) {
        startDesign(room: room, cwd: cwd, reworking: false, commentIDs: [], issues: [])
    }

    func reworkDesign(room: CodingPlanRoom, commentIDs: Set<UUID>, issues: [DesignIssue] = [], message: String = "", cwd: String) {
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !commentIDs.isEmpty || !issues.isEmpty || !message.isEmpty, room.canRunDesign, !room.designVersions.isEmpty else { return }
        let history = PlanStudioMessage.history(room.plan.designChat)
        let items = room.designComments.filter { commentIDs.contains($0.id) }
            .map { PlanStudioMessage.Item(id: $0.id, title: $0.nodeLabel, note: $0.text) }
            + issues.map { PlanStudioMessage.Item(id: UUID(), title: $0.message, note: "") }
        do { try appendStudioMessage(.init(isUser: true, text: message, items: items), to: \.designChat, room: room) }
        catch { room.designError = error.localizedDescription; return }
        startDesign(room: room, cwd: cwd, reworking: true, commentIDs: commentIDs, issues: issues, message: message, history: history)
    }

    private func startDesign(room: CodingPlanRoom, cwd: String, reworking: Bool, commentIDs: Set<UUID>, issues: [DesignIssue],
                             message: String = "", history: String = "") {
        guard room.canRunDesign else { return }
        loadDesigns(room)
        guard room.loadedDesigns else { return }
        let old = reworking ? room.designVersions.last?.mock : nil
        guard !reworking || old != nil else { return }
        let plan = room.plan
        let run = UUID()
        room.designRunID = run
        room.designProgress = String(localized: "Writing screen outline…")
        room.designError = nil
        room.designTask = Task {
            defer { if room.designRunID == run { finishDesignRun(room) } }
            do {
                let comments = room.designComments.filter { commentIDs.contains($0.id) }
                let carried = old.map { DesignMock.carryForward(comments: comments, to: $0) } ?? comments
                var redraw = Set(carried.map(\.screenID) + issues.compactMap(\.screenID))
                var feedback = carried.map { "Screen \($0.screenID), element \($0.nodeID) (\($0.nodeLabel)): \($0.text)" }
                feedback += issues.map { "Screen \($0.screenID ?? ""): \($0.message)" }
                if !message.isEmpty { feedback.append("Request: " + message) }
                let notes = feedback.joined(separator: "\n")
                let affected = old?.screens.filter { redraw.contains($0.id) } ?? []
                let prompt = old.map { plan.designReworkPrompt(outline: .init($0), feedback: history + notes + "\n" + DesignReply.json(affected)) }
                    ?? plan.designOutlinePrompt
                var outline: DesignOutline = try await designReply(prompt, plan: plan, cwd: cwd) { text in
                    let outline = try DesignReply.decode(DesignOutline.self, from: text)
                    try outline.check()
                    return outline
                }
                let reply = outline.reply?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                outline.reply = nil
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
                    let prompt = plan.designScreenPrompt(entry, outline: outline, feedback: notes + "\n" + prior)
                    let existingIDs = used
                    let screen: DesignMock.Screen = try await designReply(prompt, plan: plan, cwd: cwd) { text in
                        let screen = try DesignReply.decode(DesignMock.Screen.self, from: text)
                        guard screen.id == entry.id, screen.name == entry.name else { throw DesignFormatError("Expected screen \(entry.id) named \(entry.name).") }
                        var ids = existingIDs
                        if let error = DesignMock.issues(in: screen, screenIDs: outline.screenIDs, stateKeys: keys, visited: &ids).first(where: { $0.severity == .error }) {
                            throw DesignFormatError(error.message)
                        }
                        return screen
                    }
                    _ = DesignMock.issues(in: screen, screenIDs: outline.screenIDs, stateKeys: keys, visited: &used)
                    screens[entry.id] = screen
                }
                try Task.checkCancellation()
                guard room.designRunID == run else { return }
                let mock = DesignMock(title: outline.title, startScreenID: outline.startScreenID,
                                      screens: outline.screens.compactMap { screens[$0.id] }, initialState: outline.initialState)
                let version = try threadStore.saveDesignVersion(mock, planID: plan.id, sending: commentIDs)
                room.didPublishDesign(version)
                room.designComments = try threadStore.designComments(planID: plan.id)
                if reworking {
                    let published = String(localized: "Published v\(version.number).")
                    let text = [reply, published].filter { !$0.isEmpty }.joined(separator: "\n\n")
                    try appendStudioMessage(.init(isUser: false, text: text), to: \.designChat, room: room)
                }
            } catch {
                if room.designRunID == run && !Task.isCancelled { room.designError = error.localizedDescription }
            }
        }
    }

    private func designReply<T>(_ original: String, plan: CodingPlan, cwd: String, parse: (String) throws -> T) async throws -> T {
        var prompt = original
        for attempt in 0...1 {
            try Task.checkCancellation()
            do {
                let reply = try await planningTurn(model: plan.configuration.host, prompt: prompt, cwd: cwd,
                                                   validateText: DesignReply.checkStreamingSize)
                return try parse(reply.text)
            } catch {
                try Task.checkCancellation()
                guard attempt == 0 else { throw error }
                prompt = CodingPlan.designRetryPrompt(original, error: error)
            }
        }
        throw CancellationError()
    }
}

