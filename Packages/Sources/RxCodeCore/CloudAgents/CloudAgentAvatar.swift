import CoreGraphics
import Foundation

public extension CloudAgentContact {
    /// Signing credentials expire independently of the artwork. Keep storage keys
    /// and version parameters so replacement files still invalidate the cache.
    private static func artworkID(_ address: String) -> String {
        guard var parts = URLComponents(string: address), let items = parts.queryItems else { return address }
        let stable = items.filter {
            let name = $0.name.lowercased()
            return !name.hasPrefix("x-amz-") && !["signature", "expires", "key-pair-id", "policy"].contains(name)
        }
        parts.queryItems = stable.isEmpty ? nil : stable
        return parts.string ?? address
    }

    func avatarRevision(sprite: CloudStickerSprite? = nil) -> String {
        let url = sprite?.sheetUrl ?? avatarUrl ?? ""
        let version = avatarUpdatedAt ?? updatedAt ?? ""
        let kind = sprite == nil ? "portrait" : "sheet"
        return "\(kind)|\(avatarStatus)|\(version)|\(Self.artworkID(url))"
    }

    func avatarImage(using api: CloudAgentClient, sprite: CloudStickerSprite? = nil) async throws -> CGImage {
        try await CloudAgentCache.shared.avatarImage(
            accountID: api.accountID ?? userId ?? "", agentId: id, revision: avatarRevision(sprite: sprite)
        ) {
            if let sprite { return try await api.stickerSheet(agentId: id, sprite: sprite) }
            return try await api.avatar(for: self)
        }
    }
}
