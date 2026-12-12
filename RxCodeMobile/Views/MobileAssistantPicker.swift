import RxAgentManagement
import RxCodeCore
import RxCodeSync
import SwiftUI

/// Keep the toolbar stable when unrelated messages stream into the conversation.
struct MobileAssistantPicker: View, Equatable {
    let item: Item
    let onOpen: () -> Void

    struct Item: Identifiable, Equatable {
        let id: UUID
        let name: String
        let symbol: String
        let colorHex: String
        let lookID: String?
        let activity: AgentActivitySnapshot
        let spritePNG: Data?
        let avatarPNG: Data?
        let desktopKey: String
        let model: MobilePetModel?
        let reaction: String?
        let customPoses: [String]?

        init(agent: AgentHubAgent, state: MobileAppState) {
            id = agent.id
            name = agent.profile.displayName
            symbol = agent.profile.symbol
            colorHex = agent.profile.colorHex
            lookID = agent.profile.petLookId
            activity = agent.profile.petLookId == nil ? .init() : state.petActivity(for: agent)
            spritePNG = agent.petSpritePNG
            avatarPNG = agent.avatarPNG
            desktopKey = state.pairedDesktopPubkey
            model = state.petModel(for: agent)
            reaction = state.petReaction(for: agent)
            customPoses = agent.petCustomPoses
        }

        func avatar(size: CGFloat) -> some View {
            MobileAgentAvatar(
                symbol: symbol,
                colorHex: colorHex,
                picture: MobileAgentPictures.image(avatarPNG, agentID: id, host: desktopKey),
                lookID: lookID,
                sprite: MobileAgentPictures.image(spritePNG, agentID: id, host: desktopKey),
                activity: activity,
                size: size, key: .init(provider: "paired", account: desktopKey, id: id.uuidString),
                model: model, reaction: reaction, customPoses: customPoses
            )
            .clipShape(Circle())
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item == rhs.item
    }

    var body: some View {
        MobileAgentTitleButton(name: item.name, onOpen: onOpen) {
            item.avatar(size: 40)
        }
    }
}

struct MobileAgentBackButton: View {
    let onBack: () -> Void

    var body: some View {
        Button("Back to Agents", systemImage: "chevron.backward", action: onBack)
            .labelStyle(.iconOnly)
            .accessibilityIdentifier("assistant-picker")
    }
}

struct MobileAgentTitleButton<Avatar: View>: View {
    let name: String
    let onOpen: () -> Void
    @ViewBuilder let avatar: () -> Avatar

    var body: some View {
        Button {
            MobileHaptics.buttonTap()
            onOpen()
        } label: {
            HStack(spacing: 6) {
                avatar()
                Text(name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Agent settings")
        .accessibilityValue(name)
        .accessibilityIdentifier("agent-actions-menu")
    }
}
