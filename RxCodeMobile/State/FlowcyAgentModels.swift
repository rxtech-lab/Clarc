import CryptoKit
import Foundation
import Observation
import RxCodeCore

struct FlowcyChatMessage: Codable, Identifiable, Equatable {
    let id: UUID
    let role: String
    var text: String
    var toolCalls: [ToolCall]? = nil
    var referencedProjects: [ProjectMentionSelection]? = nil
    init(
        id: UUID = UUID(),
        role: String,
        text: String,
        toolCalls: [ToolCall]? = nil,
        referencedProjects: [ProjectMentionSelection]? = nil
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.toolCalls = toolCalls
        self.referencedProjects = referencedProjects?.isEmpty == false ? referencedProjects : nil
    }
}

struct FlowcyPendingTool: Identifiable {
    let id: String
    let conversationID: UUID
    let requestID: UUID
    let tool: FlowcyTool
    let arguments: JSONValue
}

/// One durable Flowcy request tied to its originating account, conversation, and optional background job.
struct FlowcyPendingRequest: Codable, Identifiable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        case running
        case awaitingApproval
        case completed
        case failed
        case cancelled

        init(from decoder: Decoder) throws {
            self = State(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .running
        }
    }

    let id: UUID
    let accountID: String
    let conversationID: UUID
    var jobID: String?
    var prompt: String
    var state: State
    var lastStatusSummary: String?
    var createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        accountID: String,
        conversationID: UUID,
        jobID: String? = nil,
        prompt: String,
        state: State = .running,
        lastStatusSummary: String? = nil,
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.accountID = accountID
        self.conversationID = conversationID
        self.jobID = jobID
        self.prompt = prompt
        self.state = state
        self.lastStatusSummary = lastStatusSummary
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// One outcome produced for a Flowcy request (inline or while the phone was offline).
/// `id` is used directly as the saved `FlowcyChatMessage.id` so replays after an
/// interrupted acknowledgement never create duplicate messages.
struct FlowcyJobOutcome: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case statusUpdate = "status_update"
        case result
        case failure
        case needsApproval = "needs_approval"

        init(from decoder: Decoder) throws {
            self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .result
        }
    }

    let id: UUID
    let accountID: String
    let conversationID: UUID
    let requestID: UUID
    var jobID: String?
    let kind: Kind
    let text: String
    var toolCalls: [ToolCall]?
    let createdAt: Date

    init(
        id: UUID = UUID(),
        accountID: String,
        conversationID: UUID,
        requestID: UUID,
        jobID: String? = nil,
        kind: Kind,
        text: String,
        toolCalls: [ToolCall]? = nil,
        createdAt: Date = .now
    ) {
        self.id = id
        self.accountID = accountID
        self.conversationID = conversationID
        self.requestID = requestID
        self.jobID = jobID
        self.kind = kind
        self.text = text
        self.toolCalls = toolCalls
        self.createdAt = createdAt
    }
}

/// Durable Flowcy conversation stored per signed-in account.
struct FlowcyConversation: Codable, Identifiable, Equatable {
    let id: UUID
    var title: String
    var createdAt: Date
    var updatedAt: Date
    var messages: [FlowcyChatMessage]
    var history: [JSONValue]
    var pendingRequests: [FlowcyPendingRequest]
    var cancelledRequestIDs: Set<UUID>
    var deliveredOutcomeIDs: Set<UUID>

    init(
        id: UUID = UUID(),
        title: String = "New Chat",
        createdAt: Date = .now,
        updatedAt: Date = .now,
        messages: [FlowcyChatMessage] = [],
        history: [JSONValue] = [],
        pendingRequests: [FlowcyPendingRequest] = [],
        cancelledRequestIDs: Set<UUID> = [],
        deliveredOutcomeIDs: Set<UUID> = []
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.messages = messages
        self.history = history
        self.pendingRequests = pendingRequests
        self.cancelledRequestIDs = cancelledRequestIDs
        self.deliveredOutcomeIDs = deliveredOutcomeIDs
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, createdAt, updatedAt, messages, history
        case pendingRequests, cancelledRequestIDs, deliveredOutcomeIDs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "New Chat"
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? .now
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        messages = try c.decodeIfPresent([FlowcyChatMessage].self, forKey: .messages) ?? []
        history = try c.decodeIfPresent([JSONValue].self, forKey: .history) ?? []
        pendingRequests = try c.decodeIfPresent([FlowcyPendingRequest].self, forKey: .pendingRequests) ?? []
        cancelledRequestIDs = try c.decodeIfPresent(Set<UUID>.self, forKey: .cancelledRequestIDs) ?? []
        deliveredOutcomeIDs = try c.decodeIfPresent(Set<UUID>.self, forKey: .deliveredOutcomeIDs) ?? []
    }

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed != "New Chat" { return trimmed }
        if let firstUser = messages.first(where: { $0.role == "user" })?.text.trimmingCharacters(in: .whitespacesAndNewlines),
           !firstUser.isEmpty {
            let line = firstUser.split(whereSeparator: \.isNewline).first.map(String.init) ?? firstUser
            return line.count > 48 ? String(line.prefix(47)) + "…" : line
        }
        return "New Chat"
    }

    /// Deterministic stable conversation ID used when migrating a legacy single-chat store.
    static func migratedID(forAccount accountID: String) -> UUID {
        var input = Data("rxcode.flowcy.conversation.v1:".utf8)
        input.append(Data(accountID.utf8))
        var bytes = Array(SHA256.hash(data: input).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

/// Transport for fetching and acknowledging deferred Flowcy job outcomes across reconnects.
protocol FlowcyOutcomeTransport: Sendable {
    func fetchPendingOutcomes(accountID: String) async throws -> [FlowcyJobOutcome]
    func acknowledgeOutcome(id: UUID, accountID: String, conversationID: UUID) async throws
    func cancelRequest(requestID: UUID, accountID: String, conversationID: UUID) async throws
}

/// Default Flowcy Cloud API transport; tolerates older servers that do not expose outcome endpoints yet.
struct FlowcyAPIOutcomeTransport: FlowcyOutcomeTransport {
    let api: FlowcyAPI

    func fetchPendingOutcomes(accountID: String) async throws -> [FlowcyJobOutcome] {
        do {
            let response = try await api.read("agent/outcomes")
            guard let items = response["outcomes"]?.arrayValue else { return [] }
            let data = try JSONEncoder().encode(items)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return (try? decoder.decode([FlowcyJobOutcome].self, from: data)) ?? []
        } catch FlowcyError.transport(let code) where [404, 405, 501].contains(code) {
            return []
        }
    }

    func acknowledgeOutcome(id: UUID, accountID: String, conversationID: UUID) async throws {
        let body: JSONValue = .object([
            "outcomeId": .string(id.uuidString),
            "conversationId": .string(conversationID.uuidString),
        ])
        do {
            _ = try await api.request(path: "agent/outcomes/ack", body: body)
        } catch FlowcyError.transport(let code) where [404, 405, 501].contains(code) {
            return
        }
    }

    func cancelRequest(requestID: UUID, accountID: String, conversationID: UUID) async throws {
        let body: JSONValue = .object([
            "requestId": .string(requestID.uuidString),
            "conversationId": .string(conversationID.uuidString),
        ])
        do {
            _ = try await api.request(path: "agent/requests/cancel", body: body)
        } catch FlowcyError.transport(let code) where [404, 405, 501].contains(code) {
            return
        }
    }
}
