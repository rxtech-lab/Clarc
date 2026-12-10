import Foundation

/// Public marketplace metadata retained with the installed server.
public struct MCPMarketplaceMetadata: Codable, Sendable, Equatable {
    public struct OAuth: Codable, Sendable, Equatable {
        public let mode: String?
        public let authorizationUrl: URL?
        public let tokenUrl: URL?
        public let clientId: String?
        public let scopes: [String]?
    }

    public struct Field: Codable, Sendable, Equatable, Identifiable {
        public enum Target: String, Codable, Sendable {
            case header, env, arg, query
        }

        public var id: String { "\(target.rawValue):\(key)" }
        public let key: String
        public let label: String
        public let target: Target
        public let required: Bool
        public let secret: Bool
        public let placeholder: String?
        public let description: String?
        public let prefix: String?

        public init(key: String, label: String, target: Target, required: Bool = true, secret: Bool = true,
                    placeholder: String? = nil, description: String? = nil, prefix: String? = nil) {
            self.key = key
            self.label = label
            self.target = target
            self.required = required
            self.secret = secret
            self.placeholder = placeholder
            self.description = description
            self.prefix = prefix
        }
    }

    public let slug: String
    public let iconURL: URL?
    public let authType: String
    public let oauth: OAuth?
    public let fields: [Field]
    public let instructions: String?
    public let keyURL: URL?
    public var credentialID: UUID?

    public init(slug: String, iconURL: URL?, authType: String, oauth: OAuth?, fields: [Field],
                instructions: String?, keyURL: URL?) {
        self.slug = slug
        self.iconURL = iconURL
        self.authType = authType
        self.oauth = oauth
        self.fields = fields
        self.instructions = instructions
        self.keyURL = keyURL
    }
}
