import XCTest
import RxCodeCore
import CryptoKit
import Synchronization
@testable import RxCode

@MainActor
final class MCPOAuthTests: XCTestCase {
    /// Real HTTP through the local Cloudflare simulation; no Keychain or live credentials.
    func testCloudflareUsageRefreshOverHTTP() async throws {
        guard let origin = ProcessInfo.processInfo.environment["CLOUDFLARE_USAGE_SIMULATION_URL"],
              let base = URL(string: origin) else {
            throw XCTSkip("Set CLOUDFLARE_USAGE_SIMULATION_URL to the local Cloudflare simulation.")
        }
        for scenario in ["rejected", "expired", "keep-refresh", "forbidden", "always-401", "refresh-failure", "concurrent"] {
            let endpoint = base.appending(path: "oauth-test/\(scenario)")
            var reset = URLRequest(url: endpoint.appending(path: "reset"))
            reset.httpMethod = "POST"
            _ = try await URLSession.shared.data(for: reset)
            let saved: [String: Any] = ["access_token": "fixture-original", "refresh_token": "fixture-refresh"]
            var data = try JSONSerialization.data(withJSONObject: saved)
            if scenario == "expired" || scenario == "concurrent" {
                data = try JSONSerialization.data(withJSONObject: saved.merging(["expiresAt": -1000]) { $1 })
            }
            let memory = UsageOAuthMemoryStorage(data)
            let service = UsageOAuthTokens(storage: memory.storage, requestURL: { endpoint.appending(path: $0.path) })
            var integration = UsageIntegration(pluginID: "cloudflare", title: "Fixture")
            integration.oauth = .init(clientID: "fixture-client", callbackURL: CloudflareUsageOAuth.callbackURL, scopes: "memberships.read")
            let configuration = integration
            if scenario == "concurrent" {
                try await withThrowingTaskGroup(of: String?.self) { group in
                    for _ in 0..<20 { group.addTask { try await service.accessToken(configuration) } }
                    for try await token in group { XCTAssertEqual(token, "fixture-renewed") }
                }
                let late = try await service.accessToken(integration, rejecting: "fixture-original")
                XCTAssertEqual(late, "fixture-renewed")
            } else {
                do {
                    let accounts = try await service.withAccessToken(integration) { token in
                        try await CloudflareAccounts.list(token: token ?? "", baseURL: endpoint)
                    }
                    XCTAssertFalse(["forbidden", "always-401", "refresh-failure"].contains(scenario))
                    XCTAssertEqual(accounts.first?.id, "fixture-account")
                } catch {
                    XCTAssertTrue(["forbidden", "always-401", "refresh-failure"].contains(scenario), "\(scenario): \(error)")
                }
            }
            let (statsData, _) = try await URLSession.shared.data(from: endpoint.appending(path: "stats"))
            let stats = try XCTUnwrap(JSONSerialization.jsonObject(with: statsData) as? [String: Int])
            XCTAssertEqual(stats["refreshes"], scenario == "forbidden" ? 0 : 1, scenario)
            let expectedReads = ["concurrent": 0, "expired": 1, "forbidden": 1, "refresh-failure": 1][scenario] ?? 2
            XCTAssertEqual(stats["reads"], expectedReads, scenario)
            let stored = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(memory.data)) as? [String: Any])
            XCTAssertEqual(stored["refresh_token"] as? String,
                           ["keep-refresh", "forbidden", "refresh-failure"].contains(scenario) ? "fixture-refresh" : "fixture-rotated")
        }
    }

    func testCloudflareDefaultScopesReachAuthorizationRequest() throws {
        for saved in [nil, UsageOAuthConfiguration(),
                      UsageOAuthConfiguration(clientID: CloudflareUsageOAuth.clientID, scopes: " \n"),
                      UsageOAuthConfiguration(clientID: CloudflareUsageOAuth.clientID,
                                              scopes: "account-analytics.read workers-r2.read zone.read")] {
            let config = CloudflareUsageOAuth.configuration(saved)
            let request = UsageOAuthSignIn.authorizeURL("https://dash.cloudflare.com/oauth2/auth", config: config)
            let components = try XCTUnwrap(URLComponents(url: request.url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(components.queryItems?.first { $0.name == "scope" }?.value,
                           "account-analytics.read workers-r2.read zone.read memberships.read")
        }
    }

    func testCloudflarePreservesExplicitScopesAndCustomClients() {
        let custom = UsageOAuthConfiguration(clientID: "custom", callbackURL: CloudflareUsageOAuth.callbackURL)
        XCTAssertEqual(CloudflareUsageOAuth.configuration(custom), custom)
        let explicit = UsageOAuthConfiguration(clientID: CloudflareUsageOAuth.clientID,
                                              callbackURL: CloudflareUsageOAuth.callbackURL, scopes: "zone.read")
        XCTAssertEqual(CloudflareUsageOAuth.configuration(explicit), explicit)
    }

    func testCloudflareMigratesLegacyCallbackWithoutChangingClientOrScopes() {
        var saved = UsageOAuthConfiguration(clientID: "client", scopes: "account:read")
        let migrated = CloudflareUsageOAuth.configuration(saved)
        XCTAssertEqual(migrated.callbackURL, "http://localhost:47616/oauth/callback")
        XCTAssertEqual(migrated.clientID, saved.clientID)
        XCTAssertEqual(migrated.scopes, saved.scopes)
        saved.callbackURL = "http://127.0.0.1:49152/oauth/callback"
        XCTAssertEqual(CloudflareUsageOAuth.configuration(saved), saved)
    }

    func testCloudflareOnlyAcceptsExplicitHTTPCallbackPortsOnLoopback() {
        XCTAssertEqual(CloudflareUsageOAuth.callbackPort(CloudflareUsageOAuth.callbackURL), 47616)
        XCTAssertEqual(CloudflareUsageOAuth.callbackPort("http://127.0.0.1:49152/oauth/callback"), 49152)
        for invalid in ["rxcode://usage-oauth", "https://localhost:47616/oauth/callback",
                        "http://example.com:47616/oauth/callback", "http://localhost/oauth/callback",
                        "http://localhost:0/oauth/callback", "http://localhost:47616/other",
                        "http://user@localhost:47616/oauth/callback",
                        "http://localhost:47616/oauth/callback?code=forged",
                        "http://localhost:47616/oauth/callback#fragment"] {
            XCTAssertNil(CloudflareUsageOAuth.callbackPort(invalid), invalid)
        }
    }

    private let resource = "https://refresh-fixture.example/mcp"
    private var account: MCPOAuthService.Account { .init(serverName: "oauth", resource: URL(string: resource)!) }

    private func refreshFixture(expiry: Date? = nil, refreshToken: String? = "refresh-original") -> (MCPOAuthService, OAuthMemoryStorage) {
        let saved = MCPOAuthService.Credential(
            accessToken: "original", refreshToken: refreshToken, expiresAt: expiry,
            clientID: "rxcode", tokenEndpoint: URL(string: "https://refresh-fixture.example/token")!, resource: resource
        )
        let storage = OAuthMemoryStorage([account.storageKey: saved])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OAuthFixtureProtocol.self]
        return (MCPOAuthService(session: URLSession(configuration: configuration), storage: storage.storage), storage)
    }

    func testExpiredTokenRefreshesAndPersistsRotation() async throws {
        let (service, storage) = refreshFixture(expiry: .distantPast)
        let token = try await service.accessToken(for: account)
        XCTAssertEqual(token, "renewed")
        XCTAssertEqual(storage.credential(for: account)?.refreshToken, "refresh-rotated")
        XCTAssertEqual(storage.writes, 1)
        XCTAssertGreaterThan(try XCTUnwrap(storage.credential(for: account)?.expiresAt).timeIntervalSinceNow, 3500)
    }

    func testConcurrentRefreshesShareOneRotationAndLateRejectionUsesCurrentToken() async throws {
        let (service, storage) = refreshFixture(expiry: .distantPast)
        let account = self.account
        let tokens = try await withThrowingTaskGroup(of: String?.self) { group in
            for _ in 0..<20 { group.addTask { try await service.accessToken(for: account) } }
            var tokens: [String?] = []
            for try await token in group { tokens.append(token) }
            return tokens
        }
        XCTAssertTrue(tokens.allSatisfy { $0 == "renewed" })
        let current = try await service.accessToken(for: account, rejecting: "original")
        XCTAssertEqual(current, "renewed")
        XCTAssertEqual(storage.writes, 1)
    }

    func test401RefreshesTokenWithoutExpiryAndRetriesOriginalRequest() async throws {
        let (service, storage) = refreshFixture()
        var request = URLRequest(url: URL(string: resource)!)
        request.httpMethod = "POST"
        request.httpBody = Data("original-request".utf8)
        request.setValue("session-123", forHTTPHeaderField: "Mcp-Session-Id")
        let (data, response) = try await service.data(for: request, account: account)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "{\"accepted\":true}")
        XCTAssertEqual(storage.writes, 1)
    }

    func testDoesNotRetry403OrRepeated401() async throws {
        for path in ["/forbidden", "/always-unauthorized"] {
            let (service, storage) = refreshFixture()
            let request = URLRequest(url: URL(string: "https://refresh-fixture.example" + path)!)
            let (_, response) = try await service.data(for: request, account: account)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, path == "/forbidden" ? 403 : 401)
            XCTAssertEqual(storage.writes, path == "/forbidden" ? 0 : 1)
        }
    }

    func testRefreshResponseWithoutRefreshTokenPreservesExistingOne() async throws {
        let (service, storage) = refreshFixture(expiry: .distantPast, refreshToken: "keep-existing")
        _ = try await service.accessToken(for: account)
        XCTAssertEqual(storage.credential(for: account)?.refreshToken, "keep-existing")
    }

    func testTokenWithoutRefreshCredentialRemainsUsableUntilExpiry() async throws {
        let (service, storage) = refreshFixture(expiry: Date().addingTimeInterval(30), refreshToken: nil)
        let token = try await service.accessToken(for: account)
        XCTAssertEqual(token, "original")
        XCTAssertEqual(storage.writes, 0)
        do {
            _ = try await service.accessToken(for: account, rejecting: "original")
            XCTFail("A rejected token without refresh credentials requires sign-in")
        } catch is MCPOAuthService.AuthError {}
    }

    func testFailedRefreshKeepsCredentialsForLaterRetry() async throws {
        let (service, storage) = refreshFixture(expiry: .distantPast, refreshToken: "fail-refresh")
        for _ in 0..<2 {
            do {
                _ = try await service.accessToken(for: account)
                XCTFail("Refresh should fail")
            } catch is MCPOAuthService.AuthError {}
        }
        XCTAssertEqual(storage.credential(for: account)?.accessToken, "original")
        XCTAssertEqual(storage.writes, 0)
    }

    func testSignOutCancelsRefreshWithoutRestoringCredentials() async throws {
        let (service, storage) = refreshFixture(expiry: .distantPast, refreshToken: "slow-refresh")
        let pending = Task { [account] in try await service.accessToken(for: account) }
        try await Task.sleep(for: .milliseconds(30))
        try await service.signOut(account)
        do {
            _ = try await pending.value
            XCTFail("Signed-out credentials must not be restored")
        } catch {}
        XCTAssertNil(storage.credential(for: account))
        XCTAssertEqual(storage.writes, 0)
    }

    func testNamedAccountsIndependentlySignInRefreshPersistAndSignOut() async throws {
        let url = URL(string: "https://oauth-fixture.example/mcp")!
        let personal = MCPOAuthService.Account(serverName: "Notion", resource: url)
        let team = MCPOAuthService.Account(serverName: "NotionTeam", resource: url)
        let memory = OAuthMemoryStorage()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OAuthFixtureProtocol.self]
        let oauth = MCPOAuthService(session: URLSession(configuration: configuration), storage: memory.storage)
        let personalLogin = try await oauth.begin(for: personal, clientID: "fixture")
        let teamLogin = try await oauth.begin(for: team, clientID: "fixture")
        func complete(_ login: MCPOAuthService.Authorization, code: String) async throws {
            let callback = URL(string: "\(login.redirectURI)?state=\(login.state)&code=\(code)")!
            try await oauth.complete(login, callback: callback)
        }
        try await complete(personalLogin, code: "personal")
        let unsigned = try await oauth.accessToken(for: team)
        XCTAssertNil(unsigned)
        try await complete(teamLogin, code: "team")
        async let personalRenewal = oauth.accessToken(for: personal, rejecting: "access-personal")
        async let teamRenewal = oauth.accessToken(for: team, rejecting: "access-team")
        let renewed = try await [personalRenewal, teamRenewal]
        XCTAssertEqual(renewed, ["renewed-personal", "renewed-team"])
        let teamGeneration = await oauth.authorizationGeneration(for: team)
        try await oauth.signOut(personal)
        let unchanged = await oauth.authorizationGeneration(for: team)
        XCTAssertEqual(unchanged, teamGeneration)
        let reopened = MCPOAuthService(storage: memory.storage)
        let teamToken = try await reopened.accessToken(for: team)
        let personalToken = try await reopened.accessToken(for: personal)
        let changedURL = try await reopened.accessToken(for: .init(serverName: team.serverName, resource: url.appending(path: "other")))
        XCTAssertEqual(teamToken, "renewed-team")
        XCTAssertNil(personalToken)
        XCTAssertNil(changedURL)
    }

    /// Run the repository's Postman simulation on port 49491 to enable this check.
    func testRelayRefreshesOverHTTPAndPreservesSSEAndProviderRouting() async throws {
        let origin = ProcessInfo.processInfo.environment["MCP_OAUTH_SIMULATION_URL"] ?? "http://127.0.0.1:49491/oauth"
        let base = try XCTUnwrap(URL(string: origin))
        var reset = URLRequest(url: base.appendingPathComponent("reset"), timeoutInterval: 2)
        reset.httpMethod = "POST"
        let session = URLSession(configuration: .ephemeral)
        do {
            let (_, response) = try await session.data(for: reset)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        } catch {
            if ProcessInfo.processInfo.environment["MCP_OAUTH_SIMULATION_URL"] != nil { throw error }
            throw XCTSkip("Start postman/simulations/mcp-oauth.sim.yaml on port 49491 for the HTTP integration test.")
        }
        let resource = base.appendingPathComponent("mcp")
        let saved = MCPOAuthService.Credential(accessToken: "fixture-expired", refreshToken: "fixture-refresh",
            expiresAt: .distantPast, clientID: "rxcode-fixture", tokenEndpoint: base.appendingPathComponent("token"),
            resource: resource.absoluteString)
        let personal = MCPOAuthService.Account(serverName: "oauth", resource: resource)
        let team = MCPOAuthService.Account(serverName: "oauth-team", resource: resource)
        var teamGrant = saved
        teamGrant.accessToken = "fixture-team-access"
        teamGrant.expiresAt = .distantFuture
        teamGrant.refreshToken = nil
        let storage = OAuthMemoryStorage([personal.storageKey: saved, team.storageKey: teamGrant])
        let oauth = MCPOAuthService(storage: storage.storage)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try JSONEncoder().encode(MCPConfiguration()).write(to: root.appendingPathComponent("mcp.json"))
        let mcp = MCPService(baseURL: root, claudeService: ClaudeService(cliStore: CLISessionStore(metaStore: SessionMetaStore())), oauth: oauth)
        var spec = MCPServerSpec(name: "oauth", transport: .http, url: resource.absoluteString)
        spec.headers = [MCPKeyValue(key: "X-Fixture-Header", value: "preserved")]
        try await mcp.add(spec: spec, scope: .user, projectPath: nil)
        spec.name = team.serverName
        try await mcp.add(spec: spec, scope: .user, projectPath: nil)
        let records = await mcp.enabledServerRecords(projectPath: nil)
        let record = try XCTUnwrap(records.first { $0.name == personal.serverName })
        let local = try XCTUnwrap(record.url.flatMap(URL.init(string:)))
        let teamLocal = try XCTUnwrap(records.first { $0.name == team.serverName }?.url.flatMap(URL.init(string:)))
        XCTAssertNotEqual(teamLocal, local)
        XCTAssertEqual(local.host, "127.0.0.1")
        XCTAssertNotEqual(local, resource)
        XCTAssertTrue(record.headers.isEmpty)
        let acp = await mcp.acpMCPServers(projectPath: nil)
        guard case .string(let acpURL) = acp.first?["url"] else { return XCTFail("Missing ACP relay URL") }
        XCTAssertEqual(acpURL, local.absoluteString)
        let codex = await mcp.codexConfigOverrides(projectPath: nil)
        XCTAssertTrue(codex.contains { $0.contains(local.absoluteString) })
        let generatedPath = await mcp.writeClaudeConfig(projectPath: nil)
        let claudePath = try XCTUnwrap(generatedPath)
        let claude = try String(contentsOfFile: claudePath, encoding: .utf8)
        XCTAssertTrue(claude.contains(String(local.port!)))
        XCTAssertFalse(claude.contains("fixture-access"))
        var request = URLRequest(url: local)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"jsonrpc":"2.0","id":7,"method":"tools/list"}"#.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (body, response) = try await session.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("personal"))
        XCTAssertEqual(storage.writes, 2, "Early invalidation must trigger one refresh after the initial expiry refresh")
        let (events, eventResponse) = try await session.data(from: local)
        XCTAssertEqual((eventResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Mcp-Session-Id"), "fixture-session")
        let text = String(decoding: events, as: UTF8.self)
        XCTAssertTrue(text.contains("event: message"))
        let endpoint = try XCTUnwrap(text.components(separatedBy: "\n").first { $0.hasPrefix("data: http://") })
        let endpointURL = try XCTUnwrap(URL(string: String(endpoint.dropFirst(6))))
        XCTAssertEqual(endpointURL.host, "127.0.0.1")
        XCTAssertEqual(endpointURL.port, local.port)
        XCTAssertEqual(endpointURL.query, "session=fixture-session")
        request.url = endpointURL
        let (_, posted) = try await session.data(for: request)
        XCTAssertEqual((posted as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(storage.writes, 2)
        // Browser requests and routes without the capability never reach upstream.
        request.setValue("https://untrusted.example", forHTTPHeaderField: "Origin")
        let (_, browser) = try await session.data(for: request)
        XCTAssertEqual((browser as? HTTPURLResponse)?.statusCode, 502)
        request.setValue(nil, forHTTPHeaderField: "Origin")
        request.url = URL(string: "http://127.0.0.1:\(local.port!)/mcp")!
        let (_, unknownRoute) = try await session.data(for: request)
        XCTAssertEqual((unknownRoute as? HTTPURLResponse)?.statusCode, 502)
        let personalProbe = await mcp.probe(name: personal.serverName, projectPath: nil)
        XCTAssertEqual(personalProbe.tools.map(\.name), ["personal"])
        try await oauth.signOut(personal)
        let afterSignOut = await mcp.enabledServerRecords(projectPath: nil)
        XCTAssertEqual(afterSignOut.first { $0.name == personal.serverName }?.url, local.absoluteString)
        request.url = local
        let (_, rejected) = try await session.data(for: request)
        XCTAssertEqual((rejected as? HTTPURLResponse)?.statusCode, 401)
        let signedOut = await mcp.probe(name: personal.serverName, projectPath: nil)
        XCTAssertTrue(signedOut.requiresAuthentication)
        let teamProbe = await mcp.probe(name: team.serverName, projectPath: nil)
        XCTAssertEqual(teamProbe.tools.map(\.name), ["team"])
        request.url = teamLocal
        let (teamBody, teamResponse) = try await session.data(for: request)
        XCTAssertEqual((teamResponse as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: teamBody, as: UTF8.self).contains("team"))
        try await mcp.remove(name: "oauth", scope: .user)
        try await mcp.remove(name: team.serverName, scope: .user)
    }

    private func authorization(redirect: String) -> MCPOAuthService.Authorization {
        MCPOAuthService.Authorization(
            url: URL(string: "https://auth.example/authorize")!, state: "expected-state", verifier: "verifier",
            clientID: "rxcode", tokenEndpoint: URL(string: "https://auth.example/token")!,
            account: .init(serverName: "fixture", resource: URL(string: "https://mcp.example/mcp")!), redirectURI: redirect
        )
    }

    func testAuthorizationUsesSelectedLoopbackRedirect() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OAuthFixtureProtocol.self]
        let service = MCPOAuthService(session: URLSession(configuration: configuration))
        let redirect = "http://127.0.0.1:54321/oauth/callback"
        let authorization = try await service.begin(
            for: .init(serverName: "fixture", resource: URL(string: "https://oauth-fixture.example/mcp")!), clientID: nil, redirectURI: redirect
        )
        XCTAssertEqual(authorization.redirectURI, redirect)
        let items = URLComponents(url: authorization.url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(items?.first(where: { $0.name == "redirect_uri" })?.value, redirect)
    }

    func testLoopbackCallbackValidation() throws {
        let authorization = authorization(redirect: "http://127.0.0.1:54321/oauth/callback")
        let valid = "http://127.0.0.1:54321/oauth/callback?state=expected-state&code=secret"
        XCTAssertEqual(try MCPOAuthService.callbackCode(authorization, callback: URL(string: valid)!), "secret")
        for invalid in [
            valid.replacingOccurrences(of: "54321", with: "54322"),
            valid.replacingOccurrences(of: "127.0.0.1", with: "localhost"),
            valid.replacingOccurrences(of: "/oauth/callback", with: "/other"),
            valid + "&state=expected-state", valid + "&code=other", valid + "#fragment",
            valid.replacingOccurrences(of: "expected-state", with: "wrong")
        ] {
            XCTAssertThrowsError(try MCPOAuthService.callbackCode(authorization, callback: URL(string: invalid)!))
        }
        let denied = URL(string: "http://127.0.0.1:54321/oauth/callback?state=expected-state&error=access_denied")!
        XCTAssertThrowsError(try MCPOAuthService.callbackCode(authorization, callback: denied)) {
            guard case MCPOAuthService.AuthError.denied = $0 else { return XCTFail("Expected explicit denial") }
        }
    }

    func testLoopbackReceiverRejectsForgedStateThenAcceptsCallback() async throws {
        let server = MCPOAuthCallbackServer()
        defer { server.stop() }
        let redirect = try await server.start()
        XCTAssertEqual(redirect.host, "127.0.0.1")
        let authorization = authorization(redirect: redirect.absoluteString)
        let callback = URL(string: redirect.absoluteString + "?state=expected-state&code=secret")!
        let delivery = Task {
            try await server.wait(for: authorization) { true }
        }
        await Task.yield()
        let session = URLSession(configuration: .ephemeral)
        let (_, rejected) = try await session.data(from: URL(string: redirect.absoluteString + "?state=wrong&code=secret")!)
        XCTAssertEqual((rejected as? HTTPURLResponse)?.statusCode, 400)
        let (_, accepted) = try await session.data(from: callback)
        XCTAssertEqual((accepted as? HTTPURLResponse)?.statusCode, 200)
        let received = try await delivery.value
        XCTAssertEqual(received, callback)
    }

    func testFixedPortReceiverServesRegisteredLocalhostRedirect() async throws {
        let server = MCPOAuthCallbackServer()
        defer { server.stop() }
        let redirect = try await server.start(port: 47_616)
        XCTAssertEqual(redirect.absoluteString, "http://localhost:47616/oauth/callback")
        let callback = URL(string: redirect.absoluteString + "?state=expected&code=secret")!
        let delivery = Task {
            try await server.wait(redirectURI: redirect.absoluteString, accepts: {
                URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value == "expected"
            }) { true }
        }
        await Task.yield()
        let session = URLSession(configuration: .ephemeral)
        let (_, rejected) = try await session.data(from: URL(string: redirect.absoluteString + "?state=wrong&code=secret")!)
        XCTAssertEqual((rejected as? HTTPURLResponse)?.statusCode, 400)
        let (_, accepted) = try await session.data(from: callback)
        XCTAssertEqual((accepted as? HTTPURLResponse)?.statusCode, 200)
        let received = try await delivery.value
        XCTAssertEqual(received, callback)
    }

    func testLoopbackReceiverCancellation() async throws {
        let server = MCPOAuthCallbackServer()
        defer { server.stop() }
        let redirect = try await server.start()
        let authorization = authorization(redirect: redirect.absoluteString)
        let delivery = Task { try await server.wait(for: authorization) { true } }
        await Task.yield()
        delivery.cancel()
        do {
            _ = try await delivery.value
            XCTFail("Cancellation must stop waiting for the browser")
        } catch is CancellationError {}
    }

    func testRejectsInsecureOrCredentialBearingEndpoints() throws {
        for text in ["http://example.com/mcp", "file:///etc/passwd", "https://user:pass@example.com/mcp", "https://example.com/mcp#fragment"] {
            XCTAssertThrowsError(try MCPOAuthService.validate(XCTUnwrap(URL(string: text)) as URL))
        }
        try MCPOAuthService.validate(XCTUnwrap(URL(string: "https://example.com/mcp")))
        try MCPOAuthService.validate(XCTUnwrap(URL(string: "http://127.0.0.1:3000/mcp")))
    }

    func testDiscoveryRegistrationAndPKCE() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OAuthFixtureProtocol.self]
        let service = MCPOAuthService(session: URLSession(configuration: configuration))
        let authorization = try await service.begin(for: .init(serverName: "fixture", resource: URL(string: "https://oauth-fixture.example/mcp")!), clientID: nil)
        let items = try XCTUnwrap(URLComponents(url: authorization.url, resolvingAgainstBaseURL: false)?.queryItems)
        func item(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }
        XCTAssertEqual(item("client_id"), "registered-client")
        XCTAssertEqual(item("redirect_uri"), MCPOAuthService.redirectURI)
        XCTAssertEqual(item("resource"), "https://oauth-fixture.example/mcp")
        XCTAssertEqual(item("code_challenge_method"), "S256")
        XCTAssertEqual(item("state"), authorization.state)
        XCTAssertEqual(item("scope"), "mcp:read")
        XCTAssertGreaterThanOrEqual(authorization.verifier.count, 43)
        let expected = Data(SHA256.hash(data: Data(authorization.verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(item("code_challenge"), expected)
    }

    func testDiscoveryUsesQuerylessAudienceForConfiguredEndpoint() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OAuthFixtureProtocol.self]
        let service = MCPOAuthService(session: URLSession(configuration: configuration))
        let endpoint = try XCTUnwrap(URL(string: "https://oauth-fixture.example/mcp?tools=all"))
        let authorization = try await service.begin(for: .init(serverName: "fixture", resource: endpoint), clientID: nil)
        let items = URLComponents(url: authorization.url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(items?.first { $0.name == "resource" }?.value, "https://oauth-fixture.example/mcp")
        XCTAssertEqual(authorization.account.resource, endpoint)
    }

    func testFallsBackToRootResourceMetadataAndOpenIDDiscovery() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OAuthFixtureProtocol.self]
        let service = MCPOAuthService(session: URLSession(configuration: configuration))
        let authorization = try await service.begin(for: .init(serverName: "fixture", resource: URL(string: "https://oidc-fixture.example/mcp")!), clientID: "native-client")
        XCTAssertEqual(authorization.url.host, "oidc-fixture.example")
        XCTAssertEqual(authorization.url.path, "/authorize")
    }

    func testRejectsMetadataWithoutPKCE() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OAuthFixtureProtocol.self]
        let service = MCPOAuthService(session: URLSession(configuration: configuration))
        do {
            _ = try await service.begin(for: .init(serverName: "fixture", resource: URL(string: "https://no-pkce.example/mcp")!), clientID: "registered")
            XCTFail("Authorization must fail when PKCE S256 is not advertised")
        } catch { XCTAssertTrue(error.localizedDescription.contains("PKCE S256")) }
    }

    func testRejectsForgedCallbackBeforeTokenExchange() async throws {
        let authorization = authorization(redirect: MCPOAuthService.redirectURI)
        let service = MCPOAuthService()
        for callback in ["rxcode://mcp/oauth/callback?state=wrong&code=secret", "rxcode://other/oauth/callback?state=expected-state&code=secret"] {
            do {
                try await service.complete(authorization, callback: URL(string: callback)!)
                XCTFail("A forged OAuth callback must not reach the token endpoint")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("state validation"))
            }
        }
    }
}

nonisolated private final class OAuthFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let origin = "https://" + url.host!
        let body: [String: Any]
        let status: Int
        var headers = ["Content-Type": "application/json"]
        if url.host == "refresh-fixture.example" {
            let form = requestBody()
            if url.path == "/token" {
                guard form.contains("grant_type=refresh_token"), form.contains("client_id=rxcode"),
                      form.contains("resource=https%3A%2F%2Frefresh-fixture.example%2Fmcp") else {
                    respond(status: 400, body: ["error": "invalid_request"]); return
                }
                if form.contains("fail-refresh") {
                    respond(status: 503, body: ["error": "temporarily_unavailable"]); return
                }
                var token: [String: Any] = ["access_token": "renewed", "token_type": "Bearer", "expires_in": 3600]
                if !form.contains("keep-existing") { token["refresh_token"] = "refresh-rotated" }
                let response = try! JSONSerialization.data(withJSONObject: token)
                DispatchQueue.global().asyncAfter(deadline: .now() + (form.contains("slow-refresh") ? 0.3 : 0.02)) { [self] in
                    respond(status: 200, data: response)
                }
                return
            }
            if url.path == "/forbidden" { respond(status: 403, body: [:]); return }
            let authorized = request.value(forHTTPHeaderField: "Authorization") == "Bearer renewed"
            let accepted = authorized && url.path != "/always-unauthorized"
            if accepted {
                guard request.httpMethod == "POST", form == "original-request",
                      request.value(forHTTPHeaderField: "Mcp-Session-Id") == "session-123" else {
                    respond(status: 400, body: [:]); return
                }
            }
            respond(status: accepted ? 200 : 401, body: ["accepted": accepted])
            return
        }
        switch url.path {
        case "/token":
            let form = requestBody()
            guard let owner = ["personal", "team"].first(where: { form.contains("code=\($0)") || form.contains("refresh_token=refresh-\($0)") }),
                  form.contains("resource=https%3A%2F%2Foauth-fixture.example%2Fmcp") else {
                respond(status: 400, body: [:]); return
            }
            let prefix = form.contains("grant_type=refresh_token") ? "renewed" : "access"
            body = ["access_token": "\(prefix)-\(owner)", "refresh_token": "refresh-\(owner)", "expires_in": 3600, "token_type": "Bearer"]
            status = 200
        case "/mcp":
            body = [:]
            status = 401
            headers["WWW-Authenticate"] = url.host == "oidc-fixture.example"
                ? "Bearer scope=\"mcp:read\""
                : "Bearer resource_metadata=\"\(origin)/resource-metadata\", scope=\"mcp:read\""
        case "/resource-metadata", "/.well-known/oauth-protected-resource":
            body = ["resource": origin + "/mcp", "authorization_servers": [origin], "scopes_supported": ["all:permissions"]]
            status = 200
        case "/.well-known/oauth-authorization-server" where url.host == "oidc-fixture.example":
            body = [:]
            status = 404
        case "/.well-known/oauth-authorization-server", "/.well-known/openid-configuration":
            body = ["issuer": origin, "authorization_endpoint": origin + "/authorize", "token_endpoint": origin + "/token",
                    "registration_endpoint": origin + "/register",
                    "code_challenge_methods_supported": url.host == "no-pkce.example" ? [] : ["S256"]]
            status = 200
        case "/register":
            body = ["client_id": "registered-client"]
            status = 201
        default:
            body = [:]
            status = 400
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: body))
        client?.urlProtocolDidFinishLoading(self)
    }
    private func requestBody() -> String {
        if let data = request.httpBody { return String(decoding: data, as: UTF8.self) }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return String(decoding: data, as: UTF8.self)
    }
    private func respond(status: Int, body: [String: Any]) {
        respond(status: status, data: try! JSONSerialization.data(withJSONObject: body, options: .sortedKeys))
    }
    private let stopped = Mutex(false)
    private func respond(status: Int, data: Data) {
        guard !stopped.withLock({ $0 }) else { return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                           headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { stopped.withLock { $0 = true } }
}

nonisolated private final class UsageOAuthMemoryStorage: Sendable {
    private let state: Mutex<Data?>
    init(_ data: Data) { state = Mutex(data) }
    var data: Data? { state.withLock { $0 } }
    var storage: UsageOAuthTokens.Storage {
        .init(read: { [self] _ in data },
              write: { [self] data, _ in state.withLock { $0 = data } },
              delete: { [self] _ in state.withLock { $0 = nil } })
    }
}

nonisolated final class OAuthMemoryStorage: Sendable {
    private struct State {
        var credentials: [String: MCPOAuthService.Credential]
        var writes = 0
    }
    private let state: Mutex<State>

    init(_ credentials: [String: MCPOAuthService.Credential] = [:]) {
        state = Mutex(State(credentials: credentials))
    }

    func credential(for account: MCPOAuthService.Account) -> MCPOAuthService.Credential? {
        state.withLock { $0.credentials[account.storageKey] }
    }

    var writes: Int { state.withLock { $0.writes } }
    var storage: MCPOAuthService.CredentialStorage {
        .init(read: { [self] key in state.withLock { $0.credentials[key] } },
              write: { [self] credential, key in state.withLock { $0.credentials[key] = credential; $0.writes += 1 } },
              delete: { [self] key in state.withLock { $0.credentials[key] = nil } })
    }
}
