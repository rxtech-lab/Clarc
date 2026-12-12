import Foundation

public struct CloudAgentEventSettings: Decodable, Equatable, Sendable {
    public var sources: [String]
    public var intervalMinutes: Int
    public var autoReplyToEmail: Bool
    public var hasWebhookToken: Bool
}

public extension CloudAgentClient {
    private struct EventSettingsResponse: Decodable { let settings: CloudAgentEventSettings }

    func eventSettings(agentId: String) async throws -> CloudAgentEventSettings {
        try await request(["agents", agentId, "events"], as: EventSettingsResponse.self).settings
    }

    func saveEventSettings(agentId: String, settings: CloudAgentEventSettings) async throws -> CloudAgentEventSettings {
        try await request(["agents", agentId, "events"], method: "PATCH", body: [
            "sources": .array(settings.sources.map(JSONValue.string)),
            "intervalMinutes": .number(Double(settings.intervalMinutes)),
            "autoReplyToEmail": .bool(settings.autoReplyToEmail)
        ], as: EventSettingsResponse.self).settings
    }

    func rotateEventWebhookToken(agentId: String) async throws -> String {
        struct Response: Decodable { let token: String }
        return try await request(["agents", agentId, "events"], method: "POST", as: Response.self).token
    }
}
