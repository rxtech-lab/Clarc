import AppKit
import Foundation
import RxCodeCore
import os

// MARK: - Authentication

extension ACPService {

    static let initializeParams: [String: JSONValue] = [
        "protocolVersion": .number(1),
        "clientCapabilities": .object([
            "fs": .object([
                "readTextFile": .bool(true),
                "writeTextFile": .bool(true)
            ]),
            "terminal": .bool(false),
            "_meta": .object([
                "terminal-auth": .bool(true)
            ])
        ])
    ]

    nonisolated static func isAntigravityClient(_ spec: ACPClientSpec) -> Bool {
        if let registryId = spec.registryId?.lowercased(),
           registryId == "antigravity" || registryId == "antigravity-acp" {
            return true
        }
        switch spec.launch {
        case .binary(let path, _, _), .custom(let path, _, _):
            let name = URL(fileURLWithPath: path).lastPathComponent.lowercased()
            return ["agy", "antigravity", "agy_acp_server", "agy_acp_server.par", "antigravity-acp"].contains(name)
        default:
            return false
        }
    }

    static func initializeParams(for spec: ACPClientSpec) -> [String: JSONValue] {
        var params = initializeParams
        // Both official Antigravity CLI (`agy acp`) and catalog `antigravity-acp`
        // can omit terminal tool updates for client_view_file while their native
        // view_file reports completion. Disable readTextFile so they use native reads.
        if Self.isAntigravityClient(spec),
           var capabilities = params["clientCapabilities"]?.objectValue,
           var fileSystem = capabilities["fs"]?.objectValue {
            fileSystem["readTextFile"] = .bool(false)
            capabilities["fs"] = .object(fileSystem)
            params["clientCapabilities"] = .object(capabilities)
        }
        return params
    }

    /// Cursor loads existing credentials through ACP, so browser login must
    /// use its CLI. OpenCode also needs explicit account and API-key choices.
    func authMethods(spec: ACPClientSpec, cwd: String) async throws -> [ACPAuthMethod] {
        if Self.isCursorClient(spec) {
            return [ACPAuthMethod(
                id: "cursor_login", name: "Cursor Login",
                description: "Sign in to Cursor in your browser using the installed Cursor CLI.",
                kind: .terminal(command: "cursor-agent", args: ["login"], env: [:])
            )]
        }
        if let methods = Self.openCodeAuthMethods(for: spec) { return methods }
        return try await withEphemeralAgent(spec: spec, cwd: cwd, label: "auth-methods", timeout: .seconds(90)) { key in
            let initResult = try await self.sendRequest(key: key, method: "initialize", params: Self.initializeParams(for: spec))
            return ACPAuthMethod.parse(initializeResult: initResult)
        }
    }

    static func isCursorClient(_ spec: ACPClientSpec) -> Bool {
        if spec.registryId == "cursor" { return true }
        switch spec.launch {
        case .binary(let path, _, _), .custom(let path, _, _):
            return URL(fileURLWithPath: path).lastPathComponent == "cursor-agent"
        default:
            return false
        }
    }

    func retireSessions(clientId: String) {
        for key in sessions.keys.filter({ sessions[$0]?.spec.id == clientId }) {
            killSession(key: key)
        }
    }

    func cursorTerminalLogout(spec: ACPClientSpec) async throws -> InteractiveTerminalState {
        guard Self.isCursorClient(spec) else { throw ACPError.protocolMismatch("This client is not Cursor.") }
        let state = try await terminalLogin(spec: spec, command: "cursor-agent", args: ["logout"], env: [:])
        return InteractiveTerminalState(
            title: "Sign Out of \(spec.displayName)", executable: state.executable,
            arguments: state.arguments, environment: state.environment,
            currentDirectory: state.currentDirectory, reportToChat: false
        )
    }

    /// Account sign-in connects the OpenCode subscription without requiring
    /// a manually copied key. Keep API-key entry as an explicit alternative.
    static func openCodeAuthMethods(for spec: ACPClientSpec) -> [ACPAuthMethod]? {
        let isOpenCode: Bool
        if spec.registryId == "opencode" {
            isOpenCode = true
        } else if case .binary(let path, _, _) = spec.launch {
            isOpenCode = URL(fileURLWithPath: path).lastPathComponent == "opencode"
        } else {
            isOpenCode = false
        }
        guard isOpenCode else { return nil }
        return [
            ACPAuthMethod(
                id: "rxcode-opencode-account", name: "OpenCode Account",
                description: "Sign in to your OpenCode account in the browser to use your subscription.",
                kind: .terminal(command: "opencode", args: Self.openCodeAccountAuthArguments(version: spec.installedVersion), env: [:])
            ),
            ACPAuthMethod(
                id: "rxcode-opencode-api-key", name: "OpenCode API Key",
                description: "Use an API key if you already have one. Account sign-in does not require copying a key.",
                kind: .envVar(vars: [
                    .init(name: "OPENCODE_API_KEY", label: "API key")
                ], link: "https://opencode.ai/auth")
            ),
            ACPAuthMethod(
                id: "opencode-login", name: "Other Providers",
                description: "Use the terminal for other providers and browser sign-in. Loading provider choices may take a while.",
                kind: .terminal(command: "opencode", args: ["auth", "login"], env: [:])
            )
        ]
    }

    static func openCodeAccountAuthArguments(version: String?, action: String = "login") -> [String] {
        if version?.trimmingCharacters(in: CharacterSet(charactersIn: "v")).hasPrefix("1.") == true {
            return ["console", action]
        }
        return ["auth", action, "opencode"]
    }

    /// Resolve unknown custom installations at launch rather than assuming
    /// that the executable on PATH has the same major version as the registry.
    static func openCodeAccountAuthCommand(argv: [String], version: String?, action: String = "login") -> [String] {
        if let version, !version.isEmpty { return argv }
        let base = Array(argv.dropLast(3))
        let script = """
        action=$1
        shift
        version=$("$@" --version) || exit $?
        case "$version" in
            1.*|v1.*) exec "$@" console "$action" ;;
            *) exec "$@" auth "$action" opencode ;;
        esac
        """
        return ["/bin/zsh", "-c", script, "rxcode-opencode-account", action] + base
    }

    func supportsLogout(spec: ACPClientSpec, cwd: String) async throws -> Bool {
        try await withEphemeralAgent(spec: spec, cwd: cwd, label: "logout-capability", timeout: .seconds(90)) { key in
            let result = try await self.sendRequest(key: key, method: "initialize", params: Self.initializeParams(for: spec))
            return ACPAuthMethod.supportsLogout(initializeResult: result)
        }
    }

    func signOut(spec: ACPClientSpec, cwd: String) async throws {
        try await withEphemeralAgent(spec: spec, cwd: cwd, label: "logout", timeout: .seconds(90)) { key in
            let result = try await self.sendRequest(key: key, method: "initialize", params: Self.initializeParams(for: spec))
            guard ACPAuthMethod.supportsLogout(initializeResult: result) else {
                throw ACPError.protocolMismatch("This client does not support logout.")
            }
            _ = try await self.sendRequest(key: key, method: "logout", params: [:])
        }
    }

    /// Runs the agent-driven `authenticate` flow. The agent may open a
    /// browser, so the timeout leaves room for the user to finish signing in.
    func authenticate(spec: ACPClientSpec, methodId: String, cwd: String) async throws {
        try await withEphemeralAgent(spec: spec, cwd: cwd, label: "authenticate", timeout: .seconds(300)) { key in
            _ = try await self.sendRequest(key: key, method: "initialize", params: Self.initializeParams(for: spec))
            self.logger.info("[ACP] → authenticate methodId=\(methodId, privacy: .public) client=\(spec.displayName, privacy: .public)")
            _ = try await self.sendRequest(key: key, method: "authenticate", params: ["methodId": .string(methodId)])
        }
    }

    /// OpenCode's terminal login stores provider credentials outside RxCode.
    /// Inspect only the provider entries, never the credential values.
    func hasOpenCodeCredentials() -> Bool {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/opencode/auth.json")
        guard let data = try? Data(contentsOf: url),
              let providers = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]]
        else { return false }
        return providers.values.contains { $0["type"] is String }
    }

    /// Prepare an interactive login for the in-app pseudo-terminal. Do not
    /// inherit noninteractive terminal flags from the agent's GUI environment.
    func terminalLogin(spec: ACPClientSpec, command: String?, args: [String], env: [String: String]) async throws -> InteractiveTerminalState {
        let (executable, launchArgs, launchEnv) = try resolveLaunch(spec.launch)
        var argv = Self.terminalLoginCommand(
            executable: executable, launchArgs: launchArgs, extraArgs: spec.extraArgs,
            command: command, args: args
        )
        if command == "opencode", args == ["auth", "login", "opencode"] {
            argv = Self.openCodeAccountAuthCommand(argv: argv, version: spec.installedVersion)
        }
        var environment = await resolvedEnvironment()
        environment.merge(launchEnv) { _, new in new }
        environment.merge(spec.extraEnv) { _, new in new }
        environment.merge(env) { _, new in new }
        environment = Self.interactiveAuthEnvironment(environment)
        return InteractiveTerminalState(
            title: "Sign In to \(spec.displayName)", executable: argv[0],
            arguments: Array(argv.dropFirst()),
            environment: environment.map { "\($0.key)=\($0.value)" },
            currentDirectory: NSHomeDirectory(), reportToChat: false
        )
    }

    static func interactiveAuthEnvironment(_ environment: [String: String]) -> [String: String] {
        var result = environment
        for name in ["CI", "NO_COLOR", "TERM_PROGRAM", "TERM_PROGRAM_VERSION"] {
            result[name] = nil
        }
        result["TERM"] = "xterm-256color"
        result["COLORTERM"] = "truecolor"
        return result
    }

    /// OpenCode manages provider credentials outside ACP, so its older ACP
    /// server can only sign out through the interactive CLI provider picker.
    func openOpenCodeTerminalLogout(spec: ACPClientSpec) async throws {
        let (executable, launchArgs, launchEnv) = try resolveLaunch(spec.launch)
        var argv = Self.openCodeLogoutCommand(executable: executable, launchArgs: launchArgs)
        if spec.authMethodId == "rxcode-opencode-account" {
            let args = Self.openCodeAccountAuthArguments(version: spec.installedVersion, action: "logout")
            argv = Self.terminalLoginCommand(
                executable: executable, launchArgs: launchArgs, extraArgs: [], command: "opencode", args: args
            )
            argv = Self.openCodeAccountAuthCommand(argv: argv, version: spec.installedVersion, action: "logout")
        }
        let exports = launchEnv.merging(spec.extraEnv) { _, new in new }
        try await openTerminalAuthCommand(argv: argv, exports: exports, label: "Logout")
    }

    private func openTerminalAuthCommand(argv: [String], exports: [String: String], label: String) async throws {
        let path = await resolvedEnvironment()["PATH"]

        var environment = exports
        if let path { environment["PATH"] = path }
        let exportLines = environment.keys.sorted().compactMap { name -> String? in
            guard name.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil,
                  let value = environment[name] else { return nil }
            return "export \(name)=\(Self.shellQuoted(value))"
        }
        let commandLine = argv.map(Self.shellQuoted).joined(separator: " ")
        let script = (["#!/bin/zsh"] + exportLines + [commandLine]).joined(separator: "\n") + "\n"

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RxCode-ACP-\(label)-\(UUID().uuidString).command")
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        let opened = await MainActor.run { NSWorkspace.shared.open(url) }
        guard opened else { throw ACPError.protocolMismatch("Could not open Terminal.") }
    }

    static func terminalLoginCommand(
        executable: String, launchArgs: [String], extraArgs: [String],
        command: String?, args: [String]
    ) -> [String] {
        guard let command else { return [executable] + launchArgs + extraArgs + args }
        if (command == "opencode" || command == "cursor-agent"), let acpIndex = launchArgs.firstIndex(of: "acp") {
            return [executable] + Array(launchArgs[..<acpIndex]) + args
        }
        // A terminal-auth hint may name the agent on PATH even when RxCode
        // installed a different version. Run the same binary used for ACP.
        let resolved = !command.contains("/") && command == URL(fileURLWithPath: executable).lastPathComponent
            ? executable : command
        return [resolved] + args
    }

    static func openCodeLogoutCommand(executable: String, launchArgs: [String]) -> [String] {
        var command = [executable] + launchArgs
        if let acpIndex = command.firstIndex(of: "acp") {
            command = Array(command[..<acpIndex])
        }
        return command + ["auth", "logout"]
    }

    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
