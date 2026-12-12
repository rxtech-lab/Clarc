import Foundation

public struct CloudAgentSetup: Decodable, Sendable {
    public struct Step: Decodable, Identifiable, Sendable {
        public let id: String
        public let title: String
        public let description: String
        public let state: String
        public let statusLabel: String
        public let action: String
        public let destination: String
        public let fallbackPath: String?
        public let optional: Bool?
        public let canSkip: Bool?
        public let canRestore: Bool?
    }

    public struct Summary: Decodable, Sendable {
        public let completed: Int
        public let total: Int
        public let remaining: Int
        public let nextStepId: String?
    }

    public let steps: [Step]
    public let summary: Summary
}

public struct FlowcyToolCatalog: Decodable, Sendable {
    public struct Category: Decodable, Sendable {
        public let label: String
        public let tools: [Tool]
    }
    public struct Tool: Decodable, Sendable {
        public let name: String
        public let summary: String
    }
    public let categories: [Category]
}

public struct CloudStickerPack: Codable, Hashable, Sendable {
    public let poses: [String: CloudStickerSprite]
}

public struct CloudStickerSprite: Codable, Hashable, Sendable {
    public let sheetUrl: String
    public let columns: Int
    public let rows: Int
    public let rowIndex: Int?
    public let frameCount: Int
    public let frameDurationMs: Int

    // A pack pins each pose to one row. Individual poses wrap across a grid.
    public func coordinates(frame: Int) -> (column: Int, row: Int) {
        let index = max(0, frame) % max(1, frameCount)
        return (index % max(1, columns), min(max(0, rows - 1), max(0, rowIndex ?? index / max(1, columns))))
    }
}

public struct CloudAvatarStatus: Decodable, Sendable {
    public struct Run: Decodable, Identifiable, Sendable {
        public let id: String
        public let title: String
        public let stage: String
        public let status: String
        public let storageKey: String?
        public let isCurrent: Bool
        public let error: String?
        public let prompt: String?
        public let refinement: String?
    }

    public let agent: CloudAgentContact
    public let activeGeneration: Run?
    public let history: [Run]
    public let stickerPack: CloudStickerPack?

    public var isRunning: Bool {
        activeGeneration?.status == "pending" || ["queued", "generating"].contains(agent.avatarStatus)
    }
}

extension CloudAgentClient {
    public func setup(agentId: String, skipped: [String] = []) async throws -> CloudAgentSetup {
        try await request(["agents", agentId, "setup"],
                          query: skipped.map { URLQueryItem(name: "skipped", value: $0) },
                          as: CloudAgentSetup.self)
    }

    public func flowcyTools() async throws -> FlowcyToolCatalog {
        try await request(["tools"], as: FlowcyToolCatalog.self)
    }

    public func setFlowcyTools(agentId: String, enabled: Bool) async throws -> CloudAgentContact {
        try await request(["agents", agentId], method: "PATCH", body: [
            "flowcyToolsEnabled": .bool(enabled)
        ], as: AgentResponse.self).agent
    }

    public func avatarStatus(agentId: String) async throws -> CloudAvatarStatus {
        try await request(["agents", agentId, "avatar", "status"], as: CloudAvatarStatus.self)
    }

    public func createStickerPack(agentId: String, poses: [String], prompt: String?,
                                  refinement: String?, transparent: Bool) async throws -> CloudAgentContact {
        try await request(["agents", agentId, "avatar"], method: "POST", body: [
            "mode": .string(refinement == nil ? "generate" : "refine"),
            "prompt": prompt.map(JSONValue.string),
            "refinement": refinement.map(JSONValue.string),
            "poses": .array(poses.map(JSONValue.string)),
            "animated": .bool(true),
            "transparent": .bool(transparent)
        ], as: AvatarResponse.self).profile
    }

    public func restoreAvatar(agentId: String, storageKey: String) async throws -> CloudAgentContact {
        try await request(["agents", agentId, "avatar"], method: "PATCH",
                          body: ["storageKey": .string(storageKey)], as: AgentResponse.self).agent
    }

    public func stickerSheet(agentId: String, sprite: CloudStickerSprite) async throws -> Data {
        guard let url = URL(string: sprite.sheetUrl) else { throw CloudAgentClientError.invalidResponse }
        if url.scheme != nil {
            return try await storageData(url: url, operation: "Download avatar")
        }
        // Reconstruct the authenticated endpoint. Never send a bearer token to a storage URL.
        guard let key = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "key" })?.value else {
            throw CloudAgentClientError.invalidResponse
        }
        return try await authenticatedData(["agents", agentId, "avatar"], query: [URLQueryItem(name: "key", value: key)])
    }
}
