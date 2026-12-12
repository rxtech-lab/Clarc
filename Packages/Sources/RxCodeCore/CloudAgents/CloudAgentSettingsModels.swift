import Foundation

public struct CloudMailboxInfo: Decodable, Sendable {
    public let domain: String
    public let mailbox: CloudAgentMailboxRecord?

    public init(domain: String, mailbox: CloudAgentMailboxRecord?) {
        self.domain = domain
        self.mailbox = mailbox
    }
}

public struct CloudAgentMailboxRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let agentId: String
    public let localPart: String
    public let domain: String
    public let address: String
    public let status: String
    public let moderationReason: String?
}

public struct CloudAgentEmailRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let direction: String
    public let fromAddress: String
    public let toAddresses: [String]
    public let subject: String
    public let textBody: String?
    public let status: String
    public let errorMessage: String?
    public let createdAt: String

    private enum CodingKeys: String, CodingKey {
        case id, direction, fromAddress, toAddresses, subject, textBody, status, createdAt
        case errorMessage = "error"
    }
}

public struct CloudMCPMarketplaceEntry: Decodable, Identifiable, Hashable, Sendable {
    public let id: String
    public let slug: String
    public let title: String
    public let shortDescription: String?
    public let transport: String
    public let authType: String
}

public struct CloudMCPConnection: Decodable, Identifiable, Hashable, Sendable {
    public struct Tool: Decodable, Hashable, Sendable {
        public let name: String
        public let description: String?
    }

    public let id: String
    public let marketplaceEntryId: String
    public let marketplaceSlug: String?
    public let marketplaceTitle: String?
    public let transport: String?
    public let label: String
    public let status: String
    public let discoveredTools: [Tool]
    public let lastTestedAt: String?
    public let lastError: String?
}

public struct CloudMCPGrantRow: Decodable, Identifiable, Hashable, Sendable {
    public struct Connection: Decodable, Hashable, Sendable {
        public let id: String
        public let label: String
        public let status: String
    }

    public struct Entry: Decodable, Hashable, Sendable {
        public let id: String
        public let title: String
        public let slug: String
    }

    public struct Grant: Decodable, Hashable, Sendable {
        public let id: String
        public let connectionId: String
        public let enabled: Bool
    }

    public var id: String { grant.id }
    public let connection: Connection
    public let entry: Entry
    public let grant: Grant
}

public struct CloudAgentMemoryRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let scope: String
    public let agentId: String?
    public let key: String?
    public let content: String
    public let tags: [String]
    public let createdAt: String
    public let updatedAt: String
}

public struct CloudNotebookCollection: Decodable, Identifiable, Hashable, Sendable {
    public var id: String { collection }
    public let collection: String
    public let count: Int
}

public struct CloudAgentNotebookDoc: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let collection: String
    public let docKey: String
    public let revision: String
    public let document: [String: JSONValue]
    public let updatedAt: String
}

public struct CloudAgentScheduleRecord: Decodable, Identifiable, Hashable, Sendable {
    public var nextRunAt: String? { nextDue }
    public let id: String
    public let agentId: String
    public let conversationId: String?
    public let title: String
    public let prompt: String
    public let kind: String
    public let cron: String?
    public let timeZone: String
    public let enabled: Bool
    public let nextDue: String?
    public let lastRunAt: String?
    public let lastError: String?
}
