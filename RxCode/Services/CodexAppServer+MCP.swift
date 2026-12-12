import Foundation
import RxCodeCore

extension CodexAppServer {
    nonisolated static let computerUsePluginID = "unified-computer-use@openai-bundled"
    nonisolated static let computerUseServerName = "cua_repl"

    private nonisolated static let remoteFeatureDisables = [
        "-c", "features.apps=false",
        "-c", "features.remote_plugin=false"
    ]

    /// Thread overrides replace the MCP table, so even disabled servers need their transport.
    static func bridgedThreadConfig(from config: JSONValue?, requireBridge: Bool = true) -> [String: JSONValue]? {
        guard config?.objectValue != nil else { return nil }
        let effective = config?["mcp_servers"]?.objectValue ?? [:]
        guard !requireBridge || effective["rxcode-ide"]?["command"]?.stringValue != nil else { return nil }
        var servers: [String: JSONValue] = [:]
        for (name, value) in effective {
            guard let entry = value.objectValue else { return nil }
            // config/read returns unset options such as tool_timeout_sec as null.
            // Omit them when Codex converts this request back into TOML.
            var fields = entry.filter { !$0.value.isNull }
            if !requireBridge || name != "rxcode-ide" { fields["enabled"] = .bool(false) }
            servers[name] = .object(fields)
        }
        var overrides: [String: JSONValue] = ["mcp_servers": .object(servers)]
        if let plugins = config?["plugins"]?.objectValue, !plugins.isEmpty {
            overrides["plugins"] = .object(plugins.mapValues(Self.withoutNulls))
        }
        return overrides
    }

    struct BridgedMCPInventory {
        enum Step: Equatable {
            /// Request the next inventory page with this cursor.
            case nextPage(String)
            /// The bridge is still starting; re-request the inventory from the first page.
            case retry
            /// The inventory is isolated and the bridge is connected.
            case ready
        }

        /// Interval between inventory polls while the bridge starts.
        static let retryDelay: Duration = .milliseconds(250)
        /// Codex starts MCP servers asynchronously after `thread/start`; allow
        /// the bridge about 20 seconds to connect before failing the turn.
        static let maxRetries = 80

        var requiresBridge = true
        var allowsComputerUse = false
        private var hasConnectedIDEBridge = false
        private var hasPendingIDEBridge = false
        private var cursors = Set<String>()
        private(set) var retries = 0

        mutating func advance(after page: JSONValue, cwd: String) throws -> Step {
            func failure(_ detail: String) -> CodexError {
                .startupFailed(method: "mcpServerStatus/list", directory: cwd, detail: detail + " Update Codex in Settings → Agent and retry.")
            }

            guard let servers = page["data"]?.arrayValue else { throw failure("Missing MCP server inventory.") }
            for server in servers {
                let name = server["name"]?.stringValue ?? "(unknown)"
                let status = server["runtimeStatus"]?.stringValue ?? "unknown"
                if allowsComputerUse, name == CodexAppServer.computerUseServerName,
                   server["pluginId"]?.stringValue == CodexAppServer.computerUsePluginID {
                    // The optional plugin may start lazily or be unavailable on this Mac.
                    continue
                }
                let isBridge = requiresBridge && name == "rxcode-ide" && server["pluginId"]?.stringValue == nil
                if isBridge, status == "connected" {
                    hasConnectedIDEBridge = true
                } else if isBridge, status == "starting" || status == "notStarted" {
                    hasPendingIDEBridge = true
                } else if status != "disabled" {
                    throw failure("Unexpected MCP connection state for \(name): \(status).")
                }
            }
            if let cursor = page["nextCursor"], !cursor.isNull {
                guard let value = cursor.stringValue, !value.isEmpty, cursors.insert(value).inserted else {
                    throw failure("Invalid MCP inventory cursor.")
                }
                return .nextPage(value)
            }
            if requiresBridge, !hasConnectedIDEBridge, hasPendingIDEBridge {
                guard retries < Self.maxRetries else {
                    throw failure("Timed out waiting for the RxCode tool connection to start.")
                }
                retries += 1
                hasPendingIDEBridge = false
                cursors.removeAll()
                return .retry
            }
            guard !requiresBridge || hasConnectedIDEBridge else { throw failure("The RxCode tool connection is unavailable.") }
            return .ready
        }
    }

    /// Query the effective configuration and installed plugin manifests before
    /// opening a thread. These metadata RPCs do not initialize MCP transports.
    func mcpLaunchOverrides(
        binary: String, cwd: String, overrides: [String], allowsComputerUse: Bool = false, computerUsePluginOnly: Bool = false
    ) async throws -> [String] {
        let discoveryID = UUID()
        let handles = try await spawnAppServer(
            binary: binary,
            streamId: discoveryID,
            cwd: cwd,
            configOverrides: overrides + Self.remoteFeatureDisables
        )
        defer {
            finalize(streamId: discoveryID)
            _ = consumeStderr(for: discoveryID)
        }
        return try await withThrowingTaskGroup(of: [String].self) { group in
            group.addTask {
                try await self.readMCPLaunchOverrides(stdin: handles.stdin, stdout: handles.stdout.fileHandleForReading,
                                                      cwd: cwd, requireBridge: Self.includesIDEServer(overrides),
                                                      allowsComputerUse: allowsComputerUse, computerUsePluginOnly: computerUsePluginOnly)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(15))
                throw Self.mcpStartupError(cwd, "Timed out reading MCP and plugin settings.")
            }
            defer { group.cancelAll() }
            guard let values = try await group.next() else { throw CancellationError() }
            return values
        }
    }

    private nonisolated func readMCPLaunchOverrides(
        stdin: FileHandle, stdout: FileHandle, cwd: String, requireBridge: Bool,
        allowsComputerUse: Bool, computerUsePluginOnly: Bool
    ) async throws -> [String] {
        var lines = stdout.lineStream().makeAsyncIterator()
        var id = 0
        func request(_ method: String, params: [String: JSONValue]) async throws -> JSONValue {
            id += 1
            try Self.writeJSONLine(Self.request(id: id, method: method, params: params), to: stdin)
            while let line = await lines.next() {
                guard let reply = Self.decodeObject(line), Self.idString(reply["id"]) == String(id), reply["method"] == nil else { continue }
                guard let result = reply["result"], !result.isNull else {
                    throw Self.mcpStartupError(cwd, "Codex could not read \(method).")
                }
                return result
            }
            try Task.checkCancellation()
            throw Self.mcpStartupError(cwd, "Codex closed while reading \(method).")
        }

        _ = try await request("initialize", params: initializeParams())
        try Self.writeJSONLine(Self.notification(method: "initialized", params: [:]), to: stdin)
        guard let config = try await request("config/read", params: ["cwd": .string(cwd)])["config"]?.objectValue else {
            throw Self.mcpStartupError(cwd, "Codex did not return its effective configuration.")
        }
        let configured = config["mcp_servers"]?.objectValue ?? [:]
        var launchServers = configured.mapValues { server -> JSONValue in
            let transport: [String: JSONValue] = server["url"]?.stringValue == nil
                ? ["command": "/usr/bin/false"] : ["url": "http://127.0.0.1:1/"]
            return .object(transport.merging(["enabled": false, "required": false]) { _, value in value })
        }
        if requireBridge {
            guard let bridge = configured["rxcode-ide"], bridge["command"]?.stringValue != nil else {
                throw Self.mcpStartupError(cwd, "Codex did not load the RxCode tool connection.")
            }
            launchServers["rxcode-ide"] = Self.withoutNulls(bridge)
        }
        // Codex's dotted CLI keys split on literal periods, including inside
        // quoted identifiers. Inline TOML preserves server and plugin IDs.
        // Codex Apps and remote plugins contribute catalog-backed MCP registrations
        // independently of local plugin manifests, and reading remote plugin details
        // makes per-plugin network calls that can time out or 404.
        var pairs = ["-c", "mcp_servers=\(Self.inlineTOML(.object(launchServers)))"] + Self.remoteFeatureDisables
        if config["features"]?["plugins"]?.boolValue == false { return pairs }
        var plugins: [String: JSONValue] = [:]
        let installed = try await request("plugin/installed", params: ["cwds": .array([.string(cwd)])])
        guard let marketplaces = installed["marketplaces"]?.arrayValue,
              installed["marketplaceLoadErrors"]?.arrayValue?.isEmpty != false else {
            throw Self.mcpStartupError(cwd, "Codex could not enumerate its installed plugins.")
        }
        // Bundled plugins can also be loaded from the effective config when
        // their marketplace is missing from plugin/installed.
        let configuredPlugins = config["plugins"]?.objectValue ?? [:]
        if computerUsePluginOnly {
            for id in configuredPlugins.keys where id != Self.computerUsePluginID {
                plugins[id] = .object(["enabled": false])
            }
        }
        let computerUsePolicy: JSONValue = allowsComputerUse
            ? ["default_tools_approval_mode": "prompt"] : ["enabled": false]
        if configuredPlugins[Self.computerUsePluginID] != nil {
            plugins[Self.computerUsePluginID] = ["mcp_servers": [Self.computerUseServerName: computerUsePolicy]]
        }
        var pendingReads: [String: String] = [:]
        for marketplace in marketplaces {
            for plugin in marketplace["plugins"]?.arrayValue ?? [] where plugin["enabled"]?.boolValue == true {
                guard let pluginID = plugin["id"]?.stringValue, let name = plugin["name"]?.stringValue else {
                    throw Self.mcpStartupError(cwd, "An enabled Codex plugin has no identifier.")
                }
                if computerUsePluginOnly, pluginID != Self.computerUsePluginID {
                    plugins[pluginID] = .object(["enabled": false])
                    continue
                }
                var params: [String: JSONValue] = ["pluginName": .string(name)]
                if let path = marketplace["path"]?.stringValue {
                    params["marketplacePath"] = .string(path)
                } else {
                    params["remoteMarketplaceName"] = marketplace["name"]
                }
                id += 1
                try Self.writeJSONLine(Self.request(id: id, method: "plugin/read", params: params), to: stdin)
                pendingReads[String(id)] = pluginID
            }
        }
        while !pendingReads.isEmpty {
            guard let line = await lines.next() else {
                try Task.checkCancellation()
                throw Self.mcpStartupError(cwd, "Codex closed while reading plugin/read.")
            }
            guard let reply = Self.decodeObject(line),
                  let replyID = Self.idString(reply["id"]),
                  reply["method"] == nil,
                  let pluginID = pendingReads.removeValue(forKey: replyID) else { continue }
            guard let detail = reply["result"], !detail.isNull else {
                throw Self.mcpStartupError(cwd, "Codex could not read plugin/read.")
            }
            guard let servers = detail["plugin"]?["mcpServers"]?.arrayValue else {
                throw Self.mcpStartupError(cwd, "Could not read MCP server declarations for \(pluginID).")
            }
            var policy: [String: JSONValue] = [:]
            for server in servers {
                guard let name = server.stringValue else {
                    throw Self.mcpStartupError(cwd, "Invalid MCP declaration in \(pluginID).")
                }
                policy[name] = pluginID == Self.computerUsePluginID && name == Self.computerUseServerName
                    ? computerUsePolicy : .object(["enabled": false])
            }
            if !policy.isEmpty { plugins[pluginID] = .object(["mcp_servers": .object(policy)]) }
        }
        if !plugins.isEmpty { pairs += ["-c", "plugins=\(Self.inlineTOML(.object(plugins)))"] }
        return pairs
    }

    nonisolated static func mcpStartupError(_ cwd: String, _ detail: String) -> CodexError {
        .startupFailed(method: "MCP setup", directory: cwd,
                       detail: detail + " Update Codex in Settings → Agent and retry. Check enabled Codex plugins if the problem continues.")
    }

    private nonisolated static func withoutNulls(_ value: JSONValue) -> JSONValue {
        if let object = value.objectValue {
            return .object(object.filter { !$0.value.isNull }.mapValues(withoutNulls))
        }
        return value
    }

    private nonisolated static func inlineTOML(_ value: JSONValue) -> String {
        switch value {
        case .object(let object):
            let fields = object.keys.sorted().compactMap { key -> String? in
                guard let value = object[key], !value.isNull else { return nil }
                return "\(tomlScalar(.string(key)))=\(inlineTOML(value))"
            }
            return "{\(fields.joined(separator: ","))}"
        case .array(let items):
            return "[\(items.map(inlineTOML).joined(separator: ","))]"
        default:
            return tomlScalar(value)
        }
    }
    private nonisolated static func tomlScalar(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? value.rawJSONString
    }

}
