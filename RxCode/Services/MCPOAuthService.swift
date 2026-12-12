import Foundation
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
    static let redirectURI = MCPOAuthFlow.redirectURI
    typealias Account = MCPOAuthFlow.Account
    typealias Authorization = MCPOAuthFlow.Authorization
    typealias Credential = MCPOAuthFlow.Credential
    typealias AuthError = MCPOAuthFlow.AuthError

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
    private let flow: MCPOAuthFlow

    init(session: URLSession = MCPOAuthHTTP.session, storage: CredentialStorage? = nil, requestURL: @escaping @Sendable (URL) -> URL = { $0 }) {
        self.session = session
        self.storage = storage
        self.flow = MCPOAuthFlow(session: session, requestURL: requestURL)
    }

    private let service = "com.rxlab.RxCode.mcp.oauth"

    func begin(for account: Account, clientID: String?, redirectURI: String = MCPOAuthService.redirectURI,
               configuration: MCPMarketplaceMetadata.OAuth? = nil) async throws -> Authorization {
        try await flow.begin(for: account, clientID: clientID, redirectURI: redirectURI,
                             configuration: configuration, generation: generations[account])
    }

    nonisolated static func callbackCode(_ authorization: Authorization, callback: URL) throws -> String {
        try MCPOAuthFlow.callbackCode(authorization, callback: callback)
    }

    nonisolated static func validate(_ url: URL) throws {
        try MCPOAuthFlow.validate(url)
    }

    func complete(_ authorization: Authorization, callback: URL) async throws {
        let account = authorization.account
        guard generations[account] == authorization.generation else { throw CancellationError() }
        let credential = try await flow.redeem(authorization, callback: callback)
        try Task.checkCancellation()
        guard generations[account] == authorization.generation else { throw CancellationError() }
        try store(credential, key: account.storageKey)
        refreshes.removeValue(forKey: account)?.task.cancel()
        generations[account] = UUID()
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
        let pending = Task {
            let renewed = try await flow.refresh(saved, refreshToken: refresh)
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
}
