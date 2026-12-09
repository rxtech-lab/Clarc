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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    let symbol: String
    let colorHex: String
    let picture: UIImage?
    var lookID: String?
    var sprite: UIImage?
    var activity = AgentActivitySnapshot()
    let size: CGFloat

    init(symbol: String, colorHex: String, picture: UIImage?, lookID: String? = nil,
         sprite: UIImage? = nil, activity: AgentActivitySnapshot = .init(), size: CGFloat) {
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
    }

    var body: some View {
        Group {
            if let lookID, let preset = MobilePetPreset(rawValue: lookID), let sheet = preset.sheet {
                animation(sheet: sheet, columns: 6)
            } else if let sprite, let cg = sprite.cgImage, cg.width * 8 == cg.height * 3 {
                animation(sheet: sprite, columns: 3)
            } else if let picture {
                Image(uiImage: picture).resizable().scaledToFit()
            } else {
                Image(systemName: symbol)
            }
        }
        .font(.system(size: size * 0.5, weight: .semibold))
        .foregroundStyle(Color(hex: colorHex))
        .frame(width: size, height: size)
        .background(Color(hex: colorHex).opacity(0.16), in: Circle())
        .accessibilityHidden(true)
    }

    private func animation(sheet: UIImage, columns: Int) -> some View {
        TimelineView(.animation(minimumInterval: 0.1, paused: reduceMotion || scenePhase != .active)) { tick in
            let motion = activity.current(at: tick.date)
            let row: Int = switch motion {
            case .idle: 0
            case .working: 1
            case .waiting: 2
            case .celebrating: 6
            case .failed: 7
            }
            let interval = motion == .idle ? 0.24 : 0.12
            let col = reduceMotion ? 0 : Int(tick.date.timeIntervalSince1970 / interval) % columns
            Image(uiImage: sheet).resizable()
                .frame(width: size * CGFloat(columns), height: size * 8)
                .offset(x: -size * CGFloat(col), y: -size * CGFloat(row))
                .frame(width: size, height: size, alignment: .topLeading)
                .clipped()
        }
    }
}
