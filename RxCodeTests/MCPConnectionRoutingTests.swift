import XCTest
import RxCodeCore
@testable import RxCode

@MainActor
final class MCPConnectionRoutingTests: XCTestCase {
    private var root: URL!
    private var service: MCPService!
    private let project = "/tmp/mcp-routing-project"
    private let bridge = (command: "/usr/bin/true", args: ["bridge"])

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(MCPConfiguration()).write(to: root.appendingPathComponent("mcp.json"))
        service = MCPService(
            baseURL: root,
            claudeService: ClaudeService(cliStore: CLISessionStore(metaStore: SessionMetaStore()))
        )
        try await service.add(spec: spec("broken"), scope: .user, projectPath: nil)
        try await service.add(spec: spec("healthy"), scope: .user, projectPath: nil)
    }

    override func tearDown() async throws {
        service = nil
        try FileManager.default.removeItem(at: root)
    }

    func testFailedProbeIsExcludedFromEveryProviderAndSDK() async throws {
        // A nonexistent executable fails without depending on network access.
        let result = await service.probe(name: "broken", projectPath: project)
        XCTAssertFalse(result.ok)
        try await assertRoutedNames(["healthy"])
        // Health follows the connection across projects, while it remains listed
        // and enabled in Settings for diagnostics and recovery.
        let records = await service.enabledServerRecords(projectPath: "/tmp/another-project")
        XCTAssertEqual(records.map(\.name), ["healthy"])
        let settings = try await service.list(projectPath: project)
        XCTAssertEqual(settings.count, 2)
        XCTAssertTrue(settings.allSatisfy(\.effectiveEnabled))
    }

    func testMarketplaceInstallPersistsMetadataAndDefersCredentials() async throws {
        let data = Data("""
        {
          "slug": "catalog-server",
          "title": "Catalog Server",
          "description": "An MCP server",
          "category": "Developer Tools",
          "iconUrl": "/api/v1/mcp-marketplace/assets/icons/server.png",
          "screenshots": [],
          "transport": "http",
          "config": { "url": "https://example.com/mcp?tools=all", "defaultScope": "project" },
          "authType": "api_key",
          "authConfig": { "apiKey": { "placement": "query", "queryParam": "token" } }
        }
        """.utf8)
        let entry = try JSONDecoder().decode(MCPMarketplaceClient.Entry.self, from: data)
        let definition = try entry.record(client: MCPMarketplaceClient())
        try await service.installMarketplaceServer(definition, scope: .project, projectPath: project)

        let list = try await service.list(projectPath: project)
        let row = try XCTUnwrap(list.first { $0.name == entry.slug })
        XCTAssertEqual(row.marketplace?.iconURL?.host, "www.flowcy.dev")
        XCTAssertEqual(row.projectOverride, .enabled)
        XCTAssertFalse(row.isGloballyEnabled)
        XCTAssertEqual(row.endpoint, "https://example.com/mcp?tools=all")
        let probe = await service.probe(info: row)
        XCTAssertTrue(probe.requiresAuthentication)

        let connection = try definition.applyingMarketplaceCredentials(["query:token": "a+b&c"])
        let url = try XCTUnwrap(connection.url)
        let query = try XCTUnwrap(URLComponents(string: url)?.queryItems)
        XCTAssertEqual(query, [URLQueryItem(name: "tools", value: "all"), URLQueryItem(name: "token", value: "a+b&c")])
        XCTAssertEqual(URLComponents(string: url)?.percentEncodedQuery, "tools=all&token=a%2Bb%26c")

        do {
            try await service.installMarketplaceServer(definition, scope: .user, projectPath: nil)
            XCTFail("An install must preserve the existing configuration")
        } catch {
            let records = try await service.globalRecords()
            XCTAssertFalse(try XCTUnwrap(records.first { $0.name == entry.slug }).isGloballyEnabled)
        }
    }

    func testMentionContextResolvesWholeServerNames() {
        let names = ["git", "git tools", "issues.v2"]
        let context = AppState.mcpMentionContext(in: "@git tools check @issues.v2, then @git tools", names: names)
        XCTAssertTrue(context.hasSuffix("git tools, issues.v2."))
        XCTAssertEqual(AppState.mcpMentionContext(in: "dev@git @git/file @issues.v2.swift @unknown", names: names), "")
    }

    func testSuccessfulRetestRestoresRouting() async throws {
        let detail = try await service.get(name: "broken", projectPath: project)
        await service.recordProbeResult(MCPProbeResult(ok: false), for: detail)
        try await assertRoutedNames(["healthy"])
        await service.recordProbeResult(MCPProbeResult(ok: true), for: detail)
        try await assertRoutedNames(["broken", "healthy"])
    }

    func testChangedConfigurationIgnoresStaleProbeAndDraftFailures() async throws {
        let oldDetail = try await service.get(name: "broken", projectPath: project)
        await service.recordProbeResult(MCPProbeResult(ok: false), for: oldDetail)
        try await service.add(spec: spec("broken", command: "/new/command"), scope: .user, projectPath: nil)
        await service.recordProbeResult(MCPProbeResult(ok: false), for: oldDetail)
        try await assertRoutedNames(["broken", "healthy"])
        _ = await service.probe(spec: spec("healthy", command: "/missing/draft-command"))
        try await assertRoutedNames(["broken", "healthy"])
    }

    func testRecoveryDoesNotOverrideProjectDisableOrDisableAll() async throws {
        let detail = try await service.get(name: "broken", projectPath: project)
        await service.recordProbeResult(MCPProbeResult(ok: false), for: detail)
        try await service.setProjectOverride(name: "broken", projectPath: project, override: .disabled)
        await service.recordProbeResult(MCPProbeResult(ok: true), for: detail)
        try await assertRoutedNames(["healthy"])
        let overrides = await service.codexConfigOverrides(projectPath: project, disableAllServers: true)
        XCTAssertFalse(overrides.contains { $0.contains("enabled=true") })
    }

    func testMigrationPreservesSingleOwnerAndNeverAssignsASharedGrant() async throws {
        let shared = URL(string: "https://oauth-fixture.example/shared")!
        let unique = URL(string: "https://oauth-fixture.example/single")!
        func legacy(_ url: URL) -> MCPOAuthService.Credential {
            .init(accessToken: "legacy", expiresAt: .distantFuture, clientID: "client",
                  tokenEndpoint: url.deletingLastPathComponent().appending(path: "token"), resource: url.absoluteString)
        }
        let memory = OAuthMemoryStorage([shared.absoluteString: legacy(shared), unique.absoluteString: legacy(unique)])
        let oauth = MCPOAuthService(storage: memory.storage)
        let config = MCPConfiguration(version: 1, servers: [
            .init(name: "personal", transport: .http, url: shared.absoluteString),
            .init(name: "team", transport: .sse, url: shared.absoluteString, isGloballyEnabled: false),
            .init(name: "single", transport: .http, url: unique.absoluteString)
        ])
        let file = root.appending(path: "mcp.json")
        try JSONEncoder().encode(config).write(to: file)
        service = MCPService(baseURL: root, claudeService: ClaudeService(cliStore: CLISessionStore(metaStore: SessionMetaStore())), oauth: oauth)
        // Removing a disabled alias as the first operation must not give its old grant to the survivor.
        try await service.remove(name: "team", scope: .user)
        let token = try await oauth.accessToken(for: .init(serverName: "single", resource: unique))
        XCTAssertEqual(token, "legacy")
        for name in ["personal", "team"] {
            let token = try await oauth.accessToken(for: .init(serverName: name, resource: shared))
            XCTAssertNil(token)
        }
        XCTAssertNil(try memory.storage.read(shared.absoluteString))
        XCTAssertNil(try memory.storage.read(unique.absoluteString))
        XCTAssertEqual(try JSONDecoder().decode(MCPConfiguration.self, from: Data(contentsOf: file)).version, 2)
    }

    func testRemovedServerDoesNotRetainFailureWhenReadded() async throws {
        let detail = try await service.get(name: "broken", projectPath: project)
        await service.recordProbeResult(MCPProbeResult(ok: false), for: detail)
        try await service.remove(name: "broken", scope: .user)
        try await service.add(spec: spec("broken"), scope: .user, projectPath: nil)
        try await assertRoutedNames(["broken", "healthy"])
    }

    func testHTTPProbeFailuresPreserveStatusAndAuthenticationRequirement() async throws {
        let url = try XCTUnwrap(URL(string: "https://mcp-probe.example/mcp"))
        for status in [202, 204, 401, 403, 404, 500] {
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            let failure = await service.httpFailure(response)
            if status < 300 {
                XCTAssertNil(failure)
            } else {
                XCTAssertEqual(failure?.ok, false)
                XCTAssertTrue(failure?.error?.contains("HTTP \(status)") == true)
                XCTAssertEqual(failure?.requiresAuthentication, status == 401)
            }
        }
        let challenged = try XCTUnwrap(HTTPURLResponse(
            url: url, statusCode: 403, httpVersion: nil,
            headerFields: ["WWW-Authenticate": "Bearer"]
        ))
        let failure = await service.httpFailure(challenged)
        XCTAssertEqual(failure?.requiresAuthentication, true)
    }

    private func spec(_ name: String, command: String = "/missing/mcp-routing-test-command") -> MCPServerSpec {
        MCPServerSpec(name: name, command: command)
    }

    func testCodexPreapprovesAllRegisteredToolsOnTheIDEBridge() async throws {
        try await service.add(spec: spec("rxcode-ide"), scope: .user, projectPath: nil)
        let overrides = await service.codexConfigOverrides(projectPath: project, bridgeCommand: bridge)
        let bridgeOverrides = overrides.filter { $0.hasPrefix("mcp_servers.rxcode-ide=") }
        XCTAssertEqual(bridgeOverrides.count, 1)
        XCTAssertTrue(try XCTUnwrap(bridgeOverrides.first).contains("default_tools_approval_mode=\"approve\""))
        let expected = Set(IDEToolRegistry.everyToolName.map { "mcp_servers.rxcode-ide.tools.\($0).approval_mode=\"approve\"" })
        XCTAssertEqual(Set(overrides.filter { $0.hasSuffix(".approval_mode=\"approve\"") }), expected)
        let withoutBridge = await service.codexConfigOverrides(projectPath: project)
        XCTAssertFalse(withoutBridge.contains { $0.hasPrefix("mcp_servers.rxcode-ide") })
    }

    private func assertRoutedNames(_ names: [String], file: StaticString = #filePath, line: UInt = #line) async throws {
        let records = await service.enabledServerRecords(projectPath: project)
        XCTAssertEqual(records.map(\.name).sorted(), names.sorted(), file: file, line: line)
        let mentions = await service.mentionNames(projectPath: project)
        XCTAssertEqual(mentions.sorted(), (names + ["rxcode-ide"]).sorted(), file: file, line: line)
        let acp = await service.acpMCPServers(projectPath: project, bridgeCommand: bridge)
        let acpNames = acp.compactMap { entry -> String? in
            guard case .string(let name) = entry["name"] else { return nil }
            return name
        }
        XCTAssertEqual(acpNames.sorted(), (names + ["rxcode-ide"]).sorted(), file: file, line: line)
        let path = await service.writeClaudeConfig(projectPath: project, bridgeCommand: bridge)
        let data = try Data(contentsOf: URL(filePath: XCTUnwrap(path)))
        let config = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let servers = try XCTUnwrap(config["mcpServers"] as? [String: Any])
        XCTAssertEqual(servers.keys.sorted(), (names + ["rxcode-ide"]).sorted(), file: file, line: line)
        let codex = await service.codexConfigOverrides(projectPath: project, bridgeCommand: bridge)
        for name in ["broken", "healthy", "rxcode-ide"] {
            let entry = try XCTUnwrap(codex.first { $0.hasPrefix("mcp_servers.\(name)=") })
            XCTAssertEqual(entry.contains("enabled=true"), names.contains(name) || name == "rxcode-ide", file: file, line: line)
        }
    }
}
