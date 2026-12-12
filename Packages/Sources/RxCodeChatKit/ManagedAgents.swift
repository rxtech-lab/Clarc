import AgentManagementUI
import ImageIO
import RxAgentManagement
import RxCodeCore
import SwiftUI

public extension CloudAgentContact {
    func allows(_ capacity: AgentCapacity) -> Bool {
        capacities?.contains(capacity.rawValue) ?? AgentCapacity.legacyCloud.contains(capacity)
    }

    func managedAgent(api: CloudAgentClient?, operations: AgentOperations = .init()) -> CloudAgent {
        let key = AgentKey(provider: "flowcy", account: userId ?? "", id: id)
        let revision = [avatarStatus, avatarUpdatedAt, avatarUrl, updatedAt].compactMap { $0 }.joined(separator: "|")
        let source = AgentAvatarSource(key: key, revision: revision,
            fallback: .initials(initials.isEmpty ? String(name.prefix(2)).uppercased() : initials),
            generating: ["queued", "generating"].contains(avatarStatus)) { pose in
            guard let api else { return nil }
            if let poses = avatarSticker?.poses,
               let sprite = poses[pose.rawValue] ?? poses[pose == .celebrating ? "happy" : "idle"] ?? poses["idle"] ?? poses.values.first,
               (1...64).contains(sprite.columns), (1...64).contains(sprite.rows),
               let sheet = try? await image(api, key: key, revision: sprite.sheetUrl, sprite: sprite) {
                return .atlas(sheet, columns: sprite.columns, rows: sprite.rows, row: sprite.rowIndex,
                              count: sprite.frameCount, interval: Double(sprite.frameDurationMs) / 1000)
            }
            guard avatarStatus == "ready" else { return nil }
            return .portrait(try await image(api, key: key, revision: revision, sprite: nil))
        }
        return CloudAgent(name: name, avatar: source, capacities: capacities, operations: operations)
    }

    nonisolated private func image(_ api: CloudAgentClient, key: AgentKey, revision: String,
                                   sprite: CloudStickerSprite?) async throws -> CGImage {
        let cache = CloudAgentCache.shared
        func decode(_ data: Data) -> CGImage? {
            guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(src, 0, nil)
        }
        if !key.account.isEmpty,
           let data = await cache.avatarData(accountID: key.account, agentId: id, revision: revision),
           let image = decode(data) { return image }
        try Task.checkCancellation()
        let data: Data
        if let sprite { data = try await api.stickerSheet(agentId: id, sprite: sprite) }
        else { data = try await api.avatar(for: self) }
        try Task.checkCancellation()
        guard let image = decode(data) else { throw CloudAgentClientError.invalidResponse }
        if !key.account.isEmpty {
            await cache.saveAvatarData(data, accountID: key.account, agentId: id, revision: revision)
        }
        return image
    }
}

public extension AgentOperations {
    mutating func registerCloudSessions(_ start: @escaping @MainActor (CloudAgentClient.LiveFeature) -> Void) {
        register(.remoteDesktop) { start(.remoteDesktop) }
        register(.voiceChat) { start(.voiceChat) }
    }
}
