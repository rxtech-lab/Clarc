import AVFoundation
import Foundation
import RxCodeCore

nonisolated struct PlanStoryboardScene: Codable, Equatable, Identifiable, Sendable {
    enum Medium: String, Codable { case image, video }
    var id = UUID()
    var prompt: String
    var image: URL
    var video: URL?
    var medium: Medium = .image
    var selectedFile: URL? { medium == .image ? image : video }
}

extension AppState {
    /// Draws one picture or clip. Tests supply their own.
    typealias StoryboardArtist = (PlanStoryboardScene.Medium, String) async throws -> URL

    func saveStoryboard(_ scenes: [PlanStoryboardScene], versionID: UUID, room: CodingPlanRoom, rendered: Bool = false) throws {
        try updateStoryboard(versionID: versionID, room: room) { version in
            version.storyboard = scenes
            if rendered { version.pendingStoryboardPrompts = nil }
        }
    }

    private func updateStoryboard(versionID: UUID, room: CodingPlanRoom, _ change: (inout CodingPlan.Version) -> Void) throws {
        var plan = room.plan
        guard plan.approvedVersionID == nil, !room.isHandingOff,
              codingPlanRooms[plan.id] === room,
              let index = plan.versions.firstIndex(where: { $0.id == versionID }) else {
            throw PlanningTurnError(message: "Reopen the original debate to edit this storyboard.")
        }
        change(&plan.versions[index])
        try threadStore.saveCodingPlan(plan)
        room.plan = plan
    }

    // MARK: Drafting

    func generateStoryboard(room: CodingPlanRoom, version: CodingPlan.Version, cwd: String,
                            drawSheet: ((String) async throws -> URL)? = nil) async throws {
        guard room.storyboardProgress == nil else {
            throw PlanningTurnError(message: "Another storyboard operation is in progress. Try again when it finishes.")
        }
        room.storyboardProgress = "Planning four scenes…"
        defer { room.storyboardProgress = nil }
        let prompts: [String]
        if let requested = version.pendingStoryboardPrompts, !requested.isEmpty { prompts = requested }
        else { prompts = try await storyboardDescriptions(room: room, version: version, cwd: cwd) }
        try await drawStoryboard(prompts, room: room, version: version, drawSheet: drawSheet)
    }

    private func drawStoryboard(_ prompts: [String], room: CodingPlanRoom, version: CodingPlan.Version,
                                drawSheet: ((String) async throws -> URL)?) async throws {
        room.storyboardProgress = "Drawing four scenes…"
        let positions = ["Top left", "Top right", "Bottom left", "Bottom right"]
        let layout = zip(positions, prompts).map { "\($0): \($1)" }.joined(separator: "\n")
        let draw = drawSheet ?? { try await self.storyboardMedia(.image, prompt: $0, room: room) }
        let media = try await draw("Draw one edge-to-edge 2×2 contact sheet. Four equal rectangular panels, no gutters, labels or borders.\n" + layout)
        let files = try await CodingPlanImages.splitSheet(path: media.path, planID: room.plan.id)
        try Task.checkCancellation()
        guard room.plan.versions.first(where: { $0.id == version.id })?.pendingStoryboardPrompts == version.pendingStoryboardPrompts else {
            throw PlanningTurnError(message: "The storyboard request changed during generation. Render the latest request.")
        }
        try saveStoryboard(zip(prompts, files).map { .init(prompt: $0, image: $1) }, versionID: version.id, room: room, rendered: true)
    }

    /// Draws the agent's draft in the background. The preview shows progress and any error.
    func draftStoryboard(room: CodingPlanRoom, versionID: UUID, cwd: String) {
        guard let version = room.plan.versions.first(where: { $0.id == versionID }) else { return }
        runStoryboard(room) { try await self.generateStoryboard(room: room, version: version, cwd: cwd) }
    }

    func runStoryboard(_ room: CodingPlanRoom, _ operation: @escaping @MainActor () async throws -> Void) {
        guard room.storyboardProgress == nil, room.storyboardTask == nil else { return }
        room.storyboardError = nil
        room.storyboardTask = Task {
            defer { room.storyboardTask = nil }
            do { try await operation() }
            catch { if !Task.isCancelled { room.storyboardError = error.localizedDescription } }
        }
    }

    /// Clears the scenes and the conversation. The unchanged block in the plan keeps the storyboard
    /// empty until the user describes one or asks the agent for a draft.
    func startStoryboardFromScratch(room: CodingPlanRoom, versionID: UUID) throws {
        guard room.storyboardProgress == nil else {
            throw PlanningTurnError(message: "Another storyboard operation is in progress. Try again when it finishes.")
        }
        try updateStoryboard(versionID: versionID, room: room) { version in
            version.storyboard = nil
            version.pendingStoryboardPrompts = nil
        }
        room.storyboardRefinements = []
        room.storyboardError = nil
        if room.plan.storyboardChat != nil { try updateStudioChat(\.storyboardChat, room: room) { $0 = nil } }
    }

    private func storyboardDescriptions(room: CodingPlanRoom, version: CodingPlan.Version, cwd: String) async throws -> [String] {
        let prompt = """
        Describe four consecutive scenes illustrating the user experience in this plan. Each description must stand alone as a visual generation prompt, including the action and the setting. Keep the style consistent. Return only a JSON array of four nonempty strings. Leave project files unchanged.

        \(version.markdown)
        """
        let reply = try await planningTurn(model: room.plan.configuration.host, prompt: prompt, cwd: cwd)
        guard let prompts = try? JSONDecoder().decode([String].self, from: Self.storyboardJSON(in: reply.text)),
              prompts.count == 4, prompts.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw PlanningTurnError(message: "The planner did not return four scene descriptions. Try generating the storyboard again.")
        }
        return prompts
    }

    private static func storyboardJSON(in reply: String) -> Data {
        let lines = reply.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines)
        return Data(lines.filter { !$0.hasPrefix("```") }.joined(separator: "\n").utf8)
    }

    // MARK: Refining

    nonisolated private struct Refinement: Decodable {
        nonisolated struct Scene: Decodable {
            let scene: Int
            let prompt: String
        }
        let reply: String
        let scenes: [Scene]
    }

    /// Sends the queued scene comments and the message to the plan's host, then redraws the scenes it rewrites.
    func refineStoryboard(room: CodingPlanRoom, versionID: UUID, message: String, cwd: String, draw: StoryboardArtist? = nil) {
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let scenes = room.plan.versions.first { $0.id == versionID }?.storyboard ?? []
        let queued = room.storyboardRefinements.compactMap { item in
            scenes.firstIndex { $0.id == item.id }.map { (item, $0) }
        }
        guard !message.isEmpty || !queued.isEmpty, room.canContinuePlan else { return }
        runStoryboard(room) {
            let history = PlanStudioMessage.history(room.plan.storyboardChat)
            let items = queued.map { item, index in
                PlanStudioMessage.Item(id: item.id, title: String(localized: "Scene \(index + 1)"),
                                       note: Self.storyboardNote(item, scene: scenes[index]))
            }
            try self.appendStudioMessage(.init(isUser: true, text: message, items: items), to: \.storyboardChat, room: room)
            room.storyboardProgress = "Reading your comments…"
            defer { room.storyboardProgress = nil }
            let reply = try await self.applyStoryboardRefinement(
                room: room, versionID: versionID, refinements: queued.map(\.0),
                request: ([message] + items.map(\.instruction)).filter { !$0.isEmpty }.joined(separator: "\n"),
                history: history, cwd: cwd, draw: draw)
            let sent = Set(queued.map { $0.0.id })
            room.storyboardRefinements.removeAll { sent.contains($0.id) }
            try self.appendStudioMessage(.init(isUser: false, text: reply), to: \.storyboardChat, room: room)
        }
    }

    static func storyboardNote(_ item: StoryboardRefinement, scene: PlanStoryboardScene) -> String {
        guard item.medium != scene.medium else { return item.note }
        let change = item.medium == .video ? String(localized: "Switch to video.") : String(localized: "Switch to an image.")
        return item.note.isEmpty ? change : change + " " + item.note
    }

    private func applyStoryboardRefinement(
        room: CodingPlanRoom, versionID: UUID, refinements: [StoryboardRefinement], request: String,
        history: String, cwd: String, draw: StoryboardArtist?
    ) async throws -> String {
        guard var version = room.plan.versions.first(where: { $0.id == versionID }) else { throw CancellationError() }
        let scenes = version.storyboard ?? []
        let current = scenes.isEmpty
            ? "The storyboard is empty. Return all four scenes, following the user's request first and the plan second."
            : "Current scenes:\n" + scenes.enumerated().map { "\($0 + 1). [\($1.medium.rawValue)] \($1.prompt)" }.joined(separator: "\n")
        let prompt = """
        You are refining a four-scene storyboard for the plan below. Return only one JSON object:
        {"reply":"One or two sentences telling the user what you changed, or answering them","scenes":[{"scene":1,"prompt":"The complete new visual description"}]}
        List only the scenes that need redrawing, numbered 1 to 4. Return an empty scenes array when nothing needs redrawing. Each prompt stands alone, including the action, the setting and the art style. Keep characters, setting and style consistent with the other scenes. RxCode handles switches between image and video. Leave project files unchanged.

        \(current)
        \(history)
        User's request:
        \(request)

        Plan:
        \(version.markdown)
        """
        let answer = try await planningTurn(model: room.plan.configuration.host, prompt: prompt, cwd: cwd)
        try Task.checkCancellation()
        guard let change = try? JSONDecoder().decode(Refinement.self, from: Self.storyboardJSON(in: answer.text)),
              Set(change.scenes.map(\.scene)).count == change.scenes.count,
              change.scenes.allSatisfy({ (1...4).contains($0.scene) && !$0.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw PlanningTurnError(message: "The agent's storyboard changes could not be read. Send your request again.")
        }
        if scenes.isEmpty {
            guard !change.scenes.isEmpty else { return change.reply }
            let prompts = change.scenes.sorted { $0.scene < $1.scene }.map(\.prompt)
            guard prompts.count == 4 else {
                throw PlanningTurnError(message: "The agent did not describe all four scenes. Send your request again.")
            }
            version.pendingStoryboardPrompts = prompts
            try updateStoryboard(versionID: versionID, room: room) { $0.pendingStoryboardPrompts = prompts }
            try await drawStoryboard(prompts, room: room, version: version, drawSheet: draw.map { draw in { try await draw(.image, $0) } })
            return change.reply
        }
        let prompts = Dictionary(uniqueKeysWithValues: change.scenes.map { ($0.scene - 1, $0.prompt) })
        for (index, scene) in scenes.enumerated() {
            let medium = refinements.first { $0.id == scene.id }?.medium ?? scene.medium
            guard prompts[index] != nil || medium != scene.medium else { continue }
            var updated = scene
            updated.medium = medium
            // The still doubles as a clip's thumbnail, so a rewritten scene needs both.
            if let prompt = prompts[index] {
                updated.prompt = prompt
                room.storyboardProgress = "Drawing scene \(index + 1)…"
                try await renderStoryboard(.image, of: &updated, room: room, draw: draw)
            }
            if medium == .video, updated.video == nil || prompts[index] != nil {
                room.storyboardProgress = "Generating clip for scene \(index + 1)…"
                try await renderStoryboard(.video, of: &updated, room: room, draw: draw)
            }
            try replaceStoryboardScene(scene, with: updated, versionID: versionID, room: room)
        }
        return change.reply
    }

    func regenerateStoryboardScene(_ scene: PlanStoryboardScene, room: CodingPlanRoom, versionID: UUID) async throws {
        guard room.storyboardProgress == nil else { return }
        room.storyboardProgress = scene.medium == .image ? "Drawing scene…" : "Generating clip…"
        defer { room.storyboardProgress = nil }
        var updated = scene
        try await renderStoryboard(scene.medium, of: &updated, room: room, draw: nil)
        try replaceStoryboardScene(scene, with: updated, versionID: versionID, room: room)
    }

    private func renderStoryboard(_ medium: PlanStoryboardScene.Medium, of scene: inout PlanStoryboardScene,
                                  room: CodingPlanRoom, draw: StoryboardArtist?) async throws {
        let media = if let draw { try await draw(medium, scene.prompt) }
            else { try await storyboardMedia(medium, prompt: scene.prompt, room: room) }
        try Task.checkCancellation()
        switch medium {
        case .image: scene.image = try await CodingPlanImages.save(path: media.path, planID: room.plan.id)
        case .video: scene.video = media
        }
    }

    /// A debate turn can save a new plan version while a scene is drawing. Later versions that still show the old scene get the new one too.
    private func replaceStoryboardScene(_ scene: PlanStoryboardScene, with updated: PlanStoryboardScene,
                                        versionID: UUID, room: CodingPlanRoom) throws {
        guard let base = room.plan.versions.firstIndex(where: { $0.id == versionID }),
              let target = room.plan.versions[base].storyboard?.firstIndex(where: { $0.id == scene.id }) else { return }
        let later = room.plan.versions[(base + 1)...].filter { $0.storyboard?.contains(scene) == true }.map(\.id)
        try updateStoryboard(versionID: versionID, room: room) { $0.storyboard?[target] = updated }
        for id in later {
            try updateStoryboard(versionID: id, room: room) { version in
                if let index = version.storyboard?.firstIndex(of: scene) { version.storyboard?[index] = updated }
            }
        }
    }

    private func storyboardMedia(_ medium: PlanStoryboardScene.Medium, prompt: String, room: CodingPlanRoom) async throws -> URL {
        let session = room.plan.id.uuidString
        let media = try await handleMediaTool(name: "ide__generate_media",
            arguments: .object(["kind": .string(medium.rawValue), "prompt": .string(prompt)]), sessionKey: session)
        if let path = media["savedPath"]?.stringValue {
            let url = URL(fileURLWithPath: path)
            if medium == .image { return url }
            return try await Self.storeStoryboardVideo(url, planID: room.plan.id, ext: url.pathExtension)
        }
        guard medium == .video, let job = media["job_id"]?.stringValue else {
            throw PlanningTurnError(message: "The provider returned no storyboard media.")
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1800))
        while clock.now < deadline {
            try await Task.sleep(for: .seconds(3))
            let status = try await handleMediaTool(name: "ide__generate_media",
                arguments: .object(["kind": .string("video"), "job_id": .string(job)]), sessionKey: session)
            switch status["status"]?.stringValue {
            case "submitting", "running", "queued", "pending": continue
            case "succeeded":
                let link = status["result_url"]?.stringValue ?? status["result_urls"]?.arrayValue?.first?.stringValue
                guard let link, let url = URL(string: link), url.scheme == "https" else {
                    throw PlanningTurnError(message: "The video provider returned no download link.")
                }
                room.storyboardProgress = "Downloading clip…"
                let (file, response) = try await URLSession.shared.download(from: url)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw PlanningTurnError(message: "The clip download failed.")
                }
                return try await Self.storeStoryboardVideo(file, planID: room.plan.id, ext: "mp4")
            default: throw PlanningTurnError(message: status["error"]?["message"]?.stringValue ?? "The video job did not finish.")
            }
        }
        throw PlanningTurnError(message: "The video provider took too long to finish.")
    }

    @concurrent private static func storeStoryboardVideo(_ source: URL, planID: UUID, ext: String) async throws -> URL {
        let directory = CodingPlanImages.directory(for: planID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: UUID().uuidString).appendingPathExtension(ext.isEmpty ? "mp4" : ext)
        try FileManager.default.copyItem(at: source, to: url)
        do {
            guard try await !AVURLAsset(url: url).loadTracks(withMediaType: .video).isEmpty else {
                throw PlanningTurnError(message: "The provider returned an unreadable video.")
            }
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}
