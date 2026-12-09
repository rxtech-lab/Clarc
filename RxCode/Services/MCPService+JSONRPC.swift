import Foundation
import RxCodeCore

extension MCPService {
    // MARK: - JSON-RPC payloads

    nonisolated func initializeRequest(id: Int) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": id,
            "method": "initialize",
            "params": [
                "protocolVersion": "2025-06-18",
                "capabilities": [String: Any](),
                "clientInfo": [
                    "name": "RxCode",
                    "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
                ]
            ]
        ]
    }

    nonisolated func initializedNotification() -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "method": "notifications/initialized"
        ]
    }

    nonisolated func toolsListRequest(id: Int) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": id,
            "method": "tools/list"
        ]
    }

    nonisolated func parseInitializeResponse(_ json: [String: Any]?) -> (String?, String?) {
        guard let result = json?["result"] as? [String: Any],
              let info = result["serverInfo"] as? [String: Any] else {
            return (nil, nil)
        }
        return (info["name"] as? String, info["version"] as? String)
    }

    nonisolated func parseToolsListResponse(_ json: [String: Any]?) -> [MCPTool] {
        guard let result = json?["result"] as? [String: Any],
              let tools = result["tools"] as? [[String: Any]] else {
            return []
        }
        return tools.compactMap { dict in
            guard let name = dict["name"] as? String else { return nil }
            func schema(_ key: String) -> JSONValue? {
                guard let object = dict[key],
                      let data = try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed]) else { return nil }
                return try? JSONDecoder().decode(JSONValue.self, from: data)
            }
            return MCPTool(name: name, description: dict["description"] as? String,
                           inputSchema: schema("inputSchema"), outputSchema: schema("outputSchema"))
        }
    }

    nonisolated static func writeJSONRPC(_ object: [String: Any], to handle: FileHandle) throws {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        // The throwing API reports EPIPE as an error; the legacy `write(_:)`
        // raises an Objective-C exception that crashes the app.
        try handle.write(contentsOf: data)
    }

    nonisolated static func parseJSONObject(_ line: String) -> [String: Any]? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
