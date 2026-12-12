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

extension MobileAppState {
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
    let size: CGFloat

    init(symbol: String, colorHex: String, picture: UIImage?, lookID: String? = nil,
         sprite: UIImage? = nil, activity: AgentActivitySnapshot = .init(), size: CGFloat, key: AgentKey? = nil) {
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
                  activity: agent.map { state.petActivity(for: $0) } ?? .init(), size: size)
        key = AgentKey(provider: "paired", account: state.pairedDesktopPubkey, id: profile.id.uuidString)
    }

    var source: AgentAvatarSource {
        let sheet = lookID.flatMap(MobilePetPreset.init(rawValue:))?.sheet
        let revision = "\(lookID ?? "")-\(sprite?.hash ?? 0)-\(picture?.hash ?? 0)"
        return AgentAvatarSource(key: key ?? .init(provider: "preview", account: "", id: symbol),
                                 revision: revision, fallback: .symbol(symbol)) { pose in
            let row = switch pose {
            case .idle: 0
            case .working: 1
            case .waiting: 2
            case .celebrating: 6
            case .failed: 7
            }
            let columns = sheet == nil ? 3 : 6
            if let cg = (sheet ?? sprite)?.cgImage, sheet != nil || cg.width * 8 == cg.height * 3 {
                return .atlas(cg, columns: columns, rows: 8, row: row, count: columns,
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
