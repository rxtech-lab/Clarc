import Foundation
import RxCodeCore
import RxCodeSync

/// Keep the full draft on the Mac. Only the compact preview crosses the paired connection.
@MainActor
final class PhoneAvatarStudio {
    let id: UUID
    let workspaceID: String
    let agentID: UUID
    private var session = PetLookCreationSession()
    private var turn: Task<Void, Never>?
    var expiry: Task<Void, Never>?
    private var completed: PetLook?
    private var preview: Data?
    private var failure: String?
    private var imageModels: [String: MediaGenerationSelection] = [:]

    init(id: UUID, workspaceID: String, agentID: UUID) {
        self.id = id
        self.workspaceID = workspaceID
        self.agentID = agentID
    }

    func close() {
        expiry?.cancel()
        stop()
    }

    private func stop() {
        turn?.cancel()
        turn = nil
        session.close()
    }

    func perform(_ action: AgentRequestPayload.AvatarCommand, request: AgentRequestPayload,
                 state: AppState) async throws -> AgentResultPayload {
        var result = AgentResultPayload(clientRequestID: request.clientRequestID, ok: true, agentID: agentID)
        switch action {
        case .imageModels:
            var labels: [String: String] = [:]
            func add(_ selection: MediaGenerationSelection, _ label: String) {
                imageModels[selection.key] = selection
                labels[selection.key] = label
            }
            add(.codex, "Codex Image Generation")
            for model in state.localModels.installed where MediaGenerationKind.image.supports(model) {
                add(.init(provider: .local, model: model.id), "Local · " + model.displayName)
            }
            if state.rxAuth.isAuthenticated {
                do {
                    let models = try await FlowcyMediaClient(auth: state.rxAuth).allModels(capability: "image")
                    for model in models where model.labels.contains("image") {
                        add(.init(provider: .flowcy, model: model.modelId), "Flowcy · " + model.alias)
                    }
                } catch {
                    result.avatarCatalogError = error.localizedDescription
                }
            }
            result.avatarImageModels = labels
        case .resume(let referenceID):
            if let referenceID {
                result.avatarCustomPoses = PetController.shared.looks.looks.first { $0.id == referenceID }?.customPoses
            }
            if turn != nil || session.design != nil || completed != nil || failure != nil {
                return try await perform(.status, request: request, state: state)
            }
        case .approve(let id):
            guard turn == nil, session.design?.id == id else {
                throw AgentHubError.sendFailed("Review the latest avatar design before continuing.")
            }
            failure = nil
            turn = Task { [session] in
                defer { if !Task.isCancelled { turn = nil } }
                await session.approveDesign(id)
                guard !Task.isCancelled else { return }
                await finish(session, referenceID: nil)
            }
            result.avatarProgress = session.design?.format == "live2d" ? "Preparing Live2D model…" : "Preparing poses…"
        case .design(let prompt, let referenceID, _, _, _), .generate(let prompt, let referenceID):
            guard turn == nil, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentHubError.sendFailed("Wait for the current turn and enter a description.")
            }
            let base = referenceID.flatMap { id in
                completed?.id == id ? completed : PetController.shared.looks.looks.first { $0.id == id }
            }
            guard referenceID == nil || base != nil else {
                throw AgentHubError.sendFailed("The reference look is no longer available.")
            }
            session.close()
            session = PetLookCreationSession(base: base)
            if let key = request.avatarDesignerKey {
                guard let model = state.availableAgentModelSections().flatMap({ $0.models }).first(where: { $0.key == key }) else {
                    throw AgentHubError.sendFailed("The selected designer is unavailable on this Mac.")
                }
                session.chatAgent = TaskAgentConfig(provider: model.provider, model: model.id)
            }
            if let key = request.avatarImageKey {
                guard let selection = imageModels[key] else {
                    throw AgentHubError.sendFailed("Reopen Generation Models to refresh the image catalog.")
                }
                session.imageSelection = selection
            }
            failure = nil
            turn = Task { [session] in
                defer { if !Task.isCancelled { turn = nil } }
                guard !Task.isCancelled else { return }
                if case .design(_, _, let images, let poses, let single) = action {
                    await session.createDesign(prompt: prompt, images: images, extras: poses, refine: referenceID != nil, single: single, live2D: request.avatarFormat == "live2d")
                    if !Task.isCancelled { failure = session.error }
                } else {
                    // Preserve the original protocol for older paired clients.
                    await session.send(prompt, controller: .shared)
                    if !Task.isCancelled { await finish(session, referenceID: referenceID) }
                }
            }
            result.avatarProgress = "Starting on Mac…"
        case .status:
            if turn != nil {
                result.avatarProgress = session.status
            } else if let failure {
                throw AgentHubError.sendFailed(failure)
            } else if let design = session.design {
                result.avatarDesign = design
                result.avatarCustomPoses = session.draft?.customPoses ?? design.poses.filter { $0.hasPrefix("custom-") }
            } else if let preview, let draft = completed {
                result.avatarCustomPoses = draft.customPoses
                result.avatarLookID = draft.id
                result.avatarSpritePNG = preview
            } else {
                throw AgentHubError.sendFailed("No draft is available.")
            }
        case .save(let lookID):
            guard turn == nil, let draft = completed, draft.id == lookID else {
                throw AgentHubError.sendFailed("The preview has changed. Review the new draft before saving.")
            }
            try PetController.shared.looks.save(draft, selectForDesktop: false)
            result.avatarLookID = draft.id
        case .stop:
            stop()
        case .close:
            close()
        }
        return result
    }

    private func finish(_ session: PetLookCreationSession, referenceID: String?) async {
        guard session.error == nil, let draft = session.draft, draft.id != referenceID else {
            failure = session.error ?? "The designer returned no new draft. Try a more specific prompt."
            return
        }
        let character = draft.character
        let frames = await Task.detached(priority: .utility) {
            PetLookThumbnail.frames(character, animated: true)
        }.value
        guard !Task.isCancelled else { return }
        guard let frames, let sprite = PetLookThumbnail.spritePNG(frames: frames, character: character) else {
            failure = "Could not prepare the avatar preview."
            return
        }
        preview = sprite
        completed = draft
    }
}

extension AppState {
    func handleAvatarStudio(_ request: AgentRequestPayload, from peer: String) async throws -> AgentResultPayload {
        guard let action = request.avatarCommand, let id = request.avatarSessionID, let agentID = request.agentID else {
            throw AgentHubError.sendFailed("Invalid Avatar Studio request.")
        }
        let opensSession: Bool
        switch action {
        case .generate, .design, .resume, .imageModels: opensSession = true
        default: opensSession = false
        }
        let key = peer + "/" + agentID.uuidString
        if opensSession, phoneAvatarStudios[key]?.id != id {
            phoneAvatarStudios[key]?.close()
            phoneAvatarStudios[key] = PhoneAvatarStudio(id: id, workspaceID: activeWorkspace.id, agentID: agentID)
        }
        guard let studio = phoneAvatarStudios[key], studio.id == id,
              studio.workspaceID == activeWorkspace.id, studio.agentID == agentID else {
            throw AgentHubError.sendFailed("This Avatar Studio session expired. Reopen it and try again.")
        }
        studio.expiry?.cancel()
        if case .close = action {
            phoneAvatarStudios[key] = nil
        } else {
            studio.expiry = Task { [weak self, weak studio] in
                do { try await Task.sleep(for: .seconds(900)) } catch { return }
                guard let studio, self?.phoneAvatarStudios[key] === studio else { return }
                studio.close()
                self?.phoneAvatarStudios[key] = nil
            }
        }
        return try await studio.perform(action, request: request, state: self)
    }
}
