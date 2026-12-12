import AgentManagementUI
import RxAgentManagement
import RxCodeCore
import RxCodeSync
import SwiftUI

enum MobilePetPreset: String, CaseIterable {
    case robot = "rxcode-buddy"
    case dog = "dog-buddy"
    case cat = "cat-buddy"
    case puff = "round-buddy"

    var name: LocalizedStringResource {
        switch self {
        case .robot: "Robot"
        case .dog: "Dog"
        case .cat: "Cat"
        case .puff: "Puff"
        }
    }

    var sheet: UIImage? {
        UIImage(named: "mobile-pet-\(String(describing: self))")
    }
}

/// A paired Mac sends one encrypted asset separately from frequent hub updates.
/// Decode the texture set once and share its CGImages across all eight motions.
struct MobilePetModel: Sendable, Equatable {
    let id: String
    let motions: [String: Live2DPreview]

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    nonisolated init(id: String, data: Data) throws {
        guard data.count <= AgentAttachmentTransfer.maximumSize else { throw AgentAttachmentTransfer.TransferError.tooLarge }
        let files = try PropertyListDecoder().decode([String: Data].self, from: data)
        try Live2DAvatar.validate(files)
        var layers = [String: CGImage]()
        for name in Live2DAvatar.layers {
            guard let texture = files["textures/\(name).png"] else { throw CloudAgentClientError.invalidResponse }
            layers[name] = try Live2DAvatar.previewTexture(texture, pixels: 384)
        }
        var previews = [String: Live2DPreview]()
        for pose in AvatarDesign.presets {
            guard let motion = files["motions/\(pose).motion3.json"] else { throw CloudAgentClientError.invalidResponse }
            previews[pose] = try Live2DPreview(layers: layers, motion: motion)
        }
        self.id = id
        motions = previews
    }
}

extension MobileAppState {
    private func petKey(_ agent: AgentHubAgent) -> String {
        pairedDesktopPubkey + "/" + agent.id.uuidString + "/" + (agent.profile.petLookId ?? "")
    }

    func petReaction(for agent: AgentHubAgent) -> String? {
        petReactions[petKey(agent)]?.pose
    }

    func petModel(for agent: AgentHubAgent) -> MobilePetModel? {
        guard let id = agent.petModelID, id == agent.profile.petLookId else { return nil }
        return petModels[pairedDesktopPubkey + "/" + id]
    }

    func reactToMessage(_ message: ChatMessage, session: String) {
        guard let agent = agentHub.agents.first(where: { $0.primarySessionId == session }),
              agent.profile.petLookId != nil,
              (agent.petReaction?.expiresAt ?? .distantPast) <= Date() else { return }
        petReactions.respond(to: message.content, key: petKey(agent),
                             poses: AvatarPoseDecision.available(extras: agent.petCustomPoses),
                             fallback: message.role == .user ? "thinking" : message.isError ? "surprised" : "happy")
    }

    func synchronizePets(from peer: String) {
        guard isPaired, peer == pairedDesktopPubkey else { return }
        let active = Set(agentHub.agents.compactMap { $0.petModelID }.map { peer + "/" + $0 })
        if !petModels.keys.allSatisfy(active.contains) { petModels = petModels.filter { active.contains($0.key) } }
        for agent in agentHub.agents {
            if receivedLiveAgentHub, let reaction = agent.petReaction, agent.profile.petLookId != nil,
               AvatarPoseDecision.available(extras: agent.petCustomPoses).contains(reaction.pose) {
                petReactions.play(reaction, key: petKey(agent))
            }
            guard let model = agent.petModelID, model == agent.profile.petLookId, !model.isEmpty else { continue }
            let key = peer + "/" + model
            guard petTransfers[key] == nil, petModels[key] == nil else { continue }
            petTransfers[key] = Task { [weak self] in
                guard let self else { return }
                defer { if !Task.isCancelled { petTransfers[key] = nil } }
                let cache = CloudAgentCache.shared
                let account = "paired/" + peer
                if let data = await cache.avatarData(accountID: account, agentId: model, revision: "live2d"),
                   let decoded = try? await Task.detached(priority: .utility, operation: {
                       try MobilePetModel(id: key, data: data)
                   }).value {
                    if !Task.isCancelled && pairedDesktopPubkey == peer && agentHub.agents.contains(where: { $0.petModelID == model }) {
                        petModels[key] = decoded
                    }
                    return
                }
                guard !Task.isCancelled, receivedLiveAgentHub, peer == pairedDesktopPubkey,
                      agentHub.agent(id: agent.id)?.petModelID == model else { return }
                do {
                    let result = try await performAgentRequest(.init(operation: .fetchPetModel, agentID: agent.id, text: model),
                                                               timeout: .seconds(150))
                    guard result.agentID == agent.id, let ref = result.attachment else { return }
                    defer { Task { await AgentAttachmentTransfer.discard(ref) } }
                    let data = try await AgentAttachmentTransfer.download(ref)
                    let decoded = try await Task.detached(priority: .utility) { try MobilePetModel(id: key, data: data) }.value
                    guard !Task.isCancelled, receivedLiveAgentHub, peer == pairedDesktopPubkey,
                          agentHub.agent(id: agent.id)?.petModelID == model else { return }
                    petModels[key] = decoded
                    await cache.saveAvatarData(data, accountID: account, agentId: model, revision: "live2d")
                } catch {
                    // The existing thumbnail remains usable. A later hub refresh retries the transfer.
                }
            }
        }
    }

    func petActivity(for agent: AgentHubAgent) -> AgentActivitySnapshot {
        if let activity = agent.petActivity { return activity }
        let primary = agent.primarySessionId.flatMap { sessionSummary(sessionID: $0) }
        let busy = (primary?.isStreaming ?? agent.isStreaming) || agent.isUsingComputer
            || (sessionListIndex.projects[agent.id]?.activeJobCount ?? 0) > 0
            || (sessionListIndex.projects[agent.profile.subagentProjectId]?.activeJobCount ?? 0) > 0
        return AgentActivitySnapshot(agentId: agent.id, isBusy: busy, jobs: agentHub.jobs)
    }
}

struct MobileAgentAvatar: View {
    var key: AgentKey?
    let symbol: String
    let colorHex: String
    let picture: UIImage?
    var lookID: String?
    var sprite: UIImage?
    var activity = AgentActivitySnapshot()
    var model: MobilePetModel?
    var reaction: String?
    var customPoses: [String]?
    let size: CGFloat

    init(symbol: String, colorHex: String, picture: UIImage?, lookID: String? = nil,
         sprite: UIImage? = nil, activity: AgentActivitySnapshot = .init(), size: CGFloat, key: AgentKey? = nil,
         model: MobilePetModel? = nil, reaction: String? = nil, customPoses: [String]? = nil) {
        self.model = model
        self.reaction = reaction
        self.customPoses = customPoses
        self.key = key
        self.symbol = symbol
        self.colorHex = colorHex
        self.picture = picture
        self.lookID = lookID
        self.sprite = sprite
        self.activity = activity
        self.size = size
    }

    init(profile: AgentProfile, agent: AgentHubAgent?, state: MobileAppState, size: CGFloat) {
        let source = agent.flatMap { $0.profile.petLookId == profile.petLookId ? $0 : nil }
        self.init(symbol: profile.symbol, colorHex: profile.colorHex,
                  picture: MobileAgentPictures.image(source?.avatarPNG, agentID: profile.id, host: state.pairedDesktopPubkey),
                  lookID: profile.petLookId,
                  sprite: MobileAgentPictures.image(source?.petSpritePNG, agentID: profile.id, host: state.pairedDesktopPubkey),
                  activity: agent.map { state.petActivity(for: $0) } ?? .init(), size: size,
                  model: source.flatMap { state.petModel(for: $0) }, reaction: source.flatMap { state.petReaction(for: $0) },
                  customPoses: source?.petCustomPoses)
        key = AgentKey(provider: "paired", account: state.pairedDesktopPubkey, id: profile.id.uuidString)
    }

    var source: AgentAvatarSource { source(previewRow: nil) }

    func source(previewRow: Int?) -> AgentAvatarSource {
        let sheet = lookID.flatMap(MobilePetPreset.init(rawValue:))?.sheet
        let revision = "\(lookID ?? "")-\(sprite?.hash ?? 0)-\(picture?.hash ?? 0)"
        let names = AvatarPoseDecision.available(extras: customPoses)
        let selected = previewRow.flatMap { names.indices.contains($0) ? names[$0] : nil } ?? reaction
        return AgentAvatarSource(key: key ?? .init(provider: "preview", account: "", id: symbol),
                                 revision: revision + "|" + (model?.id ?? "") + "|" + (selected ?? ""), fallback: .symbol(symbol)) { pose in
            if let clip = model?.motions[selected ?? pose.live2DPose] { return .live2D(clip) }
            let row = switch pose {
            case .idle: 0
            case .working: 1
            case .waiting: 2
            case .celebrating: 6
            case .failed: 7
            }
            let columns = sheet == nil ? 3 : 6
            if let cg = (sheet ?? sprite)?.cgImage {
                let rows = sheet == nil ? cg.height * 3 / cg.width : 8
                guard (8...16).contains(rows), sheet != nil || cg.width * rows == cg.height * 3 else { return nil }
                let selectedRow = previewRow ?? selected.flatMap { names.firstIndex(of: $0) } ?? row
                return .atlas(cg, columns: columns, rows: rows, row: (0..<rows).contains(selectedRow) ? selectedRow : row, count: columns,
                              interval: pose == .idle ? 0.24 : 0.12)
            }
            return picture?.cgImage.map(AvatarAsset.portrait)
        }
    }

    var body: some View {
        TimelineView(.explicit([Date.distantPast, activity.expiresAt].compactMap { $0 })) { tick in
            let pose = AvatarPose(rawValue: activity.current(at: max(tick.date, Date())).rawValue) ?? .idle
            AgentManagementUI.AgentAvatarView(avatar: source, activity: pose, size: size, tint: Color(hex: colorHex))
        }
    }
}

extension AgentHubAgent {
    func managedAgent(state: MobileAppState, operations: AgentOperations) -> LocalAgent {
        let avatar = MobileAgentAvatar(profile: profile, agent: self, state: state, size: 44)
        return LocalAgent(name: profile.displayName, avatar: avatar.source, capacities: capacities, operations: operations)
    }
}
