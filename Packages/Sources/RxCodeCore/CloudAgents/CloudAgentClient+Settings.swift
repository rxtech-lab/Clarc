import Foundation

public extension CloudAgentClient {
    func localMailbox(agentID: UUID) async throws -> CloudMailboxInfo {
        try await request(["local-agents", agentID.uuidString, "mailbox"], as: CloudMailboxInfo.self)
    }

    func claimLocalMailbox(agentID: UUID, localPart: String) async throws -> CloudAgentMailboxRecord {
        try await request(["local-agents", agentID.uuidString, "mailbox"], method: "POST", body: [
            "localPart": .string(localPart),
        ], as: MailboxResponse.self).mailbox
    }

    func mailbox(agentId: String) async throws -> CloudMailboxInfo {
        try await request(["agents", agentId, "mailbox"], as: CloudMailboxInfo.self)
    }

    func claimMailbox(agentId: String, localPart: String) async throws -> CloudAgentMailboxRecord {
        try await request(["agents", agentId, "mailbox"], method: "POST", body: [
            "localPart": .string(localPart),
        ], as: MailboxResponse.self).mailbox
    }

    func emails(agentId: String) async throws -> [CloudAgentEmailRecord] {
        try await request(["agents", agentId, "emails"], as: EmailsResponse.self).emails
    }

    func sendEmail(agentId: String, to: String, subject: String, text: String) async throws -> CloudAgentEmailRecord {
        try await request(["agents", agentId, "emails"], method: "POST", body: [
            "to": .string(to),
            "subject": .string(subject),
            "text": .string(text),
        ], as: EmailResponse.self).email
    }

    func mcpCatalog() async throws -> [CloudMCPMarketplaceEntry] {
        let pageSize = URLQueryItem(name: "pageSize", value: "100")
        var query = [pageSize]
        var cursors = Set<String>()
        var ids = Set<String>()
        var entries: [CloudMCPMarketplaceEntry] = []
        while true {
            let page = try await request(["api", "v1", "mcp-marketplace"], cloudPath: false,
                                         query: query, as: CatalogResponse.self)
            entries += page.items.filter { $0.supportsCloud && ids.insert($0.id).inserted }
            guard let cursor = page.pagination?.nextCursor, !cursor.isEmpty else { return entries }
            guard cursors.insert(cursor).inserted else { throw CloudAgentClientError.invalidResponse }
            query = [pageSize, URLQueryItem(name: "cursor", value: cursor)]
        }
    }

    func mcpConnections() async throws -> [CloudMCPConnection] {
        try await request(["mcp-connections"], as: ConnectionsResponse.self).connections
    }

    func connectMCP(
        marketplaceEntryId: String,
        label: String? = nil,
        bearerToken: String? = nil,
        apiKey: String? = nil,
        headers: [String: String] = [:],
        queryParams: [String: String] = [:]
    ) async throws -> CloudMCPConnection {
        let credentials = [
            "bearerToken": bearerToken.map(JSONValue.string),
            "apiKey": apiKey.map(JSONValue.string),
            "headers": headers.isEmpty ? nil : .object(headers.mapValues(JSONValue.string)),
            "queryParams": queryParams.isEmpty ? nil : .object(queryParams.mapValues(JSONValue.string)),
        ].compactMapValues { $0 }
        return try await request(["mcp-connections"], method: "POST", body: [
            "marketplaceEntryId": .string(marketplaceEntryId),
            "label": label.map(JSONValue.string),
            "credentials": credentials.isEmpty ? nil : .object(credentials),
        ], as: ConnectionResponse.self).connection
    }

    func mcpGrants(agentId: String, includeDisabled: Bool = false) async throws -> [CloudMCPGrantRow] {
        let query = includeDisabled ? [URLQueryItem(name: "includeDisabled", value: "true")] : []
        return try await request(["agents", agentId, "mcp-grants"], query: query, as: GrantsResponse.self).grants
    }

    func setMCPGrant(agentId: String, connectionId: String, enabled: Bool) async throws {
        _ = try await authenticatedData(["agents", agentId, "mcp-grants"], method: "PUT", body: [
            "connectionId": .string(connectionId),
            "enabled": .bool(enabled),
        ])
    }

    func memories(agentId: String, scope: String = "all") async throws -> [CloudAgentMemoryRecord] {
        try await request(
            ["memory"],
            query: [URLQueryItem(name: "agentId", value: agentId), URLQueryItem(name: "scope", value: scope)],
            as: MemoriesResponse.self
        ).memories
    }

    func createMemory(
        scope: String,
        agentId: String? = nil,
        key: String? = nil,
        content: String,
        tags: [String]? = nil
    ) async throws -> CloudAgentMemoryRecord {
        try await request(["memory"], method: "POST", body: [
            "scope": .string(scope),
            "agentId": agentId.map(JSONValue.string),
            "key": key.map(JSONValue.string),
            "content": .string(content),
            "tags": tags.map { .array($0.map(JSONValue.string)) },
        ], as: MemoryResponse.self).memory
    }

    func updateMemory(
        memoryId: String,
        key: String? = nil,
        content: String,
        tags: [String]? = nil
    ) async throws -> CloudAgentMemoryRecord {
        try await request(["memory", memoryId], method: "PATCH", body: [
            "key": key.map(JSONValue.string) ?? .null,
            "content": .string(content),
            "tags": tags.map { .array($0.map(JSONValue.string)) },
        ], as: MemoryResponse.self).memory
    }

    func deleteMemory(memoryId: String) async throws {
        _ = try await authenticatedData(["memory", memoryId], method: "DELETE")
    }

    func notebookCollections(agentId: String) async throws -> [CloudNotebookCollection] {
        try await request(
            ["notebook"],
            query: [URLQueryItem(name: "agentId", value: agentId)],
            as: CollectionsResponse.self
        ).collections
    }

    func notebookDocuments(
        agentId: String,
        collection: String,
        filter: [String: JSONValue]? = nil,
        sortField: String? = nil,
        sortDescending: Bool? = nil,
        limit: Int? = nil
    ) async throws -> [CloudAgentNotebookDoc] {
        let sort = sortField.map { field in
            JSONValue.object([
                "field": .string(field),
                "descending": .bool(sortDescending ?? false),
            ])
        }
        return try await request(["notebook"], method: "POST", body: [
            "action": "query",
            "agentId": .string(agentId),
            "collection": .string(collection),
            "filter": filter.map(JSONValue.object),
            "sort": sort,
            "limit": limit.map { .number(Double($0)) },
        ], as: DocumentsResponse.self).docs
    }

    func insertNotebookDocument(
        agentId: String,
        collection: String,
        docKey: String? = nil,
        document: [String: JSONValue]
    ) async throws -> CloudAgentNotebookDoc {
        try await request(["notebook"], method: "POST", body: [
            "action": "insert",
            "agentId": .string(agentId),
            "collection": .string(collection),
            "docKey": docKey.map(JSONValue.string),
            "document": .object(document),
        ], as: DocumentResponse.self).doc
    }

    func updateNotebookDocument(
        agentId: String,
        collection: String,
        docKey: String,
        revision: String? = nil,
        set: [String: JSONValue]? = nil,
        unset: [String]? = nil
    ) async throws -> CloudAgentNotebookDoc {
        try await request(["notebook"], method: "POST", body: [
            "action": "update",
            "agentId": .string(agentId),
            "collection": .string(collection),
            "docKey": .string(docKey),
            "revision": revision.map(JSONValue.string),
            "set": set.map(JSONValue.object),
            "unset": unset.map { .array($0.map(JSONValue.string)) },
        ], as: DocumentResponse.self).doc
    }

    func deleteNotebookDocument(
        agentId: String,
        collection: String,
        docKey: String,
        revision: String? = nil
    ) async throws {
        _ = try await authenticatedData(["notebook"], method: "POST", body: [
            "action": "delete",
            "agentId": .string(agentId),
            "collection": .string(collection),
            "docKey": .string(docKey),
            "revision": revision.map(JSONValue.string),
        ])
    }

    func schedules(agentId: String) async throws -> [CloudAgentScheduleRecord] {
        try await request(
            ["schedules"],
            query: [URLQueryItem(name: "agentId", value: agentId)],
            as: SchedulesResponse.self
        ).schedules
    }

    func createSchedule(
        agentId: String,
        conversationId: String? = nil,
        title: String,
        prompt: String,
        kind: String,
        cron: String? = nil,
        runAt: String? = nil,
        timeZone: String
    ) async throws -> CloudAgentScheduleRecord {
        try await request(["schedules"], method: "POST", body: [
            "agentId": .string(agentId),
            "conversationId": conversationId.map(JSONValue.string),
            "title": .string(title),
            "prompt": .string(prompt),
            "kind": .string(kind),
            "cron": cron.map(JSONValue.string),
            "runAt": runAt.map(JSONValue.string),
            "timeZone": .string(timeZone),
        ], as: ScheduleResponse.self).schedule
    }

    func updateSchedule(
        scheduleId: String,
        title: String? = nil,
        prompt: String? = nil,
        cron: String? = nil,
        runAt: String? = nil,
        timeZone: String? = nil,
        enabled: Bool? = nil
    ) async throws -> CloudAgentScheduleRecord {
        try await request(["schedules", scheduleId], method: "PATCH", body: [
            "title": title.map(JSONValue.string),
            "prompt": prompt.map(JSONValue.string),
            "cron": cron.map(JSONValue.string),
            "runAt": runAt.map(JSONValue.string),
            "timeZone": timeZone.map(JSONValue.string),
            "enabled": enabled.map(JSONValue.bool),
        ], as: ScheduleResponse.self).schedule
    }

    func deleteSchedule(scheduleId: String) async throws {
        _ = try await authenticatedData(["schedules", scheduleId], method: "DELETE")
    }
}

private extension CloudAgentClient {
    struct MailboxResponse: Decodable { let mailbox: CloudAgentMailboxRecord }
    struct EmailsResponse: Decodable { let emails: [CloudAgentEmailRecord] }
    struct EmailResponse: Decodable { let email: CloudAgentEmailRecord }
    struct CatalogResponse: Decodable {
        struct Pagination: Decodable { let nextCursor: String? }
        let items: [CloudMCPMarketplaceEntry]
        let pagination: Pagination?
    }
    struct ConnectionsResponse: Decodable { let connections: [CloudMCPConnection] }
    struct ConnectionResponse: Decodable { let connection: CloudMCPConnection }
    struct GrantsResponse: Decodable { let grants: [CloudMCPGrantRow] }
    struct MemoriesResponse: Decodable { let memories: [CloudAgentMemoryRecord] }
    struct MemoryResponse: Decodable { let memory: CloudAgentMemoryRecord }
    struct CollectionsResponse: Decodable { let collections: [CloudNotebookCollection] }
    struct DocumentsResponse: Decodable { let docs: [CloudAgentNotebookDoc] }
    struct DocumentResponse: Decodable { let doc: CloudAgentNotebookDoc }
    struct SchedulesResponse: Decodable { let schedules: [CloudAgentScheduleRecord] }
    struct ScheduleResponse: Decodable { let schedule: CloudAgentScheduleRecord }
}
