import Foundation
import RxCodeCore
import os

// MARK: - MCPService

/// Manages RxCode-owned MCP server definitions and per-project activation.
///
/// Provider sessions receive only the RxCode bridge.
actor MCPService {

    private let baseURL: URL
    private let claudeService: ClaudeService
    let oauth: MCPOAuthService
    let routeLogger = Logger(subsystem: "com.claudework", category: "MCPRouting")
    var routedToolOrigins: [String: (UUID, String)] = [:]
    private var checkedOAuthMigration = false
    private let logger = Logger(subsystem: "com.claudework", category: "MCPService")
    // Connection health belongs to the connection definition, not the active
    // project. Never forward a known failed connection to an agent runtime.
    var failedConnections: [String: MCPServerDetail] = [:]

    init(baseURL: URL = AppSupport.bundleScopedURL, claudeService: ClaudeService, oauth: MCPOAuthService = .shared) {
        self.baseURL = baseURL
        self.claudeService = claudeService
        self.oauth = oauth
    }

    // MARK: - Errors

    enum MCPError: LocalizedError {
        case parseFailure(String)
        case probeTimeout
        case probeFailed(String)

        var errorDescription: String? {
            switch self {
            case .parseFailure(let detail): return "Could not parse MCP config: \(detail)"
            case .probeTimeout:             return "MCP server did not respond within the timeout."
            case .probeFailed(let detail):  return detail
            }
        }
    }

    // MARK: - List / Get

    func list(projectPath: String?) async throws -> [MCPServerInfo] {
        let config = try loadConfig()
        return config.servers
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { makeInfo(record: $0, projectPath: projectPath) }
    }

    /// Composer discovery must not start OAuth relays or probe a server while typing.
    func mentionNames(projectPath: String?) -> [String] {
        let records = (try? loadConfig().servers) ?? []
        let names = records.filter { isAvailableToAgents($0, projectPath: projectPath) }.map(\.name)
        return Set(names + ["rxcode-ide"]).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Full server records sorted by name. Unlike `list`, this exposes the
    /// command/args/env/headers needed to render an editable form (e.g. on the
    /// mobile MCP screen).
    func globalRecords() async throws -> [MCPServerRecord] {
        try loadConfig().servers
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func get(name: String, projectPath: String?) async throws -> MCPServerDetail {
        guard let record = try loadConfig().servers.first(where: { $0.name == name }) else {
            throw MCPError.parseFailure("MCP server '\(name)' not found")
        }
        return makeDetail(record: record, projectPath: projectPath)
    }

    func get(name: String, scope: MCPScope?, projectPath: String?) async throws -> MCPServerDetail {
        try await get(name: name, projectPath: projectPath)
    }

    // MARK: - Mutations

    func add(spec: MCPServerSpec, scope: MCPScope, projectPath: String?) async throws {
        try await migrateOAuthIfNeeded()
        var config = try loadConfig()
        let name = spec.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw MCPError.parseFailure("Server name is required.") }

        let env = Dictionary(uniqueKeysWithValues: spec.env.compactMap { kv -> (String, String)? in
            let key = kv.key.trimmingCharacters(in: .whitespacesAndNewlines)
            return key.isEmpty ? nil : (key, kv.value)
        })
        let headers = Dictionary(uniqueKeysWithValues: spec.headers.compactMap { kv -> (String, String)? in
            let key = kv.key.trimmingCharacters(in: .whitespacesAndNewlines)
            return key.isEmpty ? nil : (key, kv.value)
        })

        let previousCredentialID = config.servers.first(where: { $0.name == name })?.marketplace?.credentialID
        var record = MCPServerRecord(
            name: name,
            transport: spec.transport,
            url: spec.transport == .stdio ? nil : spec.url.trimmingCharacters(in: .whitespacesAndNewlines),
            command: spec.transport == .stdio ? spec.command.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
            args: spec.args,
            env: env,
            headers: headers,
            isGloballyEnabled: true
        )

        if scope != .user, let projectPath, !projectPath.isEmpty {
            record.isGloballyEnabled = false
            record.projectOverrides[projectPath] = .enabled
        }

        if let index = config.servers.firstIndex(where: { $0.name == name }) {
            let existing = config.servers[index]
            record.projectOverrides = existing.projectOverrides.merging(record.projectOverrides) { _, new in new }
            record.stableID = existing.stableID
            record.disabledAgentIDs = existing.disabledAgentIDs
            if makeDetail(record: existing, projectPath: nil) == makeDetail(record: record, projectPath: nil) {
                record.marketplace = existing.marketplace
                record.cwd = existing.cwd
                record.bearerTokenEnvVar = existing.bearerTokenEnvVar
            }
            if scope == .user {
                record.isGloballyEnabled = existing.isGloballyEnabled
            }
            config.servers[index] = record
        } else {
            config.servers.append(record)
        }

        try saveConfig(config)
        if record.marketplace?.credentialID != previousCredentialID {
            deleteMarketplaceCredentials(previousCredentialID)
        }
        failedConnections.removeValue(forKey: name)
    }

    func installMarketplaceServer(_ definition: MCPServerRecord, scope: MCPScope, projectPath: String?) async throws {
        try await migrateOAuthIfNeeded()
        var config = try loadConfig()
        guard !config.servers.contains(where: { $0.name.caseInsensitiveCompare(definition.name) == .orderedSame }) else {
            throw MCPError.probeFailed("A server with that name is already installed.")
        }
        var record = definition
        if scope != .user, let projectPath, !projectPath.isEmpty {
            record.isGloballyEnabled = false
            record.projectOverrides[projectPath] = .enabled
        }
        config.servers.append(record)
        try saveConfig(config)
    }

    private static let marketplaceKeychainService = "com.rxlab.RxCode.mcp.marketplace"

    func marketplaceCredentials(for metadata: MCPMarketplaceMetadata) -> [String: String] {
        guard let id = metadata.credentialID,
              let data = KeychainHelper.read(service: Self.marketplaceKeychainService, account: id.uuidString) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    func saveMarketplaceCredentials(_ values: [String: String], for server: MCPServerInfo) async throws {
        var config = try loadConfig()
        guard let index = config.servers.firstIndex(where: { $0.name == server.name }),
              var metadata = config.servers[index].marketplace, metadata == server.marketplace else {
            throw MCPError.probeFailed("The server configuration changed. Reopen Authentication and try again.")
        }
        let id = UUID()
        let previousID = metadata.credentialID
        _ = try config.servers[index].applyingMarketplaceCredentials(values)
        try KeychainHelper.save(JSONEncoder().encode(values), service: Self.marketplaceKeychainService, account: id.uuidString)
        metadata.credentialID = id
        config.servers[index].marketplace = metadata
        do {
            try saveConfig(config)
        } catch {
            deleteMarketplaceCredentials(id)
            throw error
        }
        deleteMarketplaceCredentials(previousID)
        failedConnections.removeValue(forKey: server.name)
    }

    private func deleteMarketplaceCredentials(_ id: UUID?) {
        guard let id else { return }
        try? KeychainHelper.delete(service: Self.marketplaceKeychainService, account: id.uuidString)
    }

    private func marketplaceConnection(_ record: MCPServerRecord) throws -> MCPServerRecord {
        guard let metadata = record.marketplace, !metadata.fields.isEmpty else { return record }
        return try record.applyingMarketplaceCredentials(marketplaceCredentials(for: metadata))
    }

    func remove(name: String, scope: MCPScope) async throws {
        try await migrateOAuthIfNeeded()
        var config = try loadConfig()
        let credentialID = config.servers.first(where: { $0.name == name })?.marketplace?.credentialID
        config.servers.removeAll { $0.name == name }
        try saveConfig(config)
        deleteMarketplaceCredentials(credentialID)
        failedConnections.removeValue(forKey: name)
    }

    func setGlobalEnabled(name: String, enabled: Bool) async throws {
        var config = try loadConfig()
        guard let index = config.servers.firstIndex(where: { $0.name == name }) else {
            throw MCPError.parseFailure("MCP server '\(name)' not found")
        }
        config.servers[index].isGloballyEnabled = enabled
        try saveConfig(config)
    }

    func setProjectOverride(name: String, projectPath: String, override: MCPProjectOverride) async throws {
        var config = try loadConfig()
        guard let index = config.servers.firstIndex(where: { $0.name == name }) else {
            throw MCPError.parseFailure("MCP server '\(name)' not found")
        }
        if override == .inherit {
            config.servers[index].projectOverrides.removeValue(forKey: projectPath)
        } else {
            config.servers[index].projectOverrides[projectPath] = override
        }
        try saveConfig(config)
    }

    // MARK: - Agent access and provider bridges

    func setAgentEnabled(serverID: UUID, agentID: String, enabled: Bool) throws {
        var config = try loadConfig()
        guard let index = config.servers.firstIndex(where: { $0.stableID == serverID }) else {
            throw MCPError.probeFailed("This MCP server was removed. Reopen Agent settings.")
        }
        var disabled = config.servers[index].disabledAgentIDs ?? []
        if enabled { disabled.remove(agentID) } else { disabled.insert(agentID) }
        config.servers[index].disabledAgentIDs = disabled.isEmpty ? nil : disabled
        try saveConfig(config)
    }

    func agentRecords(agentID: String, projectPath: String?) -> [MCPServerRecord] {
        ((try? loadConfig().servers) ?? []).filter {
            $0.name != "rxcode-ide" && $0.isEnabled(for: projectPath) && $0.isEnabled(forAgent: agentID)
        }
    }

    func writeClaudeConfig(
        projectPath: String?,
        bridgeCommand: (command: String, args: [String])? = nil,
        role: AgentToolRole = .direct
    ) -> String? {
        do {
            var servers: [String: [String: Any]] = [:]
            if let bridge = bridgeCommand {
                servers["rxcode-ide"] = ["type": "stdio", "command": bridge.command, "args": bridge.args]
            }
            let data = try JSONSerialization.data(withJSONObject: ["mcpServers": servers], options: [.sortedKeys])
            let suffix = bridgeCommand?.args.last.map { "-\($0)" } ?? ""
            return try writeGeneratedConfig(data: data, filename: "claude-mcp\(suffix).json")
        } catch {
            logger.warning("Failed to write Claude MCP config: \(error.localizedDescription)")
            return nil
        }
    }

    func acpMCPServers(
        projectPath: String?,
        bridgeCommand: (command: String, args: [String])? = nil,
        role: AgentToolRole = .direct
    ) -> [JSONValue] {
        guard let bridge = bridgeCommand else { return [] }
        return [.object([
            "name": .string("rxcode-ide"), "command": .string(bridge.command),
            "args": .array(bridge.args.map(JSONValue.string)), "env": .array([])
        ])]
    }

    func codexConfigOverrides(
        projectPath: String?,
        bridgeCommand: (command: String, args: [String])? = nil,
        disableAllServers: Bool = false,
        role: AgentToolRole = .direct
    ) -> [String] {
        guard let bridge = bridgeCommand, !disableAllServers else { return [] }
        let table = "{enabled=true,command=\(tomlString(bridge.command)),args=\(tomlArray(bridge.args))}"
        return ["-c", "mcp_servers.rxcode-ide=\(table)"] + IDEToolRegistry.toolNamesWithoutApproval.sorted().flatMap {
            ["-c", "mcp_servers.rxcode-ide.tools.\($0).approval_mode=\"approve\""]
        }
    }

    func authenticatedDetail(name: String, projectPath: String?) async throws -> MCPServerDetail {
        guard let record = try loadConfig().servers.first(where: { $0.name == name }),
              record.isEnabled(for: projectPath) else {
            throw MCPError.probeFailed("This MCP server is unavailable in the current project.")
        }
        return makeDetail(record: record, projectPath: projectPath)
    }

    /// Pins the connection to its original configuration, project and authorization grant.
    func appConnection(for record: MCPServerRecord, projectPath: String?, agentID: String? = nil,
                       timeoutSeconds: Int = 30, validateScope: @escaping @Sendable () async throws -> Void = {}) async throws -> MCPAppConnection {
        let connectionRecord = try marketplaceConnection(record)
        let detail = makeDetail(record: connectionRecord, projectPath: projectPath)
        var env = detail.env
        var headers = detail.headers
        if detail.transport == .stdio || record.bearerTokenEnvVar != nil {
            env = await claudeService.resolvedEnvironment().merging(env) { _, configured in configured }
        }
        if detail.transport != .stdio, let key = record.bearerTokenEnvVar,
           !headers.keys.contains(where: { $0.caseInsensitiveCompare("Authorization") == .orderedSame }) {
            guard let token = env[key], !token.isEmpty else { throw MCPError.probeFailed("The MCP bearer token is unavailable.") }
            headers["Authorization"] = "Bearer \(token)"
        }
        let generation: UUID?
        if let account = record.oauthAccount {
            try await migrateOAuthIfNeeded()
            if record.marketplace?.authType == "oauth", try await oauth.accessToken(for: account) == nil {
                throw MCPOAuthService.AuthError.invalid("Sign in to use this MCP server.")
            }
            generation = await oauth.authorizationGeneration(for: account)
        } else { generation = nil }
        let connection = MCPAppConnection(detail: MCPServerDetail(name: detail.name, scope: detail.scope, transport: detail.transport,
            url: detail.url, command: detail.command, args: detail.args, env: env, headers: headers,
            projectPath: record.cwd ?? projectPath), timeoutSeconds: timeoutSeconds, oauth: oauth, oauthAccount: record.oauthAccount) { [self] in
            try await validateScope()
            try await validateAppOrigin(record: record, projectPath: projectPath, authorization: generation, agentID: agentID)
        }
        try await validateAppOrigin(record: record, projectPath: projectPath, authorization: generation, agentID: agentID)
        return connection
    }

    private func validateAppOrigin(record: MCPServerRecord, projectPath: String?, authorization: UUID?, agentID: String?) async throws {
        if let account = record.oauthAccount, await oauth.authorizationGeneration(for: account) != authorization {
            throw MCPError.probeFailed("MCP authorization changed. Reopen the App.")
        }
        guard let current = try loadConfig().servers.first(where: { $0.name == record.name }),
              current.stableID == record.stableID, current.isEnabled(for: projectPath),
              agentID.map({ current.isEnabled(forAgent: $0) }) ?? true,
              current.marketplace == record.marketplace,
              current.cwd == record.cwd, current.bearerTokenEnvVar == record.bearerTokenEnvVar,
              makeDetail(record: current, projectPath: projectPath) == makeDetail(record: record, projectPath: projectPath) else {
            throw MCPError.probeFailed("The originating MCP server changed or is unavailable in this project.")
        }
    }

    // MARK: - Probe

    func probe(name: String, projectPath: String?) async -> MCPProbeResult {
        guard let record = try? loadConfig().servers.first(where: { $0.name == name }) else {
            return MCPProbeResult(ok: false, error: "MCP server '\(name)' not found.")
        }
        let original = makeDetail(record: record, projectPath: projectPath)
        guard record.marketplace != nil else { return await probe(detail: original) }

        let result: MCPProbeResult
        do {
            let connection = try marketplaceConnection(record)
            if record.marketplace?.authType == "oauth", let account = record.oauthAccount,
               try await oauth.accessToken(for: oauthAccount(name: name, resource: account.resource)) == nil {
                throw MCPOAuthService.AuthError.invalid("Sign in to use this MCP server.")
            }
            let detail = makeDetail(record: connection, projectPath: projectPath)
            // Keep the resolved credentials out of health snapshots and user-visible errors.
            let tested = await testConnection(detail, cwd: record.cwd, oauthAccount: record.oauthAccount)
            result = tested.ok || tested.requiresAuthentication
                ? tested : MCPProbeResult(ok: false, error: "The marketplace server did not pass the connection test.")
        } catch {
            result = MCPProbeResult(ok: false, error: error.localizedDescription, requiresAuthentication: true)
        }
        if (try? loadConfig().servers.first(where: { $0.name == name })) == record {
            await recordProbeResult(result, for: original)
        }
        return result
    }

    func probe(info: MCPServerInfo) async -> MCPProbeResult {
        await probe(name: info.name, projectPath: info.projectPath)
    }

    func probe(spec: MCPServerSpec) async -> MCPProbeResult {
        let env = Dictionary(uniqueKeysWithValues: spec.env.map { ($0.key, $0.value) })
        let headers = Dictionary(uniqueKeysWithValues: spec.headers.map { ($0.key, $0.value) })
        let detail = MCPServerDetail(
            name: spec.name.isEmpty ? "(untitled)" : spec.name,
            scope: .local,
            transport: spec.transport,
            url: spec.transport == .stdio ? nil : spec.url,
            command: spec.transport == .stdio ? spec.command : nil,
            args: spec.args,
            env: env,
            headers: headers
        )
        return await probe(detail: detail)
    }

    private func probe(detail: MCPServerDetail) async -> MCPProbeResult {
        let result = await testConnection(detail)
        await recordProbeResult(result, for: detail)
        return result
    }

    private func testConnection(_ detail: MCPServerDetail, cwd: String? = nil,
                                oauthAccount: MCPOAuthService.Account? = nil) async -> MCPProbeResult {
        switch detail.transport {
        case .stdio:
            return await probeStdio(detail, cwd: cwd)
        case .http:
            return await probeHTTP(detail, oauthAccount: oauthAccount)
        case .sse:
            do {
                let connection = MCPAppConnection(detail: detail, timeoutSeconds: 10, oauth: oauth, oauthAccount: oauthAccount)
                let descriptors = try await connection.nativeToolDescriptors()
                let tools = descriptors.compactMap { descriptor -> MCPTool? in
                    guard let name = descriptor["name"]?.stringValue else { return nil }
                    return MCPTool(name: name, description: descriptor["description"]?.stringValue,
                                   inputSchema: descriptor["inputSchema"], outputSchema: descriptor["outputSchema"])
                }
                return MCPProbeResult(ok: true, tools: tools)
            } catch {
                return MCPProbeResult(ok: false, error: error.localizedDescription, requiresAuthentication: error is MCPOAuthService.AuthError)
            }
        }
    }

    // MARK: - RxCode Config

    func oauthAccount(name: String, resource: URL) async throws -> MCPOAuthService.Account {
        try await migrateOAuthIfNeeded()
        return .init(serverName: name, resource: resource)
    }

    /// Resolve old URL-only grants against the complete configuration before membership can change.
    private func migrateOAuthIfNeeded() async throws {
        guard !checkedOAuthMigration else { return }
        let config = try loadConfig()
        if config.version == 1 {
            try await oauth.migrateLegacyCredentials(for: config.servers.compactMap(\.oauthAccount))
            var latest = try loadConfig()
            if latest.version == 1 {
                latest.version = 2
                try saveConfig(latest)
            }
        }
        checkedOAuthMigration = true
    }

    private func configURL() -> URL {
        baseURL.appendingPathComponent("mcp.json")
    }

    private func generatedConfigDirectory() -> URL {
        baseURL.appendingPathComponent("GeneratedMCP", isDirectory: true)
    }

    private func loadConfig() throws -> MCPConfiguration {
        let url = configURL()
        guard FileManager.default.fileExists(atPath: url.path) else { return MCPConfiguration() }
        var config = try JSONDecoder().decode(MCPConfiguration.self, from: Data(contentsOf: url))
        var changed = false
        for index in config.servers.indices where config.servers[index].stableID == nil {
            config.servers[index].stableID = UUID()
            changed = true
        }
        if changed { try saveConfig(config) }
        return config
    }

    private func saveConfig(_ config: MCPConfiguration) throws {
        let url = configURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: url, options: .atomic)
    }

    private func writeGeneratedConfig(data: Data, filename: String) throws -> String {
        let dir = generatedConfigDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent(filename)
        try data.write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        return path.path
    }

    private func makeInfo(record: MCPServerRecord, projectPath: String?) -> MCPServerInfo {
        MCPServerInfo(
            name: record.name,
            transport: record.transport,
            endpoint: endpoint(from: record),
            status: .unknown,
            scope: .user,
            projectPath: projectPath,
            isGloballyEnabled: record.isGloballyEnabled,
            projectOverride: record.projectOverride(for: projectPath),
            effectiveEnabled: record.isEnabled(for: projectPath),
            marketplace: record.marketplace
        )
    }

    // MARK: - Probe: stdio

    private func probeStdio(_ detail: MCPServerDetail, cwd: String? = nil) async -> MCPProbeResult {
        guard let command = detail.command, !command.isEmpty else {
            return MCPProbeResult(ok: false, error: "No command configured for stdio transport.")
        }

        let env = await claudeService.resolvedEnvironment().merging(detail.env) { _, new in new }
        let resolvedCommand = resolveCommand(command, env: env) ?? command

        let proc = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let stdinPipe = Pipe()

        proc.executableURL = URL(fileURLWithPath: resolvedCommand)
        proc.arguments = detail.args
        proc.currentDirectoryURL = cwd.map { URL(fileURLWithPath: $0, isDirectory: true) }
        proc.environment = env
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe
        proc.standardInput = stdinPipe

        do {
            try proc.run()
        } catch {
            return MCPProbeResult(ok: false, error: "Failed to spawn: \(error.localizedDescription)")
        }

        let stdinHandle = stdinPipe.fileHandleForWriting
        // A server that exits early must not SIGPIPE the whole app on write.
        _ = fcntl(stdinHandle.fileDescriptor, F_SETNOSIGPIPE, 1)
        // Read stdout through a Dispatch readability source instead of a
        // blocking `availableData` call. The old blocking read pinned a
        // cooperative thread forever when a server never answered, and because
        // `withTaskGroup` waits for every child, the 10 s timeout never
        // returned either: the probe (which repeats every 5 minutes) leaked
        // its child process, pipes, and a Swift concurrency thread each time
        // until the app ran out of threads and descriptors.
        let lines = stdoutPipe.fileHandleForReading.lineStream()
        // Drain stderr so a chatty server can't block on a full pipe.
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            if handle.availableData.isEmpty { handle.readabilityHandler = nil }
        }

        let initializeJSON = initializeRequest(id: 1)
        let initializedJSON = initializedNotification()
        let toolsListJSON = toolsListRequest(id: 2)

        let result = await withTimeout(seconds: 10) { [self] () -> MCPProbeResult in
            // `AsyncStream` iteration ends with nil when the timeout cancels
            // this task, so the probe always unwinds.
            var iterator = lines.makeAsyncIterator()
            func nextResponse(id: Int) async -> [String: Any]? {
                while let line = await iterator.next() {
                    guard let object = Self.parseJSONObject(line) else { continue }
                    // Skip log lines, notifications, and server-initiated requests.
                    if (object["id"] as? Int) == id, object["method"] == nil { return object }
                }
                return nil
            }

            do {
                try Self.writeJSONRPC(initializeJSON, to: stdinHandle)
            } catch {
                return MCPProbeResult(ok: false, error: "stdin write failed: \(error.localizedDescription)")
            }

            guard let initReply = await nextResponse(id: 1) else {
                return MCPProbeResult(ok: false, error: "No response to initialize.")
            }
            let (serverName, serverVersion) = self.parseInitializeResponse(initReply)

            do {
                try Self.writeJSONRPC(initializedJSON, to: stdinHandle)
                try Self.writeJSONRPC(toolsListJSON, to: stdinHandle)
            } catch {
                return MCPProbeResult(ok: false, error: "stdin write failed: \(error.localizedDescription)")
            }

            guard let toolsReply = await nextResponse(id: 2) else {
                return MCPProbeResult(
                    ok: true,
                    serverName: serverName,
                    serverVersion: serverVersion,
                    tools: [],
                    error: "Server did not return a tools list."
                )
            }
            let tools = self.parseToolsListResponse(toolsReply)
            return MCPProbeResult(
                ok: true,
                serverName: serverName,
                serverVersion: serverVersion,
                tools: tools
            )
        }

        try? stdinHandle.close()
        if proc.isRunning {
            proc.terminate()
            let pid = proc.processIdentifier
            Task.detached {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if proc.isRunning { kill(pid, SIGKILL) }
            }
        }
        return result ?? MCPProbeResult(ok: false, error: MCPError.probeTimeout.errorDescription)
    }

    private func resolveCommand(_ command: String, env: [String: String]) -> String? {
        if command.contains("/") {
            return FileManager.default.isExecutableFile(atPath: command) ? command : nil
        }
        guard let path = env["PATH"] else { return nil }
        let fm = FileManager.default
        for dir in path.split(separator: ":") {
            let candidate = "\(dir)/\(command)"
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    private func withTimeout<T: Sendable>(
        seconds: UInt64,
        operation: @escaping @Sendable () async -> T
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }
}
