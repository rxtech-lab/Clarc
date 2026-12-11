import Foundation
import RxCodeCore

extension AppState {
    var agentMemoryDatabase: MemoryDatabaseRouter {
        if let router = memoryDatabaseRouterInstance { return router }
        let workspace = activeWorkspace
        let cloudURL = Bundle.main.object(forInfoDictionaryKey: "AutopilotBaseURL") as? String
        let flowcy = FlowcyMemoryDatabase(baseURL: cloudURL.flatMap(URL.init(string:)) ?? URL(string: "https://www.flowcy.dev")!,
            token: { [weak self] refresh in
                guard let self, activeWorkspace.id == workspace.id else { return nil }
                return await rxAuth.accessToken(forceRefresh: refresh)
            }, project: { [weak self] id in
                guard let self, activeWorkspace.id == workspace.id else { return nil }
                if let project = sessionProject(id: id)?.cloudId { return project }
                return try? await agentMemoryDatabase.mappedProject(id)
            })
        let router = MemoryDatabaseRouter(directory: workspace.storageURL.appendingPathComponent("AgentMemoryDatabase", isDirectory: true), flowcy: flowcy)
        memoryDatabaseRouterInstance = router
        return router
    }

    private func structuredMemoryScope(sessionKey: String) throws -> MemoryDatabaseScope {
        let resolved = resolveCurrentSessionId(sessionKey)
        let state = sessionStates[resolved] ?? sessionStates[sessionKey]
        let projectID = state?.memoryProjectID ?? projectID(forPromptSession: sessionKey) ?? agentSessionOwners[sessionKey] ?? agentSessionOwners[resolved]
        guard let projectID, let project = sessionProject(id: projectID), !project.isGlobalChat else {
            throw MemoryDatabaseError(.projectRequired, "Open a chat in a project to use the agent memory database.")
        }
        if let context = agentContext(forSession: sessionKey) {
            return .profile(context.agent.id, project: projectID)
        }
        let summary = allSessionSummaries.first { $0.id == resolved || $0.id == sessionKey }
        guard let provider = state?.agentProvider ?? summary?.agentProvider else {
            throw MemoryDatabaseError(.projectRequired, "The chat must identify its agent runtime before accessing memory.")
        }
        if provider == .acp {
            guard let client = state?.acpClientId, !client.isEmpty else {
                throw MemoryDatabaseError(.projectRequired, "The chat must identify its installed ACP client before accessing memory.")
            }
            return .init(project: projectID, agent: "acp:\(client)")
        }
        return .init(project: projectID, agent: "runtime:\(provider.rawValue)")
    }

    func handleMemoryDatabaseTool(_ name: String, arguments: JSONValue, sessionKey: String) async throws -> JSONValue {
        do {
            let scope = try structuredMemoryScope(sessionKey: sessionKey)
            let state = sessionStates[resolveCurrentSessionId(sessionKey)] ?? sessionStates[sessionKey]
            if IDEToolRegistry.memoryDatabaseWriteTools.contains(name), state?.planMode == true || state?.permissionMode == .plan {
                throw MemoryValidation.invalid("The agent memory database is read-only in Plan mode.")
            }
            let router = agentMemoryDatabase
            switch name {
            case "ide__memory_graph_find":
                try checkMemoryArguments(arguments, keys: ["query"])
                let query = try memoryString("query", in: arguments) ?? ""
                let graph = try await AgentGraphMemoryStore.shared.read(scope: scope, in: activeWorkspace.storageURL)
                let matches = graph.entities.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
                let entities = Array(matches.prefix(20))
                let ids = Set(entities.map(\.id))
                let links = graph.relationships.filter { ids.contains($0.source) || ids.contains($0.target) }
                let relationships = Array(links.prefix(40))
                let endpoints = Set(relationships.flatMap { [$0.source, $0.target] })
                return try memoryResult(GraphSearchResult(entities: entities, relationships: relationships,
                    relatedEntities: graph.entities.filter { endpoints.contains($0.id) && !ids.contains($0.id) },
                    truncated: matches.count > entities.count || links.count > relationships.count))
            case "ide__memory_graph_save_entity":
                try checkMemoryArguments(arguments, keys: ["id", "name"])
                let id = try graphID("id", arguments)
                let entity = AgentMemoryGraph.Entity(id: id, name: try requiredMemoryString("name", arguments))
                let graph = try await AgentGraphMemoryStore.shared.apply(.saveEntity(entity), scope: scope, in: activeWorkspace.storageURL)
                return try memoryResult(graph.entities.first { $0.id == id })
            case "ide__memory_graph_save_relationship":
                try checkMemoryArguments(arguments, keys: ["id", "source", "target", "label"])
                let id = try graphID("id", arguments)
                let link = AgentMemoryGraph.Relationship(id: id, source: try graphID("source", arguments),
                    target: try graphID("target", arguments), label: try requiredMemoryString("label", arguments))
                let graph = try await AgentGraphMemoryStore.shared.apply(.saveRelationship(link), scope: scope, in: activeWorkspace.storageURL)
                return try memoryResult(graph.relationships.first { $0.id == id })
            case "ide__memory_list_collections":
                try checkMemoryArguments(arguments, keys: [])
                return try memoryResult(await router.collections(scope))
            case "ide__memory_find_documents":
                try checkMemoryArguments(arguments, keys: ["collection", "filter", "sort", "limit", "page_token"])
                let sortArgs = arguments["sort"] ?? [:]
                try checkMemoryArguments(sortArgs, keys: ["field", "descending"])
                let descending = sortArgs["descending"]?.boolValue
                if sortArgs["descending"] != nil && descending == nil { throw MemoryValidation.invalid("sort.descending must be a boolean.") }
                let field = try memoryString("field", in: sortArgs, required: arguments["sort"] != nil) ?? "_id"
                var limit = 20
                if let value = arguments["limit"] {
                    guard let integer = value.numberValue.flatMap(Int.init(exactly:)) else { throw MemoryValidation.invalid("limit must be an integer.") }
                    limit = integer
                }
                let request = try MemorySearch(collection: requiredMemoryString("collection", arguments),
                    filter: memoryObject("filter", in: arguments), sort: .init(field: field, descending: descending ?? false),
                    limit: limit, pageToken: memoryString("page_token", in: arguments))
                return try memoryResult(await router.search(request, scope: scope))
            case "ide__memory_insert_document":
                try checkMemoryArguments(arguments, keys: ["collection", "id", "request_id", "document"])
                let request = try MemoryInsert(collection: requiredMemoryString("collection", arguments),
                    requestID: requiredMemoryString("request_id", arguments), id: memoryString("id", in: arguments),
                    document: memoryObject("document", in: arguments, required: true))
                return try memoryResult(await router.insert(request, scope: scope))
            case "ide__memory_update_document":
                try checkMemoryArguments(arguments, keys: ["collection", "id", "revision", "set", "unset"])
                var unset: [String] = []
                if let value = arguments["unset"] {
                    guard let values = value.arrayValue, values.allSatisfy({ $0.stringValue != nil }) else {
                        throw MemoryValidation.invalid("unset must be an array of field paths.")
                    }
                    unset = values.compactMap(\.stringValue)
                }
                let request = try MemoryUpdate(collection: requiredMemoryString("collection", arguments),
                    id: requiredMemoryString("id", arguments), revision: requiredMemoryString("revision", arguments),
                    set: memoryObject("set", in: arguments), unset: unset)
                return try memoryResult(await router.update(request, scope: scope))
            case "ide__memory_delete_document":
                try checkMemoryArguments(arguments, keys: ["collection", "id", "revision"])
                let request = try MemoryDelete(collection: requiredMemoryString("collection", arguments),
                    id: requiredMemoryString("id", arguments), revision: requiredMemoryString("revision", arguments))
                return try memoryResult(await router.delete(request, scope: scope))
            default: throw MemoryValidation.invalid("Unknown memory database tool.")
            }
        } catch let error as MemoryDatabaseError {
            let result = try memoryResult(error)
            var object = result.objectValue ?? [:]
            object["isError"] = true
            return .object(object)
        }
    }

    private func memoryResult(_ value: some Encodable) throws -> JSONValue {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        // Convert only the page property. JSON document keys belong to the user.
        if let page = value as? MemoryDatabasePage {
            let records = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(page.records))
            return textResult(String(decoding: try MemoryValidation.canonical(JSONValue.object(["records": records, "page_token": page.pageToken.map(JSONValue.string) ?? .null])), as: UTF8.self))
        }
        let data = try (value is MemoryDatabaseError ? encoder : JSONEncoder()).encode(value)
        return jsonTextResult(try JSONDecoder().decode(JSONValue.self, from: data))
    }

    private struct GraphSearchResult: Encodable {
        let entities: [AgentMemoryGraph.Entity]
        let relationships: [AgentMemoryGraph.Relationship]
        let relatedEntities: [AgentMemoryGraph.Entity]
        let truncated: Bool
    }

    private func graphID(_ key: String, _ arguments: JSONValue) throws -> UUID {
        let value = try requiredMemoryString(key, arguments)
        guard let id = UUID(uuidString: value) else { throw MemoryValidation.invalid("\(key) must be a UUID.") }
        return id
    }

    private func checkMemoryArguments(_ arguments: JSONValue, keys: Set<String>) throws {
        guard let object = arguments.objectValue, Set(object.keys).isSubset(of: keys) else {
            throw MemoryValidation.invalid("Pass only the stated tool arguments.")
        }
    }

    private func requiredMemoryString(_ name: String, _ arguments: JSONValue) throws -> String {
        guard let value = try memoryString(name, in: arguments, required: true) else { throw MemoryValidation.invalid("\(name) is required.") }
        return value
    }

    private func memoryString(_ name: String, in arguments: JSONValue, required: Bool = false) throws -> String? {
        if let value = arguments[name]?.stringValue { return value }
        if required || arguments[name] != nil { throw MemoryValidation.invalid("\(name) must be a string.") }
        return nil
    }

    private func memoryObject(_ name: String, in arguments: JSONValue, required: Bool = false) throws -> [String: JSONValue] {
        if let value = arguments[name]?.objectValue { return value }
        if required || arguments[name] != nil { throw MemoryValidation.invalid("\(name) must be a JSON object.") }
        return [:]
    }
}

