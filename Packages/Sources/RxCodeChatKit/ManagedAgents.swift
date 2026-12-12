import AgentManagementUI
import RxAgentManagement
import RxCodeCore
import SwiftUI

public extension CloudAgentContact {
    var setupSkipKey: String { "cloudSetup.skipped.\(userId ?? "").\(id)" }

    func needsSetup(using api: CloudAgentClient?) async -> Bool {
        guard allows(.setup), let api else { return false }
        let skipped = UserDefaults.standard.stringArray(forKey: setupSkipKey) ?? []
        do {
            return try await api.setup(agentId: id, skipped: skipped).summary.remaining > 0
        } catch {
            // Keep the checklist reachable when its status could not be loaded.
            return true
        }
    }

    func allows(_ capacity: AgentCapacity) -> Bool {
        capacities?.contains(capacity.rawValue) ?? AgentCapacity.legacyCloud.contains(capacity)
    }

    func managedAgent(api: CloudAgentClient?, operations: AgentOperations = .init(), livePose: String? = nil) -> CloudAgent {
        // The SDK activity enum is shared with local agents. Resolve Flowcy's
        // open-ended pose IDs against this contact's own sticker pack.
        let selected = livePose.flatMap { avatarLive2D?.motionUrls[$0] != nil || avatarSticker?.poses[$0] != nil ? $0 : nil }
        return CloudAgent(name: name, avatar: avatarSource(api: api, previewPose: selected),
                          capacities: capacities, operations: operations)
    }

    func avatarSource(api: CloudAgentClient?, previewPose: String? = nil, pack: CloudStickerPack? = nil, previewSprite: CloudStickerSprite? = nil) -> AgentAvatarSource {
        let key = AgentKey(provider: "flowcy", account: api?.accountID ?? userId ?? "", id: id)
        var resolved = avatarSticker?.poses ?? pack?.poses ?? [:]
        if let previewPose, let previewSprite { resolved[previewPose] = previewSprite }
        let poses = resolved
        let revision = poses.sorted { $0.key < $1.key }.reduce(avatarRevision()) { value, pair in
            let sprite = pair.value
            return value + "|\(pair.key)|\(avatarRevision(sprite: sprite))|\(sprite.columns),\(sprite.rows),"
                + "\(sprite.rowIndex ?? -1),\(sprite.frameCount),\(sprite.frameDurationMs)"
        }
        return AgentAvatarSource(key: key, revision: revision + (avatarLive2D?.version ?? "") + (previewPose ?? ""),
            fallback: .initials(initials.isEmpty ? String(name.prefix(2)).uppercased() : initials),
            generating: ["queued", "generating"].contains(avatarStatus)) { pose in
            guard let api else { return nil }
            if let rig = avatarLive2D {
                let selected = previewPose ?? pose.live2DPose
                do {
                    async let images = rig.preview(api: api, agentID: id)
                    async let motion = rig.motion(selected, api: api, agentID: id)
                    return .live2D(try await Live2DPreview(layers: images, motion: motion))
                } catch {
                    try Task.checkCancellation()
                    return .portrait(try await avatarImage(using: api))
                }
            }
            let sprite: CloudStickerSprite?
            if let previewPose {
                sprite = poses[previewPose]
            } else {
                sprite = poses[pose.rawValue] ?? poses[pose == .celebrating ? "happy" : "idle"] ?? poses["idle"] ?? poses.values.first
            }
            if let sprite,
               (1...64).contains(sprite.columns), (1...64).contains(sprite.rows),
               let sheet = try? await avatarImage(using: api, sprite: sprite) {
                return .atlas(sheet, columns: sprite.columns, rows: sprite.rows, row: sprite.rowIndex,
                              count: sprite.frameCount, interval: Double(sprite.frameDurationMs) / 1000)
            }
            guard avatarStatus == "ready" else { return nil }
            return .portrait(try await avatarImage(using: api))
        }
    }
}

/// Only active members occupy space in a group conversation header.
public struct CloudGroupActivityAvatars: View {
    private let active: [CloudAgentContact]
    private let poses: [String: String]
    private let api: CloudAgentClient?

    public init(contacts: [CloudAgentContact], poses: [String: String], api: CloudAgentClient?) {
        self.active = contacts.filter { (poses[$0.id] ?? "idle") != "idle" }
        self.poses = poses
        self.api = api
    }

    public var body: some View {
        if !active.isEmpty {
            HStack(spacing: 3) {
                ForEach(active.prefix(3)) { contact in
                    AgentManagementUI.AgentAvatarView(avatar: contact.managedAgent(api: api, livePose: poses[contact.id]).avatar,
                                                       size: 27)
                }
                if active.count > 3 { Text("+\(active.count - 3)").font(.caption) }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(active.map(\.name).joined(separator: ", "))
        }
    }
}

public extension AgentOperations {
    mutating func registerCloudSessions(_ start: @escaping @MainActor (CloudAgentClient.LiveFeature) -> Void) {
        register(.remoteDesktop) { start(.remoteDesktop) }
        register(.voiceChat) { start(.voiceChat) }
    }
}
