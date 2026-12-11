import Foundation

extension IDEToolRegistry {
    public static let memoryDatabaseReadTools: Set<String> = ["ide__memory_list_collections", "ide__memory_find_documents", "ide__memory_graph_find"]
    public static let memoryDatabaseWriteTools: Set<String> = [
        "ide__memory_insert_document", "ide__memory_update_document", "ide__memory_delete_document",
        "ide__memory_graph_save_entity", "ide__memory_graph_save_relationship",
    ]

    public static let memoryDatabaseTools: [IDETool] = [
        memoryTool("graph_find", "Find entities by name and see their incoming and outgoing relationships in the local graph. Omit query to see up to 20 entities. Use graph memory for connections between entities.", ["query": "string"]),
        memoryTool("graph_save_entity", "Save an entity in the current local memory graph. Generate a UUID for a new entity or reuse its returned id to rename it.", required: ["id", "name"]),
        memoryTool("graph_save_relationship", "Save a directed relationship between existing graph entity UUIDs. Generate a UUID for a new relationship or reuse its returned id to edit it.", required: ["id", "source", "target", "label"]),
        memoryTool("list_collections", "List collections and record counts in this project and agent's active memory database. Use structured records for facts with fields you will query or update later. Use the existing memory note tools for prose and preferences."),
        memoryTool("find_documents", "Search the active memory database. To find a record by its returned id, use filter {\"_id\":\"record-id\"}. Example field filter {\"device.os\":\"macOS\",\"status\":\"failing\"}. Conditions are ANDed. Supports $eq, $ne, $in, $exists and numeric $gt, $gte, $lt, $lte. Equality to null includes missing fields. Combine $eq:null with $exists:true for explicit null. Sort by a field with {\"field\":\"device.os\",\"descending\":false}. Missing and null sort together, followed by booleans, numbers and UTF-8 strings. Ties sort by _id. Keep the filter and sort unchanged when continuing with page_token.",
                   ["filter": "object", "sort": "object", "limit": "integer", "page_token": "string"], required: ["collection"]),
        memoryTool("insert_document", "Save a JSON record the user asks to remember. Example collection test_results, document {\"platform\":\"macOS\",\"status\":\"failing\",\"test\":\"export\"}. Generate a unique request_id once and reuse it for any retry of this same insert. Optional id is an immutable record ID.",
                   ["id": "string", "request_id": "string", "document": "object"], required: ["collection", "request_id", "document"]),
        memoryTool("update_document", "Edit a record by ID using its last-read revision. Example set {\"status\":\"fixed\"}, unset [\"device.note\"]. Set to null to keep a field with a null value. On revision conflict, use find_documents with filter {\"_id\":\"record-id\"} to reread the record before retrying.",
                   ["revision": "string", "set": "object", "unset": "array"], required: ["collection", "id", "revision"]),
        memoryTool("delete_document", "Delete a record by ID using its last-read revision. After a conflict or an unknown outcome, use find_documents with filter {\"_id\":\"record-id\"} to reread the record.",
                   ["revision": "string"], required: ["collection", "id", "revision"]),
    ]

    private static func memoryTool(_ name: String, _ description: String, _ optional: [String: String] = [:], required: [String] = []) -> IDETool {
        var types = optional
        for name in required where types[name] == nil { types[name] = "string" }
        var properties = types.mapValues { JSONValue.object(["type": .string($0)]) }
        if properties["unset"] != nil { properties["unset"] = ["type": "array", "items": ["type": "string"]] }
        if properties["sort"] != nil {
            properties["sort"] = ["type": "object", "properties": ["field": ["type": "string"], "descending": ["type": "boolean"]],
                                  "required": ["field"], "additionalProperties": false]
        }
        return IDETool(name: "ide__memory_" + name, description: description, visibility: .alwaysIDEOnly,
                       inputSchema: .object(["type": "object", "properties": .object(properties),
                                            "required": .array(required.map(JSONValue.string)), "additionalProperties": false]))
    }
}
