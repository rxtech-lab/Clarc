import AgentManagementUI
import RxAgentManagement
import RxCodeCore
import SwiftUI

extension AgentActivity {
    var avatarPose: AvatarPose { AvatarPose(rawValue: rawValue) ?? .idle }

    var avatarStatus: Color? {
        switch self {
        case .idle: nil
        case .working: ClaudeTheme.statusRunning
        case .waiting: ClaudeTheme.statusWarning
        case .celebrating: ClaudeTheme.statusSuccess
        case .failed: ClaudeTheme.statusError
        }
    }
}

@MainActor
extension AgentProfile {
    func managedAgent(operations: AgentOperations? = nil) -> LocalAgent {
        let look = PetController.shared.looks.looks.first { $0.id == petLookId }
        let character = look?.character
        let reaction = look.flatMap { PetController.shared.reaction(for: self, look: $0)?.pose }
        let names = AvatarPoseDecision.available(extras: look?.customPoses)
        let key = AgentKey(provider: "local", account: "mac", id: id.uuidString)
        let appearance = AvatarAppearance(
            hue: character?.lookHue ?? 0, saturation: character?.lookSaturation ?? 1,
            accessory: character.flatMap { $0.lookAccessory == "none" ? nil : $0.lookAccessory + ".fill" }
        )
        let source = AgentAvatarSource(key: key, revision: (character?.id ?? symbol) + "|" + (reaction ?? ""),
                                       fallback: .symbol(symbol), appearance: appearance) { pose in
            guard let character else { return nil }
            if let folder = look?.live2DFolder,
               let preview = try? await Task.detached(operation: {
                   try PetLookStore.previewModel(at: folder, pose: reaction ?? pose.live2DPose)
               }).value { return .live2D(preview) }
            let atlas = await Task.detached { PetSpriteCache.shared.atlas(for: character) }.value
            let defaultRow = switch pose {
            case .idle: 0
            case .working: 1
            case .waiting: 2
            case .celebrating: 6
            case .failed: 7
            }
            let row = reaction.flatMap { names.firstIndex(of: $0) } ?? defaultRow
            guard let atlas, let frames = atlas.frames.indices.contains(row) ? atlas.frames[row] : atlas.frames.first,
                  !frames.isEmpty else { return nil }
            return .frames(frames, interval: character.spriteFrameDuration ?? (pose == .idle ? 0.24 : 0.12))
        }
        return LocalAgent(name: displayName, avatar: source, operations: operations ?? .init())
    }

    func editableAgent(_ edit: @escaping () -> Void) -> LocalAgent {
        var ops = AgentOperations()
        ops.register(.editAgent) { edit() }
        return managedAgent(operations: ops)
    }
}

struct AgentAvatarView: View {
    let agent: AgentProfile
    var activity: AgentActivity = .idle
    var size: CGFloat = 36
    var animated = true
    var showsStatus = true

    var body: some View {
        AgentManagementUI.AgentAvatarView(avatar: agent.managedAgent().avatar, activity: activity.avatarPose,
            size: size, tint: Color(hex: agent.colorHex), animated: animated, status: showsStatus ? activity.avatarStatus : nil)
            .accessibilityHidden(false)
            .accessibilityLabel(Text("\(agent.displayName), \(String(localized: activity.label))"))
    }
}

/// A small capsule showing an agent's activity.
struct AgentActivityPill: View {
    let activity: AgentActivity

    private var color: Color {
        switch activity {
        case .idle: ClaudeTheme.textTertiary
        case .working: ClaudeTheme.statusRunning
        case .waiting: ClaudeTheme.statusWarning
        case .celebrating: ClaudeTheme.statusSuccess
        case .failed: ClaudeTheme.statusError
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(activity.label)
        }
        .font(.system(size: ClaudeTheme.size(11), weight: .medium))
        .foregroundStyle(activity == .idle ? ClaudeTheme.textSecondary : color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.12)))
    }
}

/// A small capsule showing a job's status.
struct AgentJobStatusBadge: View {
    let status: AgentJob.Status

    private var color: Color {
        switch status {
        case .queued: ClaudeTheme.textSecondary
        case .running: ClaudeTheme.statusRunning
        case .succeeded: ClaudeTheme.statusSuccess
        case .failed, .interrupted: ClaudeTheme.statusError
        case .cancelled: ClaudeTheme.textTertiary
        }
    }

    var body: some View {
        Label {
            Text(status.displayName)
        } icon: {
            Image(systemName: status.systemImage)
                .symbolEffect(.rotate, isActive: status == .running)
        }
        .font(.system(size: ClaudeTheme.size(11), weight: .medium))
        .foregroundStyle(color)
        .labelStyle(.titleAndIcon)
    }
}
