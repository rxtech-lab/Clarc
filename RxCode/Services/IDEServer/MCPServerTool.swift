nonisolated enum MCPServerTool: String, CaseIterable, Identifiable, Sendable {
    case memorySearch = "memory_search"
    case memoryCreate = "memory_create"
    case memoryUpdate = "memory_update"
    case memoryDelete = "memory_delete"

    var id: String { rawValue }

    var internalName: String {
        switch self {
        case .memorySearch: "ide__memory_search"
        case .memoryCreate: "ide__memory_add"
        case .memoryUpdate: "ide__memory_update"
        case .memoryDelete: "ide__memory_delete"
        }
    }

    var title: String {
        switch self {
        case .memorySearch: "Memory Search"
        case .memoryCreate: "Memory Create"
        case .memoryUpdate: "Memory Update"
        case .memoryDelete: "Memory Delete"
        }
    }

    var summary: String {
        switch self {
        case .memorySearch: "Search saved memories and retrieve matching preferences, facts, and decisions."
        case .memoryCreate: "Create new durable memories."
        case .memoryUpdate: "Update existing durable memories."
        case .memoryDelete: "Delete durable memories."
        }
    }
}
