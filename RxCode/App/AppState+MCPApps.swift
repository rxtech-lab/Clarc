import Foundation
import RxCodeCore

@MainActor
private enum MCPAppToolCache {
    struct Key: Hashable {
        let service: ObjectIdentifier
        let server: String
        let projectPath: String?
    }

    struct Entry {
        let id = UUID()
        let created = Date()
        let record: MCPServerRecord
        let names: Task<Set<String>, Error>
    }

    static var entries: [Key: Entry] = [:]
}

extension AppState {
    func loadMCPApp(for toolCall: ToolCall, projectPath: String?, sessionKey: String) async throws -> MCPAppResource? {
        let records = try await mcp.globalRecords()
        let route = toolCall.name.hasPrefix("mcp__rxcode-ide__")
            ? String(toolCall.name.dropFirst("mcp__rxcode-ide__".count)) : toolCall.name
        let origin = if route.hasPrefix("mcp_route_") {
            await mcp.routedToolOrigin(route, records: records, projectPath: projectPath)
        } else {
            Self.mcpAppOrigin(for: toolCall, records: records)
        }
        let agentID = managedMCPScope(sessionKey: sessionKey)?.agentID
            ?? agentContext(forSession: sessionKey).map { Self.mcpAgentID(provider: .localAgent, profileID: $0.agent.id) }
            ?? sessionStates[resolveCurrentSessionId(sessionKey)].flatMap { state in
                state.agentProvider.map { Self.mcpAgentID(provider: $0, acpClientID: state.acpClientId) }
            }
        guard let (record, tool) = origin,
              record.isEnabled(for: projectPath),
              agentID.map({ record.isEnabled(forAgent: $0) }) ?? true,
              try await mcpAppToolNames(record: record, projectPath: projectPath).contains(tool) else { return nil }

        let connection = try await mcp.appConnection(for: record, projectPath: projectPath, agentID: agentID)
        return try await connection.load(toolName: tool) { [weak self] action in
            guard let self else { return false }
            // Encode every displayed field together so untrusted values cannot introduce Markdown.
            let summary = JSONValue.object([
                "server": .string(record.name), "project": projectPath.map(JSONValue.string) ?? .null,
                "sourceTool": .string(tool), "toolCallID": .string(toolCall.id), "action": .string(action.actionID),
                "tool": .string(action.toolName), "arguments": .object(action.arguments)
            ]).prettyJSONString
            let indented = summary.components(separatedBy: "\n").map { "    " + $0 }.joined(separator: "\n")
            return await self.requestAgentConfirmation(.init(title: "Allow this MCP App tool call?", message: indented,
                                                            confirmLabel: "Allow"), sessionKey: sessionKey)
        }
    }

    static func mcpAppOrigin(for call: ToolCall, records: [MCPServerRecord]) -> (MCPServerRecord, String)? {
        // Resolve the wire name before inspecting enablement. A disabled longer prefix still owns its call.
        if let record = records.filter({ call.name.hasPrefix("mcp__\($0.name)__") }).max(by: { $0.name.count < $1.name.count }) {
            let tool = String(call.name.dropFirst("mcp__\(record.name)__".count))
            return tool.isEmpty ? nil : (record, tool)
        }
        // Older Codex transcripts could contain just the server name, or the generic item kind.
        guard let server = call.input["server"]?.stringValue,
              call.name == "mcpToolCall" || call.name == "mcp__\(server)",
              let record = records.first(where: { $0.name == server }),
              let tool = call.input["tool"]?.stringValue ?? call.input["name"]?.stringValue, !tool.isEmpty else { return nil }
        return (record, tool)
    }

    private func mcpAppToolNames(record: MCPServerRecord, projectPath: String?) async throws -> Set<String> {
        let key = MCPAppToolCache.Key(service: ObjectIdentifier(mcp), server: record.name, projectPath: projectPath)
        if let entry = MCPAppToolCache.entries[key], entry.record == record, Date().timeIntervalSince(entry.created) < 600 {
            return try await entry.names.value
        }
        let task = Task { [mcp] in
            try await mcp.appConnection(for: record, projectPath: projectPath).appToolNames()
        }
        let entry = MCPAppToolCache.Entry(record: record, names: task)
        MCPAppToolCache.entries[key] = entry
        do { return try await task.value } catch {
            if MCPAppToolCache.entries[key]?.id == entry.id { MCPAppToolCache.entries[key] = nil }
            throw error
        }
    }
}
