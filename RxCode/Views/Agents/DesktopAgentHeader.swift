import AgentManagementUI
import RxAgentManagement
import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// Direct chats share one navigation surface. Group conversations have a separate membership menu.
struct DesktopAgentHeader<Badge: View>: View {
    let agent: any AgentInterface
    @Binding var sidebarVisible: Bool
    let subtitle: String?
    let pose: AvatarPose
    let tint: Color
    var status: Color?
    var selection: AgentCapacity? = .chat
    var showsMemorySettings = false
    var reconnecting = false
    var count: (AgentCapacity) -> Int = { _ in 0 }
    @ViewBuilder let badge: () -> Badge

    var body: some View {
        AgentPageHeader(sidebarVisible: $sidebarVisible) {
            HStack(spacing: 10) {
                AgentEditAvatar(agent, size: 40, pose: pose, tint: tint, status: status)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(agent.name)
                            .font(.system(size: ClaudeTheme.size(15), weight: .semibold))
                            .foregroundStyle(ClaudeTheme.textPrimary)
                            .lineLimit(1)
                        badge()
                    }
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: ClaudeTheme.size(11)))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                            .lineLimit(1)
                    }
                }
            }
        } trailing: {
            HStack(spacing: 6) {
                if reconnecting {
                    Label("Reconnecting…", systemImage: "arrow.trianglehead.clockwise").font(.caption)
                }
                if agent.supports(.voiceChat) {
                    Button("Voice Chat", systemImage: "phone", action: agent.startVoiceChat)
                        .disabled(!agent.enabled(.voiceChat))
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("agent-voice-call")
                }
                if pose == .working && agent.supports(.stop) {
                    Button("Stop", systemImage: "stop.circle", action: agent.stopExchange)
                        .disabled(!agent.enabled(.stop))
                }
                let sections: [AgentSection] = [.agent, .resources, .conversation, .management]
                if sections.contains(where: { !agent.actions(in: $0).isEmpty }) {
                    Menu {
                        AgentActionList(agent, sections: [.agent])
                        if showsMemorySettings && agent.supports(.memory) { AgentMemorySettingsLink() }
                        AgentActionList(agent, sections: [.resources, .conversation, .management])
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("Agent actions")
                }
            }
            .buttonStyle(.borderless)
            .font(.system(size: ClaudeTheme.size(14)))
            .foregroundStyle(ClaudeTheme.textSecondary)
        }
        if agent.actions(in: .workspace).contains(where: { $0 != .chat }) {
            ClaudeThemeDivider()
            ViewThatFits(in: .horizontal) {
                tabs
                ScrollView(.horizontal) { tabs }
            }
        }
    }

    private var tabs: some View {
        HStack(spacing: 4) {
            ForEach(agent.actions(in: .workspace)) { feature in
                if feature == .events { Spacer(minLength: 0) }
                Button { agent.perform(feature) } label: {
                    tabLabel(LocalizedStringKey(feature.presentation.title),
                             systemImage: feature.presentation.symbol, count: count(feature))
                        .fontWeight(selection == feature ? .semibold : .regular)
                        .foregroundStyle(selection == feature ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
                        .background(Capsule().fill(selection == feature ? ClaudeTheme.surfaceSecondary : .clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!agent.enabled(feature))
                .accessibilityIdentifier("agent-\(feature.rawValue)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tabLabel(_ title: LocalizedStringKey, systemImage: String, count: Int) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
            Text(title)
            if count > 0 {
                Text("\(count)")
                    .font(.system(size: ClaudeTheme.size(10), weight: .semibold).monospacedDigit())
                    .padding(.horizontal, 5)
                    .background(Capsule().fill(ClaudeTheme.accent.opacity(0.18)))
            }
        }
        .font(.system(size: ClaudeTheme.size(12)))
        .lineLimit(1)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(minWidth: 64)
        .fixedSize(horizontal: true, vertical: false)
    }

}
