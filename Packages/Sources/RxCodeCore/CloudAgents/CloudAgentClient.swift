import Foundation

public enum CloudAgentClientError: LocalizedError, Equatable, Sendable {
    case signInRequired
    case invalidResponse
    case invalidMessage
    case emptyAttachment
    case requestFailed(status: Int, message: String)

    public var errorDescription: String? {
        switch self {
        case .signInRequired: "Sign in to Flowcy to use Cloud Agents."
        case .invalidResponse: "Flowcy returned an invalid response."
        case .invalidMessage: "Enter a message or add an attachment."
        case .emptyAttachment: "Empty files cannot be attached."
        case .requestFailed(_, let message): message
        }
    }

    var membershipLost: Bool {
        switch self {
        case .requestFailed(403, _), .requestFailed(404, _): true
        default: false
        }
    }
}

public struct CloudAgentClient: Sendable {
    public static let defaultBaseURL = URL(string: "https://www.flowcy.dev")!

    public let accountID: String?
    let session: URLSession
    let webSocketBaseURL: URL
    private let baseURL: URL
    private let token: @Sendable (Bool) async -> String?

    public init(
        baseURL: URL = CloudAgentClient.defaultBaseURL,
        webSocketBaseURL: URL? = nil,
        session: URLSession = .shared,
        accountID: String? = nil,
        token: @escaping @Sendable (Bool) async -> String?
    ) {
        self.baseURL = baseURL
        self.webSocketBaseURL = webSocketBaseURL ?? baseURL
        self.accountID = accountID
        self.session = session
        self.token = token
    }

    public enum LiveFeature: String, Sendable { case remoteDesktop, voiceChat }

    /// Flowcy v1 returns a short-lived, same-origin session URL for the system browser.
    public func liveSession(agentId: String, feature: LiveFeature) async throws -> URL {
        struct Ticket: Decodable { let url: URL }
        let ticket = try await request(["agents", agentId, "sessions"], method: "POST",
                                       body: ["version": .string("1"), "feature": .string(feature.rawValue)],
                                       as: Ticket.self)
        let url = ticket.url
        guard url.scheme == "https", url.host == baseURL.host, url.port == baseURL.port,
              url.user == nil, url.password == nil else { throw CloudAgentClientError.invalidResponse }
        return url
    }

    public func eventWebhookURL(agentId: String) -> URL {
        baseURL.appending(path: "api/webhooks/cloud-agent-events").appending(component: agentId)
    }

    public func contacts() async throws -> CloudContactsPayload {
        try await request(["contacts"], as: CloudContactsPayload.self)
    }

    public func models() async throws -> [CloudAgentModelOption] {
        let response = try await request(
            ["api", "v1", "agent", "models"],
            cloudPath: false,
            query: [URLQueryItem(name: "label", value: "chat")],
            as: ModelsResponse.self
        )
        return response.models.compactMap { model in
            guard let id = [model.id, model.modelId].compactMap({ $0 }).first(where: { !$0.isEmpty }) else {
                return nil
            }
            return CloudAgentModelOption(
                id: id,
                name: [model.name, model.alias].compactMap({ $0 }).first(where: { !$0.isEmpty }) ?? id,
                provider: model.provider
            )
        }
    }

    public func getAgent(agentId: String) async throws -> CloudAgentContact {
        try await request(["agents", agentId], as: AgentResponse.self).agent
    }

    public func createAgent(
        name: String,
        bio: String? = nil,
        instructions: String,
        modelId: String? = nil,
        avatarPrompt: String? = nil,
        generateAvatar: Bool? = nil,
        flowcyToolsEnabled: Bool? = nil
    ) async throws -> CloudAgentContact {
        try await request(["agents"], method: "POST", body: [
            "name": .string(name),
            "bio": bio.map(JSONValue.string),
            "instructions": .string(instructions),
            "modelId": modelId.map(JSONValue.string),
            "avatarPrompt": avatarPrompt.map(JSONValue.string),
            "generateAvatar": generateAvatar.map(JSONValue.bool),
            "flowcyToolsEnabled": flowcyToolsEnabled.map(JSONValue.bool),
        ], as: AgentResponse.self).agent
    }

    public func updateAgent(
        agentId: String,
        name: String,
        bio: String?,
        instructions: String,
        modelId: String?,
        status: String? = nil
    ) async throws -> CloudAgentContact {
        try await request(["agents", agentId], method: "PATCH", body: [
            "name": .string(name),
            "bio": bio.map(JSONValue.string) ?? .null,
            "instructions": .string(instructions),
            "modelId": modelId.map(JSONValue.string) ?? .null,
            "status": status.map(JSONValue.string),
        ], as: AgentResponse.self).agent
    }

    public func deleteAgent(agentId: String) async throws {
        _ = try await authenticatedData(["agents", agentId], method: "DELETE")
    }

    public func generateAvatar(agentId: String, prompt: String? = nil) async throws -> CloudAgentContact {
        try await request(["agents", agentId, "avatar"], method: "POST", body: [
            "format": .string("live2d"),
            "prompt": prompt.map(JSONValue.string),
        ], as: AvatarResponse.self).profile
    }

    public func avatar(agentId: String) async throws -> Data {
        try await authenticatedData(["agents", agentId, "avatar"])
    }

    public func direct(agentId: String) async throws -> CloudConversation {
        try await request(["conversations", "direct"], method: "POST", body: [
            "agentId": .string(agentId),
        ], as: ConversationResponse.self).conversation
    }

    public func createGroup(
        title: String,
        agentIds: [String],
        maxExchangeTurns: Int? = nil
    ) async throws -> CloudConversation {
        try await request(["conversations", "groups"], method: "POST", body: [
            "title": .string(title),
            "agentIds": .array(agentIds.map(JSONValue.string)),
            "maxExchangeTurns": maxExchangeTurns.map { .number(Double($0)) },
        ], as: ConversationResponse.self).conversation
    }

    public func updateMembers(
        conversationId: String,
        addAgentIds: [String]? = nil,
        removeAgentIds: [String]? = nil
    ) async throws -> CloudConversation {
        try await request(["conversations", conversationId, "members"], method: "PATCH", body: [
            "addAgentIds": addAgentIds.map { .array($0.map(JSONValue.string)) },
            "removeAgentIds": removeAgentIds.map { .array($0.map(JSONValue.string)) },
        ], as: ConversationResponse.self).conversation
    }

    public func renameGroup(conversationId: String, title: String) async throws -> CloudConversation {
        try await request(["conversations", conversationId], method: "PATCH", body: [
            "title": .string(title.trimmingCharacters(in: .whitespacesAndNewlines)),
        ], as: ConversationResponse.self).conversation
    }

    public func deleteGroup(conversationId: String) async throws {
        _ = try await authenticatedData(["conversations", conversationId], method: "DELETE")
    }

    public func messages(
        conversationId: String,
        afterSeq: Int = 0,
        limit: Int = 100
    ) async throws -> [CloudMessage] {
        try await messagePage(conversationId: conversationId, afterSeq: afterSeq, limit: limit).messages
    }

    func messagePage(conversationId: String, afterSeq: Int, limit: Int, includeReplyState: Bool = false) async throws -> MessagesResponse {
        var query = [
            URLQueryItem(name: "afterSeq", value: String(afterSeq)),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        if includeReplyState {
            query.append(URLQueryItem(name: "includeReplyState", value: "true"))
        }
        return try await request(
            ["conversations", conversationId, "messages"],
            query: query,
            as: MessagesResponse.self
        )
    }

    public func postMessage(
        conversationId: String,
        text: String = "",
        attachmentIds: [String] = [],
        mentionedAgentIds: [String] = [],
        clientMessageId: String,
        replyToMessageId: String? = nil,
        metadata: [String: JSONValue]? = nil
    ) async throws -> CloudMessage {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachmentIds.isEmpty else { throw CloudAgentClientError.invalidMessage }
        return try await request(["conversations", conversationId, "messages"], method: "POST", body: [
            "text": .string(trimmed.isEmpty ? "" : text),
            "attachmentIds": .array(attachmentIds.map(JSONValue.string)),
            "mentionedAgentIds": .array(mentionedAgentIds.map(JSONValue.string)),
            "clientMessageId": .string(clientMessageId),
            "replyToMessageId": replyToMessageId.map(JSONValue.string),
            "metadata": metadata.map(JSONValue.object),
        ], as: MessageResponse.self).message
    }

    public func sendTapback(
        conversationId: String,
        reaction: String,
        message: String,
        targetMessageId: String? = nil,
        ownMessageId: String? = nil,
        formattedText: String? = nil,
        clientMessageId: String
    ) async throws -> CloudMessage {
        try await request(["conversations", conversationId, "messages"], method: "POST", body: [
            "tool": .string("send_tapback"),
            "reaction": .string(reaction),
            "message": .string(message),
            "text": formattedText.map(JSONValue.string),
            "targetMessageId": targetMessageId.map(JSONValue.string),
            "ownMessageId": ownMessageId.map(JSONValue.string),
            "replyToMessageId": targetMessageId.map(JSONValue.string),
            "clientMessageId": .string(clientMessageId),
        ], as: MessageResponse.self).message
    }

    public func deleteMessage(conversationId: String, messageId: String) async throws {
        _ = try await authenticatedData(
            ["conversations", conversationId, "messages", messageId],
            method: "DELETE"
        )
    }

    @discardableResult
    public func clearMessages(conversationId: String) async throws -> Int {
        try await request(
            ["conversations", conversationId, "messages"],
            method: "DELETE",
            as: ClearMessagesResponse.self
        ).clearedUpToSeq
    }

    public func conversationActivity(conversationId: String, limit: Int = 50) async throws -> [CloudAgentActivityRecord] {
        try await request(
            ["conversations", conversationId, "activity"],
            query: [URLQueryItem(name: "limit", value: String(limit))],
            as: ActivitiesResponse.self
        ).activities
    }

    public func markRead(conversationId: String, lastReadSeq: Int) async throws {
        // The deployed route calls this value seq. Include both accepted wire names.
        let seq = JSONValue.number(Double(lastReadSeq))
        _ = try await authenticatedData(
            ["conversations", conversationId, "read"],
            method: "POST",
            body: ["lastReadSeq": seq, "seq": seq]
        )
    }

    public func stop(conversationId: String) async throws {
        _ = try await authenticatedData(["conversations", conversationId, "stop"], method: "POST", body: [:])
    }

    public func uploadAttachment(
        conversationId: String?,
        filename: String,
        contentType: String,
        data: Data
    ) async throws -> CloudMessageAttachment {
        guard !data.isEmpty else { throw CloudAgentClientError.emptyAttachment }
        let presigned = try await request(["attachments", "presign"], method: "POST", body: [
            "conversationId": conversationId.map(JSONValue.string),
            "filename": .string(filename),
            "contentType": .string(contentType),
            "sizeBytes": .number(Double(data.count)),
        ], as: PresignResponse.self)
        try await uploadToStorage(presigned.upload.url, method: presigned.upload.method ?? "PUT",
                                  headers: presigned.upload.headers ?? [:], contentType: contentType, data: data)
        return presigned.attachment
    }

    /// Presigned requests go directly to storage without the account bearer token.
    func uploadToStorage(_ url: URL, method: String = "PUT", headers: [String: String],
                         contentType: String? = nil, data: Data) async throws {
        var upload = URLRequest(url: try validateStorageURL(url))
        upload.httpMethod = method
        upload.httpShouldHandleCookies = false
        upload.setValue(contentType, forHTTPHeaderField: "Content-Type")
        for (header, value) in headers {
            upload.setValue(value, forHTTPHeaderField: header)
        }
        try Task.checkCancellation()
        let (_, response) = try await session.upload(for: upload, from: data)
        try Self.validate(response, operation: "File upload")
    }

    public func downloadAttachment(id: String) async throws -> Data {
        let download = try await request(["attachments", id, "download"], as: DownloadResponse.self)
        return try await storageData(url: download.url, operation: "File download")
    }

    /// Use the signed portrait URL when available. The authenticated endpoint also
    /// handles relative URLs and expired signatures.
    public func avatar(for agent: CloudAgentContact) async throws -> Data {
        if let url = agent.avatarUrl.flatMap(URL.init(string:)), url.scheme != nil {
            do {
                return try await storageData(url: url, operation: "Avatar download")
            } catch {
                try Task.checkCancellation()
            }
        }
        return try await avatar(agentId: agent.id)
    }

    func storageData(url: URL, operation: String) async throws -> Data {
        let (data, response) = try await session.data(from: validateStorageURL(url))
        try Self.validate(response, operation: operation)
        return data
    }

    private func validateStorageURL(_ url: URL) throws -> URL {
        let localHTTP = baseURL.scheme == "http" && baseURL.host == url.host && url.scheme == "http"
        guard (url.scheme == "https" || localHTTP), url.host != nil, url.user == nil, url.password == nil else {
            throw CloudAgentClientError.invalidResponse
        }
        return url
    }

    func request<Response: Decodable>(
        _ path: [String],
        cloudPath: Bool = true,
        method: String = "GET",
        query: [URLQueryItem] = [],
        body: [String: JSONValue?]? = nil,
        as responseType: Response.Type
    ) async throws -> Response {
        let data = try await authenticatedData(path, cloudPath: cloudPath, method: method, query: query, body: body)
        do {
            return try JSONDecoder().decode(responseType, from: data)
        } catch is DecodingError {
            throw CloudAgentClientError.invalidResponse
        }
    }

    func authenticatedData(
        _ path: [String],
        cloudPath: Bool = true,
        method: String = "GET",
        query: [URLQueryItem] = [],
        body: [String: JSONValue?]? = nil,
        timeout: TimeInterval = 30
    ) async throws -> Data {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw CloudAgentClientError.invalidResponse
        }
        let segments = cloudPath ? ["api", "v1", "agent", "cloud"] + path : path
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        components.percentEncodedPath = "/" + segments.compactMap {
            $0.addingPercentEncoding(withAllowedCharacters: allowed)
        }.joined(separator: "/")
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { throw CloudAgentClientError.invalidResponse }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        if let body {
            request.httpBody = try JSONEncoder().encode(body.compactMapValues { $0 })
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let initial = try await authenticatedRequest(request, refresh: false)
        if (initial.1 as? HTTPURLResponse)?.statusCode == 401 {
            let refreshed = try await authenticatedRequest(request, refresh: true)
            try Self.validate(refreshed.1, data: refreshed.0)
            return refreshed.0
        }

        try Self.validate(initial.1, data: initial.0)
        return initial.0
    }

    private func authenticatedRequest(_ request: URLRequest, refresh: Bool) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        guard let bearer = await token(refresh), !bearer.isEmpty else { throw CloudAgentClientError.signInRequired }
        try Task.checkCancellation()
        var authorized = request
        authorized.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        return try await session.data(for: authorized)
    }

    private static func validate(
        _ response: URLResponse,
        data: Data? = nil,
        operation: String = "Flowcy request"
    ) throws {
        guard let response = response as? HTTPURLResponse else { throw CloudAgentClientError.invalidResponse }
        guard !(200..<300).contains(response.statusCode) else { return }
        let error = data.flatMap { try? JSONDecoder().decode(ErrorResponse.self, from: $0) }?.error
        throw CloudAgentClientError.requestFailed(
            status: response.statusCode,
            message: error ?? "\(operation) failed (\(response.statusCode))."
        )
    }
}

extension CloudAgentClient {
    struct AgentResponse: Decodable { let agent: CloudAgentContact }
    struct AvatarResponse: Decodable { let profile: CloudAgentContact }
}

private extension CloudAgentClient {
    struct ConversationResponse: Decodable { let conversation: CloudConversation }
    struct MessageResponse: Decodable { let message: CloudMessage }
    struct ClearMessagesResponse: Decodable { let clearedUpToSeq: Int }
    struct ActivitiesResponse: Decodable { let activities: [CloudAgentActivityRecord] }
    struct ErrorResponse: Decodable { let error: String }
    struct DownloadResponse: Decodable { let url: URL }
    struct ModelsResponse: Decodable {
        struct Model: Decodable {
            let id: String?
            let modelId: String?
            let alias: String?
            let name: String?
            let provider: String?
        }

        let models: [Model]
    }

    struct PresignResponse: Decodable {
        struct Upload: Decodable {
            let url: URL
            let method: String?
            let headers: [String: String]?
        }

        let attachment: CloudMessageAttachment
        let upload: Upload
    }
}

extension CloudAgentClient {
    struct MessagesResponse: Decodable {
        let messages: [CloudMessage]
        let lastSeq: Int?
        let deletedMessageIds: [String]?
        let replyState: CloudAgentReplyState?
    }
}
