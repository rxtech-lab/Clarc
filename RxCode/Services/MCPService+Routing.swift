import CryptoKit
import Foundation
import RxCodeCore
import os

extension MCPService {
    struct ToolScope: Sendable, Equatable {
        let agentID: String
        let projectPath: String?
    }

    // The name stays within provider limits and is independent of the server's display name.
    nonisolated static func routedToolName(serverID: UUID, tool: String) -> String {
        let identity = SHA256.hash(data: Data("\(serverID.uuidString):\(tool)".utf8))
            .prefix(12).map { String(format: "%02x", $0) }.joined()
        let label = tool.utf8.prefix(28).map { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) ? byte : 95
        }
        return "mcp_route_\(identity)_\(String(decoding: label, as: UTF8.self))"
    }

    func routedTools(in scope: ToolScope) async -> [IDETool] {
        let servers = agentRecords(agentID: scope.agentID, projectPath: scope.projectPath)
        return await withTaskGroup(of: [IDETool].self) { group in
            for server in servers {
                group.addTask { await self.discoverTools(server, in: scope) }
            }
            var tools: [IDETool] = []
            for await list in group { tools += list }
            return tools.sorted { $0.name < $1.name }
        }
    }

    private func discoverTools(_ server: MCPServerRecord, in scope: ToolScope) async -> [IDETool] {
        guard let serverID = server.stableID else { return [] }
        do {
            let connection = try await appConnection(for: server, projectPath: scope.projectPath,
                                                     agentID: scope.agentID, timeoutSeconds: 3)
            let descriptors = try await connection.nativeToolDescriptors()
            return descriptors.compactMap { descriptor in
                guard Self.permitsModelCall(descriptor), let tool = descriptor["name"]?.stringValue, let schema = descriptor["inputSchema"] else { return nil }
                let name = Self.routedToolName(serverID: serverID, tool: tool)
                routedToolOrigins[name] = (serverID, tool)
                return IDETool(name: name,
                               description: "\(server.name) · \(tool). " + (descriptor["description"]?.stringValue ?? ""),
                               visibility: .alwaysIDEOnly, inputSchema: schema)
            }
        } catch {
            routeLogger.info("MCP discovery failed for \(server.name, privacy: .public): \(error.localizedDescription, privacy: .private)")
            return []
        }
    }

    func callRoutedTool(_ name: String, arguments: [String: JSONValue], in scope: ToolScope,
                        validateScope: @escaping @Sendable () async throws -> Void) async throws -> JSONValue {
        guard let (serverID, tool) = routedToolOrigins[name],
              let record = agentRecords(agentID: scope.agentID, projectPath: scope.projectPath)
                .first(where: { $0.stableID == serverID }) else {
            throw IDEToolError.notSupported("This MCP tool is unavailable. Check the agent's MCP Servers switches and the project's MCP settings, then refresh the tool list.")
        }
        let connection = try await appConnection(for: record, projectPath: scope.projectPath,
                                                 agentID: scope.agentID, validateScope: validateScope)
        return try await connection.callNativeTool(tool, arguments: arguments, forModel: true)
    }

    nonisolated static func permitsModelCall(_ descriptor: JSONValue) -> Bool {
        guard let visibility = descriptor["_meta"]?["ui"]?["visibility"] else { return true }
        return visibility.arrayValue?.contains(.string("model")) == true
    }

    func routedToolOrigin(_ name: String, records: [MCPServerRecord], projectPath: String?) async -> (MCPServerRecord, String)? {
        if let (id, tool) = routedToolOrigins[name], let record = records.first(where: { $0.stableID == id }) {
            return (record, tool)
        }
        // Resolve a saved tool call after a restart by matching its stable descriptor.
        for record in records where record.isEnabled(for: projectPath) {
            guard let id = record.stableID,
                  let connection = try? await appConnection(for: record, projectPath: projectPath, timeoutSeconds: 3),
                  let descriptors = try? await connection.nativeToolDescriptors(),
                  let tool = descriptors.compactMap({ $0["name"]?.stringValue })
                    .first(where: { Self.routedToolName(serverID: id, tool: $0) == name }) else { continue }
            routedToolOrigins[name] = (id, tool)
            return (record, tool)
        }
        return nil
    }
}
