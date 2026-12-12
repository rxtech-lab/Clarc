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

    func managedAgent(api: CloudAgentClient?, operations: AgentOperations = .init()) -> CloudAgent {
        let key = AgentKey(provider: "flowcy", account: api?.accountID ?? userId ?? "", id: id)
        let poses = avatarSticker?.poses ?? [:]
        let revision = poses.sorted { $0.key < $1.key }.reduce(avatarRevision()) { value, pair in
            let sprite = pair.value
            return value + "|\(pair.key)|\(avatarRevision(sprite: sprite))|\(sprite.columns),\(sprite.rows),"
                + "\(sprite.rowIndex ?? -1),\(sprite.frameCount),\(sprite.frameDurationMs)"
        }
        let source = AgentAvatarSource(key: key, revision: revision,
            fallback: .initials(initials.isEmpty ? String(name.prefix(2)).uppercased() : initials),
            generating: ["queued", "generating"].contains(avatarStatus)) { pose in
            guard let api else { return nil }
            if let sprite = poses[pose.rawValue] ?? poses[pose == .celebrating ? "happy" : "idle"] ?? poses["idle"] ?? poses.values.first,
               (1...64).contains(sprite.columns), (1...64).contains(sprite.rows),
               let sheet = try? await avatarImage(using: api, sprite: sprite) {
                return .atlas(sheet, columns: sprite.columns, rows: sprite.rows, row: sprite.rowIndex,
                              count: sprite.frameCount, interval: Double(sprite.frameDurationMs) / 1000)
            }
            guard avatarStatus == "ready" else { return nil }
            return .portrait(try await avatarImage(using: api))
        }
        return CloudAgent(name: name, avatar: source, capacities: capacities, operations: operations)
    }
}

public extension AgentOperations {
    mutating func registerCloudSessions(_ start: @escaping @MainActor (CloudAgentClient.LiveFeature) -> Void) {
        register(.remoteDesktop) { start(.remoteDesktop) }
        register(.voiceChat) { start(.voiceChat) }
    }
}
