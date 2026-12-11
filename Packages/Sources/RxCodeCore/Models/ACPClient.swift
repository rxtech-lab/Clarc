import Foundation

// MARK: - Registry Schema
// Mirrors the JSON schema served at
// https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json

public struct ACPRegistry: Codable, Sendable {
    public var version: String
    public var agents: [ACPRegistryAgent]
    public var extensions: [ACPRegistryExtension]?

    public init(version: String, agents: [ACPRegistryAgent], extensions: [ACPRegistryExtension]? = nil) {
        self.version = version
        self.agents = agents
        self.extensions = extensions
    }
}

public struct ACPRegistryAgent: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var version: String
    public var description: String
    public var repository: String?
    public var website: String?
    public var authors: [String]?
    public var license: String?
    public var icon: String?
    public var distribution: ACPDistribution

    public init(
        id: String,
        name: String,
        version: String,
        description: String,
        repository: String? = nil,
        website: String? = nil,
        authors: [String]? = nil,
        license: String? = nil,
        icon: String? = nil,
        distribution: ACPDistribution
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.description = description
        self.repository = repository
        self.website = website
        self.authors = authors
        self.license = license
        self.icon = icon
        self.distribution = distribution
    }
}

public struct ACPRegistryExtension: Codable, Hashable, Sendable {
    public var id: String
    public var name: String?
    public var description: String?
}

public struct ACPDistribution: Codable, Hashable, Sendable {
    public var npx: ACPNpxDist?
    public var uvx: ACPUvxDist?
    /// Keyed by platform: darwin-aarch64, darwin-x86_64, linux-*, windows-*
    public var binary: [String: ACPBinaryDist]?

    public init(npx: ACPNpxDist? = nil, uvx: ACPUvxDist? = nil, binary: [String: ACPBinaryDist]? = nil) {
        self.npx = npx
        self.uvx = uvx
        self.binary = binary
    }
}

/// Registry package strings may already contain a version. Always derive the
/// launch spec from the selected registry release so npm and uv cannot drift.
public enum ACPPackageVersion {
    public static func isValid(_ version: String) -> Bool {
        version.range(
            of: #"^[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z]+(?:[.-][0-9A-Za-z]+)*)?(?:\+[0-9A-Za-z]+(?:[.-][0-9A-Za-z]+)*)?$"#,
            options: .regularExpression
        ) != nil
    }

    public static func npx(_ package: String, version: String) -> String? {
        guard isValid(version) else { return nil }
        let name: String
        if let separator = package.dropFirst().lastIndex(of: "@") {
            name = String(package[..<separator])
        } else {
            name = package
        }
        guard validNpmName(name) else { return nil }
        return "\(name)@\(version)"
    }

    public static func uvx(_ package: String, version: String) -> String? {
        guard isValid(version) else { return nil }
        let name = package.components(separatedBy: "==")[0].components(separatedBy: "@")[0]
        guard !name.isEmpty,
              name.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil
        else { return nil }
        return "\(name)@\(version)"
    }

    public static func isPinned(_ launch: ACPClientSpec.LaunchKind, to version: String) -> Bool {
        switch launch {
        case .npx(let package, _, _):
            return npx(package, version: version) == package
        case .uvx(let package, _, _):
            return uvx(package, version: version) == package
                || package.hasSuffix("==\(version)")
        case .binary, .custom:
            return true
        }
    }

    private static func validNpmName(_ name: String) -> Bool {
        name.range(
            of: #"^(?:@[A-Za-z0-9._-]+/)?[A-Za-z0-9._-]+$"#,
            options: .regularExpression
        ) != nil
    }
}

public struct ACPNpxDist: Codable, Hashable, Sendable {
    public var package: String
    public var args: [String]?
    public var env: [String: String]?
}

public struct ACPUvxDist: Codable, Hashable, Sendable {
    public var package: String
    public var args: [String]?
    public var env: [String: String]?
}

public struct ACPBinaryDist: Codable, Hashable, Sendable {
    public var archive: String
    public var cmd: String
    public var args: [String]?
    public var env: [String: String]?
}

// MARK: - Installed Client

/// User-installed instance of an ACP agent. Persisted to
/// `Application Support/RxCode/acp_clients.json`.
public struct ACPClientSpec: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    /// `ACPRegistryAgent.id` this was installed from (if any).
    public var registryId: String?
    /// Version selected from the registry when RxCode installed this client.
    public var installedVersion: String?
    public var displayName: String
    public var enabled: Bool
    /// Method by which this client is launched.
    public var launch: LaunchKind
    /// Model IDs surfaced in the model picker. Populated by probing the agent
    /// at install time (and refreshed on every session start), with manual
    /// entry as a fallback for agents that don't advertise a model selector.
    public var models: [String]
    /// Full model options advertised by the ACP client. `models` is kept as a
    /// lightweight compatibility list of option values, while this stores the
    /// human-readable names shown in the picker.
    public var modelOptions: [ACPModelOption]?
    /// Discovered thinking levels keyed by ACP model value (`""` for clients
    /// without a model selector). Persisted alongside `models`/`modelOptions`
    /// so thinking levels are immediately available across relaunches and
    /// mobile snapshots.
    public var thinkingLevelsByModel: [String: [ReasoningLevel]]?
    /// `SessionConfigId` of the model selector exposed by the agent's
    /// `session/new` response. Present iff the agent advertises a
    /// `category: "model"` config option; used to issue
    /// `session/set_config_option` for live model switching.
    public var modelConfigId: String?
    /// Env var the agent reads the model ID from (e.g. `ANTHROPIC_MODEL`).
    /// When set, RxCode sets this var to the selected model at spawn time.
    /// Used as a fallback for agents that don't expose `modelConfigId`.
    public var modelEnvVar: String?
    public var extraEnv: [String: String]
    public var extraArgs: [String]
    public var iconURL: String?
    /// `AuthMethodId` the user last signed in with via the agent-driven
    /// `authenticate` flow. Replayed when `session/new` reports that
    /// authentication is required.
    public var authMethodId: String?

    public init(
        id: String = UUID().uuidString,
        registryId: String? = nil,
        installedVersion: String? = nil,
        displayName: String,
        enabled: Bool = true,
        launch: LaunchKind,
        models: [String] = [],
        modelOptions: [ACPModelOption]? = nil,
        thinkingLevelsByModel: [String: [ReasoningLevel]]? = nil,
        modelConfigId: String? = nil,
        modelEnvVar: String? = nil,
        extraEnv: [String: String] = [:],
        extraArgs: [String] = [],
        iconURL: String? = nil,
        authMethodId: String? = nil
    ) {
        self.id = id
        self.registryId = registryId
        self.installedVersion = installedVersion
        self.displayName = displayName
        self.enabled = enabled
        self.launch = launch
        self.models = models
        self.modelOptions = modelOptions
        self.thinkingLevelsByModel = thinkingLevelsByModel
        self.modelConfigId = modelConfigId
        self.modelEnvVar = modelEnvVar
        self.extraEnv = extraEnv
        self.extraArgs = extraArgs
        self.iconURL = iconURL
        self.authMethodId = authMethodId
    }

    public enum LaunchKind: Codable, Hashable, Sendable {
        /// Run via `npx -y <package>` (Node required on PATH).
        case npx(package: String, args: [String], env: [String: String])
        /// Run via `uvx <package>` (uv required on PATH).
        case uvx(package: String, args: [String], env: [String: String])
        /// Run a binary already on disk at `path`.
        case binary(path: String, args: [String], env: [String: String])
        /// Run an arbitrary user-supplied command.
        case custom(command: String, args: [String], env: [String: String])

        public var displayKind: String {
            switch self {
            case .npx: return "npx"
            case .uvx: return "uvx"
            case .binary: return "binary"
            case .custom: return "custom"
            }
        }
    }
}

// MARK: - Authentication

/// A sign-in method advertised in the agent's `initialize` response
/// (`authMethods`). Mirrors the ACP `AuthMethod` schema, including the
/// `env_var` and `terminal` method types and Zed's `terminal-auth` meta.
public struct ACPAuthMethod: Hashable, Sendable, Identifiable {
    public struct EnvVar: Hashable, Sendable {
        public var name: String
        public var label: String?
        public var secret: Bool
        public var optional: Bool

        public init(name: String, label: String? = nil, secret: Bool = true, optional: Bool = false) {
            self.name = name
            self.label = label
            self.secret = secret
            self.optional = optional
        }
    }

    public enum Kind: Hashable, Sendable {
        /// The agent runs the flow itself when the client calls `authenticate`.
        case agent
        /// The client supplies credentials as environment variables at launch.
        case envVar(vars: [EnvVar], link: String?)
        /// The user signs in interactively by running the agent in a terminal.
        /// `command == nil` means "the agent's own launch command".
        case terminal(command: String?, args: [String], env: [String: String])
    }

    public var id: String
    public var name: String
    public var description: String?
    public var kind: Kind

    public init(id: String, name: String, description: String? = nil, kind: Kind = .agent) {
        self.id = id
        self.name = name
        self.description = description
        self.kind = kind
    }

    /// Parses `authMethods` from an `initialize` result. Unknown method
    /// types are dropped so the UI never offers a flow it can't run.
    public static func parse(initializeResult: JSONValue) -> [ACPAuthMethod] {
        guard let methods = initializeResult["authMethods"]?.arrayValue else { return [] }
        return methods.compactMap(parse(method:))
    }

    /// ACP permits `logout` only when the agent advertises this capability.
    public static func supportsLogout(initializeResult: JSONValue) -> Bool {
        initializeResult["agentCapabilities"]?["auth"]?["logout"]?.objectValue != nil
    }

    static func parse(method value: JSONValue) -> ACPAuthMethod? {
        guard let id = value["id"]?.stringValue, !id.isEmpty else { return nil }
        let name = value["name"]?.stringValue ?? id
        let description = value["description"]?.stringValue

        switch value["type"]?.stringValue ?? "agent" {
        case "agent":
            if let terminal = value["_meta"]?["terminal-auth"], terminal.objectValue != nil {
                return ACPAuthMethod(
                    id: id,
                    name: terminal["label"]?.stringValue ?? name,
                    description: description,
                    kind: .terminal(
                        command: terminal["command"]?.stringValue,
                        args: stringArray(terminal["args"]),
                        env: stringMap(terminal["env"])
                    )
                )
            }
            return ACPAuthMethod(id: id, name: name, description: description)
        case "env_var":
            var vars: [EnvVar] = (value["vars"]?.arrayValue ?? []).compactMap { item in
                guard let varName = item["name"]?.stringValue, !varName.isEmpty else { return nil }
                return EnvVar(
                    name: varName,
                    label: item["label"]?.stringValue,
                    secret: item["secret"]?.boolValue ?? true,
                    optional: item["optional"]?.boolValue ?? false
                )
            }
            if vars.isEmpty, let varName = value["varName"]?.stringValue, !varName.isEmpty {
                vars = [EnvVar(name: varName)]
            }
            guard !vars.isEmpty else { return nil }
            return ACPAuthMethod(
                id: id, name: name, description: description,
                kind: .envVar(vars: vars, link: value["link"]?.stringValue)
            )
        case "terminal":
            return ACPAuthMethod(
                id: id, name: name, description: description,
                kind: .terminal(command: nil, args: stringArray(value["args"]), env: stringMap(value["env"]))
            )
        default:
            return nil
        }
    }

    private static func stringArray(_ value: JSONValue?) -> [String] {
        value?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    private static func stringMap(_ value: JSONValue?) -> [String: String] {
        (value?.objectValue ?? [:]).compactMapValues(\.stringValue)
    }
}

// MARK: - Platform Helpers

public enum ACPPlatform {
    /// Returns the registry platform key matching the running host, or nil if unsupported.
    public static var current: String {
        #if arch(arm64)
        return "darwin-aarch64"
        #elseif arch(x86_64)
        return "darwin-x86_64"
        #else
        return "darwin-unknown"
        #endif
    }
}

// MARK: - Model Discovery

/// A single model exposed by an agent's `session/new` configOptions entry.
/// Mirrors `SessionConfigSelectOption` in the ACP schema.
public struct ACPModelOption: Codable, Hashable, Sendable {
    /// `SessionConfigValueId` — the model id passed back to
    /// `session/set_config_option`.
    public var value: String
    /// Human-readable label.
    public var name: String
    public var description: String?
    /// Provider group advertised by the ACP model selector, when present.
    public var groupId: String?
    public var groupName: String?

    public init(value: String, name: String, description: String? = nil, groupId: String? = nil, groupName: String? = nil) {
        self.value = value
        self.name = name
        self.description = description
        self.groupId = groupId
        self.groupName = groupName
    }
}

/// Model selector discovered from an agent's `session/new` response — a
/// `SessionConfigOption` with `category: "model"` and `type: "select"`.
public struct ACPModelConfig: Codable, Hashable, Sendable {
    /// `SessionConfigId` used to switch the model via
    /// `session/set_config_option`.
    public var configId: String
    public var currentValue: String?
    public var options: [ACPModelOption]

    public init(configId: String, currentValue: String? = nil, options: [ACPModelOption]) {
        self.configId = configId
        self.currentValue = currentValue
        self.options = options
    }
}
