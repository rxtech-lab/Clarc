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

    func generateDesign(room: CodingPlanRoom, cwd: String) {
        startDesign(room: room, cwd: cwd, reworking: false, commentIDs: [], issues: [])
    }

    func reworkDesign(room: CodingPlanRoom, commentIDs: Set<UUID>, issues: [DesignIssue] = [], cwd: String) {
        guard !commentIDs.isEmpty || !issues.isEmpty else { return }
        startDesign(room: room, cwd: cwd, reworking: true, commentIDs: commentIDs, issues: issues)
    }

    private func startDesign(room: CodingPlanRoom, cwd: String, reworking: Bool, commentIDs: Set<UUID>, issues: [DesignIssue]) {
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
            defer {
                if room.designRunID == run {
                    room.designRunID = nil
                    room.designTask = nil
                    room.designProgress = nil
                }
            }
            do {
                let comments = room.designComments.filter { commentIDs.contains($0.id) }
                let carried = old.map { DesignMock.carryForward(comments: comments, to: $0) } ?? comments
                var redraw = Set(carried.map(\.screenID) + issues.compactMap(\.screenID))
                var feedback = carried.map { "Screen \($0.screenID), element \($0.nodeID) (\($0.nodeLabel)): \($0.text)" }
                feedback += issues.map { "Screen \($0.screenID ?? ""): \($0.message)" }
                let notes = feedback.joined(separator: "\n")
                let affected = old?.screens.filter { redraw.contains($0.id) } ?? []
                let prompt = old.map { plan.designReworkPrompt(outline: .init($0), feedback: notes + "\n" + DesignReply.json(affected)) }
                    ?? plan.designOutlinePrompt
                let outline: DesignOutline = try await designReply(prompt, plan: plan, cwd: cwd) { text in
                    let outline = try DesignReply.decode(DesignOutline.self, from: text)
                    try outline.check()
                    return outline
                }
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

