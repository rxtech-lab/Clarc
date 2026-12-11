import Foundation
import CryptoKit
import Security
import RxCodeCore

extension MCPServerRecord {
    nonisolated var oauthAccount: MCPOAuthService.Account? {
        guard transport != .stdio, let resource = url.flatMap(URL.init(string:)),
              let scheme = resource.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        return .init(serverName: name, resource: resource)
    }
}

actor MCPOAuthService {
    static let shared = MCPOAuthService()
    static let redirectURI = "rxcode://mcp/oauth/callback"

    /// The name identifies a configured account. Only the resource URL goes on the wire.
    struct Account: Hashable, Sendable {
        let serverName: String
        let resource: URL

        var storageKey: String {
            "server:\(Data(serverName.precomposedStringWithCanonicalMapping.utf8).base64EncodedString()):\(resource.absoluteString)"
        }
    }

    struct Credential: Codable, Sendable {
        var accessToken: String
        var refreshToken: String?
        var expiresAt: Date?
        let clientID: String
        let tokenEndpoint: URL
        let resource: String
    }

    struct Authorization: Sendable {
        let url: URL
        let state: String
        let verifier: String
        let clientID: String
        let tokenEndpoint: URL
        let account: Account
        var generation: UUID?
        var redirectURI: String = MCPOAuthService.redirectURI
        var audience: String?
    }

    enum AuthError: LocalizedError {
        case invalid(String)
        case denied
        case authorizationFailed
        var errorDescription: String? {
            switch self {
            case .invalid(let message): message
            case .denied: "The authorization server declined sign-in."
            case .authorizationFailed: "The authorization server returned an OAuth error."
            }
        }
    }

    struct CredentialStorage: Sendable {
        var read: @Sendable (String) throws -> Credential?
        var write: @Sendable (Credential, String) throws -> Void
        var delete: @Sendable (String) throws -> Void
    }

    private struct Refresh {
        let id: UUID
        let task: Task<Credential, Error>
    }
    private var refreshes: [Account: Refresh] = [:]
    private var generations: [Account: UUID] = [:]
    private let storage: CredentialStorage?
    private let session: URLSession
    private let requestURL: @Sendable (URL) -> URL

    init(session: URLSession = MCPOAuthHTTP.session, storage: CredentialStorage? = nil, requestURL: @escaping @Sendable (URL) -> URL = { $0 }) {
        self.session = session
        self.storage = storage
        self.requestURL = requestURL
    }

    private let service = "com.rxlab.RxCode.mcp.oauth"

    func begin(for account: Account, clientID: String?, redirectURI: String = MCPOAuthService.redirectURI,
               configuration: MCPMarketplaceMetadata.OAuth? = nil) async throws -> Authorization {
        let resource = account.resource
        let generation = generations[account]
        try Self.validate(resource)
        if configuration?.mode == "static" {
            guard let authorizationEndpoint = configuration?.authorizationUrl,
                  let tokenEndpoint = configuration?.tokenUrl,
                  let clientID = clientID?.trimmingCharacters(in: .whitespacesAndNewlines), !clientID.isEmpty else {
                throw AuthError.invalid("This server requires OAuth endpoints and a registered client ID.")
            }
            return try makeAuthorization(account: account, clientID: clientID, redirectURI: redirectURI,
                                         authorizationEndpoint: authorizationEndpoint, tokenEndpoint: tokenEndpoint,
                                         scope: configuration?.scopes?.joined(separator: " "), generation: generation)
        }
        // Discover from the challenge first, then the path-aware RFC 9728 URL.
        var request = URLRequest(url: requestURL(resource))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"RxCode","version":"1"}}}"#.utf8)
        let (_, response) = try await session.data(for: request)
        let challenge = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "WWW-Authenticate") ?? ""
        var metadataURLs: [URL] = []
        if let value = Self.challengeParameter("resource_metadata", in: challenge) {
            guard let url = URL(string: value) else { throw AuthError.invalid("Invalid resource metadata URL.") }
            metadataURLs = [url]
        } else {
            var components = URLComponents(url: resource, resolvingAgainstBaseURL: false)!
            components.path = "/.well-known/oauth-protected-resource" + (resource.path == "/" ? "" : resource.path)
            components.query = nil
            metadataURLs.append(components.url!)
            components.path = "/.well-known/oauth-protected-resource"
            if !metadataURLs.contains(components.url!) { metadataURLs.append(components.url!) }
        }
        let protectedResource = try await firstMetadata(metadataURLs)
        // A server can advertise its endpoint without configuration query parameters.
        // Keep the request URL and the account identity tied to the original configuration.
        var endpoint = URLComponents(url: resource, resolvingAgainstBaseURL: false)
        endpoint?.query = nil
        guard let audience = protectedResource["resource"]?.stringValue,
              audience == resource.absoluteString || audience == endpoint?.url?.absoluteString,
              let issuerString = protectedResource["authorization_servers"]?.arrayValue?.first?.stringValue,
              let issuer = URL(string: issuerString) else {
            throw AuthError.invalid("The server did not advertise matching OAuth resource metadata.")
        }
        try Self.validate(issuer)
        var discovery = URLComponents(url: issuer, resolvingAgainstBaseURL: false)!
        discovery.path = "/.well-known/oauth-authorization-server" + (issuer.path == "/" ? "" : issuer.path)
        discovery.query = nil
        var authorizationMetadataURLs = [discovery.url!]
        discovery.path = "/.well-known/openid-configuration" + (issuer.path == "/" ? "" : issuer.path)
        authorizationMetadataURLs.append(discovery.url!)
        if !issuer.path.isEmpty, issuer.path != "/" {
            discovery.path = issuer.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            discovery.path = "/" + discovery.path + "/.well-known/openid-configuration"
            authorizationMetadataURLs.append(discovery.url!)
        }
        let metadata = try await firstMetadata(authorizationMetadataURLs)
        guard metadata["issuer"]?.stringValue == issuerString,
              metadata["code_challenge_methods_supported"]?.arrayValue?.contains(.string("S256")) == true,
              let authorizationString = metadata["authorization_endpoint"]?.stringValue,
              let authorizationEndpoint = URL(string: authorizationString),
              let tokenString = metadata["token_endpoint"]?.stringValue,
              let tokenEndpoint = URL(string: tokenString) else {
            throw AuthError.invalid("The authorization server must advertise PKCE S256 and valid OAuth endpoints.")
        }
        try Self.validate(authorizationEndpoint)
        try Self.validate(tokenEndpoint)
        var resolvedClientID = clientID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if resolvedClientID.isEmpty {
            guard let registrationString = metadata["registration_endpoint"]?.stringValue,
                  let registration = URL(string: registrationString) else {
                throw AuthError.invalid("This server requires a registered OAuth client ID. Enter it in the sign-in sheet.")
            }
            let registered = try await json(url: registration, body: .object([
                "client_name": .string("RxCode"),
                "redirect_uris": .array([.string(redirectURI)]),
                "grant_types": .array([.string("authorization_code"), .string("refresh_token")]),
                "response_types": .array([.string("code")]),
                "token_endpoint_auth_method": .string("none")
            ]))
            resolvedClientID = registered["client_id"]?.stringValue ?? ""
            guard !resolvedClientID.isEmpty else { throw AuthError.invalid("OAuth registration returned no client ID.") }
        }
        let scope = configuration?.scopes?.joined(separator: " ")
            ?? Self.challengeParameter("scope", in: challenge)
            ?? protectedResource["scopes_supported"]?.arrayValue?.compactMap(\.stringValue).joined(separator: " ")
        return try makeAuthorization(account: account, clientID: resolvedClientID, redirectURI: redirectURI,
                                     authorizationEndpoint: authorizationEndpoint, tokenEndpoint: tokenEndpoint,
                                     scope: scope, generation: generation, audience: audience)
    }

    private func makeAuthorization(account: Account, clientID: String, redirectURI: String,
                                   authorizationEndpoint: URL, tokenEndpoint: URL, scope: String?,
                                   generation: UUID?, audience: String? = nil) throws -> Authorization {
        try Self.validate(authorizationEndpoint)
        try Self.validate(tokenEndpoint)
        let verifier = Self.randomString()
        let state = Self.randomString()
        let challengeValue = Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncoded
        var components = URLComponents(url: authorizationEndpoint, resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challengeValue),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "resource", value: audience ?? account.resource.absoluteString)
        ]
        if let scope, !scope.isEmpty { items.append(URLQueryItem(name: "scope", value: scope)) }
        components.queryItems = (components.queryItems ?? []) + items
        guard let url = components.url else { throw AuthError.invalid("Invalid OAuth authorization URL.") }
        return Authorization(url: url, state: state, verifier: verifier,
                             clientID: clientID, tokenEndpoint: tokenEndpoint, account: account, generation: generation, redirectURI: redirectURI, audience: audience)
    }

    func complete(_ authorization: Authorization, callback: URL) async throws {
        let code = try Self.callbackCode(authorization, callback: callback)
        let account = authorization.account
        let resource = authorization.audience ?? account.resource.absoluteString
        guard generations[account] == authorization.generation else { throw CancellationError() }
        let token = try await exchange(endpoint: authorization.tokenEndpoint, fields: [
            "grant_type": "authorization_code", "code": code, "code_verifier": authorization.verifier,
            "redirect_uri": authorization.redirectURI, "client_id": authorization.clientID, "resource": resource
        ])
        let credential = try credential(from: token, clientID: authorization.clientID,
                                        endpoint: authorization.tokenEndpoint, resource: resource)
        try Task.checkCancellation()
        guard generations[account] == authorization.generation else { throw CancellationError() }
        try store(credential, key: account.storageKey)
        refreshes.removeValue(forKey: account)?.task.cancel()
        generations[account] = UUID()
    }

    nonisolated static func callbackCode(_ authorization: Authorization, callback: URL) throws -> String {
        guard let expected = URL(string: authorization.redirectURI),
              callback.scheme == expected.scheme, callback.host == expected.host,
              callback.port == expected.port, callback.path == expected.path,
              callback.user == nil, callback.password == nil, callback.fragment == nil,
              let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems,
              items.filter({ $0.name == "state" }).count == 1,
              items.first(where: { $0.name == "state" })?.value == authorization.state else {
            throw AuthError.invalid("OAuth callback was cancelled or failed state validation.")
        }
        if let error = items.first(where: { $0.name == "error" }) {
            // Do not display untrusted provider descriptions or retry explicit denial.
            if error.value == "access_denied" { throw AuthError.denied }
            throw AuthError.authorizationFailed
        }
        guard items.filter({ $0.name == "code" }).count == 1,
              let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            throw AuthError.invalid("OAuth callback did not include an authorization code.")
        }
        return code
    }

    /// Refresh early, or after a server rejects the exact token used by a request.
    /// A late 401 must not rotate a token that another request already renewed.
    func accessToken(for account: Account, rejecting rejectedToken: String? = nil) async throws -> String? {
        guard let saved = try read(account.storageKey) else { return nil }
        if let pending = refreshes[account] { return try await pending.task.value.accessToken }
        let rejected = rejectedToken != nil && saved.accessToken == rejectedToken
        let expiring = saved.expiresAt.map { $0 <= Date().addingTimeInterval(60) } ?? false
        guard rejected || expiring else { return saved.accessToken }
        // A token without refresh credentials remains usable until its actual expiry.
        guard let refresh = saved.refreshToken, !refresh.isEmpty else {
            if !rejected, let expiry = saved.expiresAt, expiry > Date() { return saved.accessToken }
            throw AuthError.invalid("Sign in again to renew MCP access.")
        }
        let id = UUID()
        let generation = generations[account]
        let resource = saved.resource
        let pending = Task {
            let token = try await exchange(endpoint: saved.tokenEndpoint, fields: [
                "grant_type": "refresh_token", "refresh_token": refresh,
                "client_id": saved.clientID, "resource": resource
            ])
            var renewed = try credential(from: token, clientID: saved.clientID, endpoint: saved.tokenEndpoint, resource: resource)
            renewed.refreshToken = renewed.refreshToken ?? saved.refreshToken
            try Task.checkCancellation()
            guard generations[account] == generation else { throw CancellationError() }
            try store(renewed, key: account.storageKey)
            return renewed
        }
        refreshes[account] = Refresh(id: id, task: pending)
        defer {
            if refreshes[account]?.id == id { refreshes.removeValue(forKey: account) }
        }
        return try await pending.value.accessToken
    }

    /// Only retry explicit authentication rejection; transport failures can be ambiguous writes.
    func data(for request: URLRequest, account: Account) async throws -> (Data, URLResponse) {
        var authorized = request
        let token = try await accessToken(for: account)
        if let token { authorized.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let response = try await session.data(for: authorized)
        guard (response.1 as? HTTPURLResponse)?.statusCode == 401, let token,
              let renewed = try await accessToken(for: account, rejecting: token) else { return response }
        authorized.setValue("Bearer \(renewed)", forHTTPHeaderField: "Authorization")
        return try await session.data(for: authorized)
    }

    func bytes(for request: URLRequest, account: Account,
               beforeSend: @Sendable () async throws -> Void = {}) async throws -> (URLSession.AsyncBytes, URLResponse) {
        var authorized = request
        let token = try await accessToken(for: account)
        if let token { authorized.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        try await beforeSend()
        try Task.checkCancellation()
        let response = try await session.bytes(for: authorized)
        guard (response.1 as? HTTPURLResponse)?.statusCode == 401, let token else { return response }
        response.0.task.cancel()
        guard let renewed = try await accessToken(for: account, rejecting: token) else {
            throw AuthError.invalid("Sign in again to renew MCP access.")
        }
        authorized.setValue("Bearer \(renewed)", forHTTPHeaderField: "Authorization")
        try await beforeSend()
        try Task.checkCancellation()
        return try await session.bytes(for: authorized)
    }

    /// Changes on sign-in or sign-out. Refreshing a token preserves the open App's authorization.
    func authorizationGeneration(for account: Account) -> UUID? { generations[account] }

    func signOut(_ account: Account) throws {
        try delete(account.storageKey)
        generations[account] = UUID()
        refreshes.removeValue(forKey: account)?.task.cancel()
    }

    /// The old URL-only entry has no owner when multiple configured servers share it.
    func migrateLegacyCredentials(for accounts: [Account]) throws {
        for (resource, owners) in Dictionary(grouping: Set(accounts), by: { $0.resource.absoluteString }) {
            if owners.count == 1, let owner = owners.first {
                guard let legacy = try read(resource) else { continue }
                if legacy.resource == resource, try read(owner.storageKey) == nil {
                    try store(legacy, key: owner.storageKey)
                }
            }
            try delete(resource)
        }
    }

    private func delete(_ key: String) throws {
        if let storage { try storage.delete(key); return }
        let status = SecItemDelete(query(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AuthError.invalid("Could not remove MCP credentials from Keychain.")
        }
    }

    private func credential(from json: JSONValue, clientID: String, endpoint: URL, resource: String) throws -> Credential {
        guard let access = json["access_token"]?.stringValue, !access.isEmpty,
              json["token_type"]?.stringValue?.lowercased() == "bearer" else {
            throw AuthError.invalid("OAuth server returned no Bearer access token.")
        }
        let expires = json["expires_in"]?.numberValue.map { Date().addingTimeInterval($0) }
        return Credential(accessToken: access, refreshToken: json["refresh_token"]?.stringValue,
                          expiresAt: expires, clientID: clientID, tokenEndpoint: endpoint, resource: resource)
    }

    private func exchange(endpoint: URL, fields: [String: String]) async throws -> JSONValue {
        var request = URLRequest(url: requestURL(endpoint), timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        request.httpBody = Data(fields.sorted { $0.key < $1.key }.map {
            "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed)!)"
        }.joined(separator: "&").utf8)
        return try await send(request)
    }

    private func firstMetadata(_ urls: [URL]) async throws -> JSONValue {
        for url in urls {
            try Task.checkCancellation()
            do { return try await json(url: url) }
            catch is CancellationError { throw CancellationError() }
            catch { continue }
        }
        throw AuthError.invalid("Could not discover OAuth metadata for this server.")
    }

    private nonisolated static func challengeParameter(_ name: String, in header: String) -> String? {
        let pattern = #"(?:^|[\s,])"# + NSRegularExpression.escapedPattern(for: name) + #"\s*=\s*"([^"]*)""#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: header, range: NSRange(header.startIndex..., in: header)),
              let range = Range(match.range(at: 1), in: header) else { return nil }
        return String(header[range])
    }

    private func json(url: URL, body: JSONValue? = nil) async throws -> JSONValue {
        try Self.validate(url)
        var request = URLRequest(url: requestURL(url), timeoutInterval: 30)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        return try await send(request)
    }

    private func send(_ request: URLRequest) async throws -> JSONValue {
        try Self.validate(request.url!)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw AuthError.invalid("OAuth request failed. Check the server configuration and try signing in again.")
        }
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    nonisolated static func validate(_ url: URL) throws {
        guard url.user == nil, url.password == nil, url.fragment == nil,
              url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(url.host ?? "")) else {
            throw AuthError.invalid("OAuth endpoints must use HTTPS (HTTP is allowed only for loopback servers).")
        }
    }

    private func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: key]
    }

    private func read(_ key: String) throws -> Credential? {
        if let storage { return try storage.read(key) }
        var fields = query(key)
        fields[kSecReturnData as String] = true
        fields[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(fields as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw AuthError.invalid("Could not read MCP credentials from Keychain.")
        }
        return try JSONDecoder().decode(Credential.self, from: data)
    }

    private func store(_ credential: Credential, key: String) throws {
        if let storage { try storage.write(credential, key); return }
        let data = try JSONEncoder().encode(credential)
        let fields = query(key)
        let status = SecItemUpdate(fields as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var addition = fields
            addition[kSecValueData as String] = data
            addition[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(addition as CFDictionary, nil) == errSecSuccess else {
                throw AuthError.invalid("Could not save MCP credentials to Keychain.")
            }
        } else if status != errSecSuccess {
            throw AuthError.invalid("Could not update MCP credentials in Keychain.")
        }
    }

    private nonisolated static func randomString() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        precondition(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess)
        return Data(bytes).base64URLEncoded
    }
}

private extension Data {
    nonisolated var base64URLEncoded: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// Never forward OAuth codes, refresh tokens, or registration bodies through redirects.
nonisolated final class MCPOAuthHTTP: NSObject, URLSessionTaskDelegate, Sendable {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: MCPOAuthHTTP(), delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
