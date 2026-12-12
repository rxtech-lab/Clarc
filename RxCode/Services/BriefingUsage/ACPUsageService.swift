import Foundation
import RxAgentClients
import RxCodeCore
import RxCodeExtensionSDK

/// Credentials stay on this Mac. Only normalized usage snapshots leave this service.
actor ACPUsageService {
    static let shared = ACPUsageService()

    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration)
    }()

    func fetch(client: ACPClientSpec, integration: UsageIntegration) async throws -> UsagePluginSnapshot {
        guard client.enabled, let provider = ACPUsageProvider.provider(for: client),
              provider.pluginID == integration.pluginID else { throw ACPUsageError.unavailable }
        let environment = await environment(for: client)
        switch provider {
        case .opencode:
            let token = try openCodeCredential(environment: environment)
            return try await ACPUsageAPI.fetch(provider: provider, token: token, integration: integration, session: session)
        case .antigravity:
            return try await fetchAntigravity(client: client, integration: integration, environment: environment)
        }
    }

    /// Credentials are attached only to the selected ACP client's quota operation.
    /// Antigravity uses `agy usage --json` via ``fetchAntigravityExtensionResponse(client:)``
    /// instead of reading OAuth tokens directly.
    func authorizedExtensionRequest(_ requested: URLRequest, client: ACPClientSpec,
                                    integration: UsageIntegration, domains: Set<String>) async throws -> URLRequest {
        _ = domains
        guard client.enabled, client.id == integration.resource,
              let provider = ACPUsageProvider.provider(for: client), provider.pluginID == integration.pluginID else {
            throw ACPUsageError.unavailable
        }
        let operation = provider.request(token: "")
        guard operation.url == requested.url, operation.httpMethod == requested.httpMethod else {
            throw ACPUsageError.unavailable
        }
        switch provider {
        case .opencode:
            let environment = await environment(for: client)
            return provider.request(token: try openCodeCredential(environment: environment))
        case .antigravity:
            throw ACPUsageError.unavailable
        }
    }

    /// Serves the Antigravity usage extension from `agy usage --json` so the extension
    /// broker never touches Google OAuth tokens or Keychain items.
    func fetchAntigravityExtensionResponse(client: ACPClientSpec) async throws -> ExtensionNetworkResponse {
        guard client.enabled, ACPUsageProvider.provider(for: client) == .antigravity else {
            throw ExtensionCallError.permissionDenied
        }
        let environment = await environment(for: client)
        do {
            let cliSnapshot = try await fetchAntigravityCLISnapshot(client: client, environment: environment)
            let body = try Self.encodeAntigravityExtensionPayload(from: cliSnapshot)
            return ExtensionNetworkResponse(status: 200, body: body)
        } catch is ACPUsageFetchError {
            return ExtensionNetworkResponse(status: 401, body: Data())
        } catch ACPUsageError.unavailable {
            throw ExtensionCallError.credentialUnavailable
        } catch {
            throw ExtensionCallError.invalidRequest
        }
    }

    private func environment(for client: ACPClientSpec) async -> [String: String] {
        let launchEnvironment: [String: String]
        switch client.launch {
        case .binary(_, _, let env), .custom(_, _, let env), .npx(_, _, let env), .uvx(_, _, let env):
            launchEnvironment = env
        }
        var merged = ProcessInfo.processInfo.environment
        if let shellPath = await ShellPathResolver.shared.current(), !shellPath.isEmpty {
            merged["PATH"] = shellPath
        }
        return merged
            .merging(launchEnvironment) { _, new in new }
            .merging(client.extraEnv) { _, new in new }
    }

    // MARK: - Antigravity (CLI-only)

    private func fetchAntigravity(
        client: ACPClientSpec,
        integration: UsageIntegration,
        environment: [String: String]
    ) async throws -> UsagePluginSnapshot {
        let cliSnapshot = try await fetchAntigravityCLISnapshot(client: client, environment: environment)
        let metrics = Self.antigravityCLIMetrics(from: cliSnapshot)
        guard !metrics.isEmpty else {
            throw UsagePluginError.invalidResponse
        }
        return UsagePluginSnapshot(
            id: integration.id,
            pluginID: integration.pluginID,
            title: integration.title,
            projectID: integration.projectID,
            scope: ACPUsageProvider.antigravity.title,
            period: "Current account limits",
            fetchedAt: cliSnapshot.fetchedAt,
            metrics: metrics
        )
    }

    private func fetchAntigravityCLISnapshot(
        client: ACPClientSpec,
        environment: [String: String]
    ) async throws -> AntigravityUsageSnapshot {
        guard let binaryPath = await resolveAntigravityExecutablePath(for: client, environment: environment) else {
            throw ACPUsageError.unavailable
        }
        do {
            return try await AntigravityRuntime.shared.fetchCLIUsage(
                executablePath: binaryPath,
                environment: environment
            )
        } catch AntigravityRuntime.RuntimeError.executableMissing {
            throw ACPUsageError.unavailable
        } catch AntigravityRuntime.RuntimeError.commandFailed(let detail) {
            if Self.isAntigravityAuthError(detail) {
                throw ACPUsageFetchError.signIn(ACPUsageProvider.antigravity.title)
            }
            throw UsagePluginError.invalidResponse
        }
    }

    private func resolveAntigravityExecutablePath(
        for client: ACPClientSpec,
        environment: [String: String]
    ) async -> String? {
        if let binaryPath = clientBinaryPath(client),
           ["agy", "antigravity"].contains(clientExecutableName(client)),
           FileManager.default.isExecutableFile(atPath: binaryPath) {
            return binaryPath
        }
        return await AntigravityRuntime.shared.discoverOfficialCLI(environment: environment)?.executablePath
    }

    nonisolated static func isAntigravityAuthError(_ detail: String) -> Bool {
        let lower = detail.lowercased()
        let markers = [
            "not signed in",
            "sign in",
            "logged out",
            "login",
            "unauthenticated",
            "unauthorized",
            "no credentials",
            "invalid_grant",
            "token",
        ]
        return markers.contains { lower.contains($0) }
    }

    /// Converts an `agy usage --json` snapshot into the standard `groups` JSON schema
    /// consumed by the `acp-antigravity` usage extension and `ACPUsageProvider.antigravity`.
    nonisolated static func encodeAntigravityExtensionPayload(from snapshot: AntigravityUsageSnapshot) throws -> Data {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        let groups: [[String: Any]] = snapshot.groups.map { group in
            let buckets: [[String: Any]] = group.buckets.map { bucket in
                var entry: [String: Any] = [
                    "bucketId": bucket.window,
                    "window": bucket.window,
                    "remainingFraction": bucket.remainingFraction,
                ]
                if let resetTime = bucket.resetTime, !resetTime.isEmpty {
                    entry["resetTime"] = resetTime
                } else if let resetAt = bucket.resetAt {
                    entry["resetTime"] = formatter.string(from: resetAt)
                }
                return entry
            }
            return [
                "displayName": group.label,
                "buckets": buckets,
            ]
        }
        return try JSONSerialization.data(withJSONObject: ["groups": groups])
    }

    // MARK: - Helpers

    private func clientBinaryPath(_ client: ACPClientSpec) -> String? {
        switch client.launch {
        case .binary(let path, _, _), .custom(let path, _, _):
            return path
        case .npx, .uvx:
            return nil
        }
    }

    private func clientExecutableName(_ client: ACPClientSpec) -> String {
        guard let path = clientBinaryPath(client) else { return "" }
        return URL(fileURLWithPath: path).lastPathComponent.lowercased()
    }

    nonisolated static func antigravityCLIMetrics(from snapshot: AntigravityUsageSnapshot) -> [UsageMetric] {
        snapshot.groups.enumerated().flatMap { groupIndex, group -> [UsageMetric] in
            let sortedBuckets = group.buckets.enumerated().sorted { lhs, rhs in
                let leftRank = cliBucketSortRank(lhs.element.window)
                let rightRank = cliBucketSortRank(rhs.element.window)
                return leftRank != rightRank ? leftRank < rightRank : lhs.offset < rhs.offset
            }.map(\.element)

            return sortedBuckets.map { bucket in
                let windowLabel = normalizedCLIWindowLabel(bucket.window)
                let detail = bucket.resetAt.map {
                    "Resets \($0.formatted(date: .abbreviated, time: .shortened))"
                }
                return UsageMetric(
                    "\(groupIndex):\(bucket.window)",
                    "\(group.label) · \(windowLabel)",
                    value: bucket.usedFraction * 100,
                    unit: "%",
                    detail: detail,
                    resetsAt: bucket.resetAt
                )
            }
        }
    }

    nonisolated private static func cliBucketSortRank(_ window: String) -> Int {
        switch window.lowercased() {
        case "5h": return 0
        case "daily", "24h": return 1
        case "weekly", "7d": return 2
        case "monthly": return 3
        default: return 4
        }
    }

    nonisolated private static func normalizedCLIWindowLabel(_ window: String) -> String {
        switch window.lowercased() {
        case "5h": return "5-hour"
        case "weekly", "7d": return "Weekly"
        case "daily", "24h": return "Daily"
        case "monthly": return "Monthly"
        default: return window
        }
    }

    nonisolated static func cleanString(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else { return nil }
        return value
    }

    func clean(_ value: String?) -> String? {
        Self.cleanString(value)
    }
}

enum ACPUsageError: LocalizedError {
    case unavailable, signIn(String)
    var errorDescription: String? {
        switch self {
        case .unavailable: "This ACP client is disabled or no longer installed."
        case .signIn(let title): "Open \(title) and sign in again to refresh usage."
        }
    }
}
