import Foundation

public struct CloudMCPMarketplaceEntry: Decodable, Identifiable, Hashable, Sendable {
    public typealias Field = MCPMarketplaceMetadata.Field

    public struct Config: Decodable, Hashable, Sendable {
        public let url: String?
    }

    public struct AuthConfig: Decodable, Hashable, Sendable {
        public struct Key: Decodable, Hashable, Sendable {
            public let instructions: String?
            public let keyUrl: String?
        }

        public let oauth: MCPMarketplaceMetadata.OAuth?
        public let fields: [Field]?
        public let instructions: String?
        public let apiKey: Key?
        public let bearer: Key?
    }

    public let id: String
    public let slug: String
    public let title: String
    public let shortDescription: String?
    public let description: String?
    public let publisher: String?
    public let category: String?
    public let iconUrl: String?
    public let documentationUrl: String?
    public let transport: String
    public let authType: String
    public let config: Config?
    public let authConfig: AuthConfig?

    public var supportsCloud: Bool {
        ["http", "sse"].contains(transport)
            && ["none", "oauth", "api_key", "bearer", "custom_headers"].contains(authType)
            && fields.allSatisfy { $0.target == .header || $0.target == .query }
    }

    public var fields: [Field] { authConfig?.fields ?? [] }

    public var iconURL: URL? {
        guard let iconUrl else { return nil }
        if iconUrl.hasPrefix("/api/v1/mcp-marketplace/assets/") {
            return URL(string: iconUrl, relativeTo: CloudAgentClient.defaultBaseURL)?.absoluteURL
        }
        guard let url = URL(string: iconUrl), url.scheme == "https" else { return nil }
        return url
    }
}

public extension CloudAgentClient {
    func connectMCP(entry: CloudMCPMarketplaceEntry, label: String?, secret: String?,
                    values: [String: String]) async throws -> CloudMCPConnection {
        guard entry.supportsCloud else { throw CloudAgentClientError.invalidResponse }
        var headers: [String: String] = [:]
        var query: [String: String] = [:]
        for field in entry.fields {
            guard let value = values[field.id], !value.isEmpty else {
                if field.required { throw CloudAgentClientError.invalidResponse }
                continue
            }
            let formatted = (field.prefix ?? "") + value
            if field.target == .header { headers[field.key] = formatted }
            else { query[field.key] = formatted }
        }
        return try await connectMCP(
            marketplaceEntryId: entry.id, label: label,
            bearerToken: ["oauth", "bearer"].contains(entry.authType) ? secret : nil,
            apiKey: entry.authType == "api_key" ? secret : nil,
            headers: headers, queryParams: query
        )
    }
}
