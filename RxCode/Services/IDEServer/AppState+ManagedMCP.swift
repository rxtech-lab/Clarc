import Foundation
import RxCodeCore

extension AppState {
    struct ManagedMCPBinding {
        let agentID: String
        let projectID: UUID?
    }

    static func mcpAgentID(provider: AgentProvider, acpClientID: String? = nil, profileID: UUID? = nil) -> String {
        if let profileID { return "profile:\(profileID.uuidString)" }
        if provider == .acp, let acpClientID { return "acp:\(acpClientID)" }
        return provider.rawValue
    }

    func bindManagedMCP(sessionKey: String, projectID: UUID?, provider: AgentProvider,
                        acpClientID: String? = nil, profileID: UUID? = nil) {
        managedMCPBindings[sessionKey] = ManagedMCPBinding(
            agentID: Self.mcpAgentID(provider: provider, acpClientID: acpClientID, profileID: profileID),
            projectID: projectID
        )
    }

    func managedMCPScope(sessionKey: String) -> MCPService.ToolScope? {
        let resolved = resolveCurrentSessionId(sessionKey)
        guard let binding = managedMCPBindings[sessionKey] ?? managedMCPBindings[resolved] else { return nil }
        let projectID = projectID(forPromptSession: sessionKey) ?? binding.projectID
        let projectPath = projectID.flatMap { id in sessionProjects.first { $0.id == id }?.path }
        if projectID != nil, projectPath == nil { return nil }
        let assigned = activeAssignment(forSession: sessionKey)?.job.agentId
        let agentID = assigned.map { Self.mcpAgentID(provider: .localAgent, profileID: $0) } ?? binding.agentID
        return .init(agentID: agentID, projectPath: projectPath)
    }

    func managedMCPTools(sessionKey: String) async -> [IDETool] {
        guard let scope = managedMCPScope(sessionKey: sessionKey) else { return [] }
        let tools = await mcp.routedTools(in: scope)
        return managedMCPScope(sessionKey: sessionKey) == scope ? tools : []
    }

    func dispatchManagedMCP(name: String, arguments: JSONValue, sessionKey: String) async throws -> JSONValue {
        guard let scope = managedMCPScope(sessionKey: sessionKey), let input = arguments.objectValue else {
            throw IDEToolError.notSupported("MCP tools are unavailable in this session.")
        }
        return try await mcp.callRoutedTool(name, arguments: input, in: scope) { [weak self] in
            guard await self?.managedMCPScope(sessionKey: sessionKey) == scope else {
                throw IDEToolError.notSupported("The agent or project for this MCP call changed.")
            }
        }
    }
}
