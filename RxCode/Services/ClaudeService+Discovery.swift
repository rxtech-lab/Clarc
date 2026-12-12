import AppKit
import Foundation
import RxCodeCore
import RxAgentProcess
import os

// MARK: - Discovery & Environment

extension ClaudeCodeServer {

    // The SDK's model options omit the effort metadata in the CLI's initialize reply.
    struct ModelCatalog: Sendable {
        let models: [AgentModel]
        let efforts: [String: [String]]
        let fastModeDefaults: [String: Bool]

        nonisolated init?(line: String) {
            guard let frame = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)),
                  frame["type"]?.stringValue == "control_response",
                  let response = frame["response"], response["request_id"]?.stringValue == "rxcode-models",
                  let entries = response["response"]?["models"]?.arrayValue, !entries.isEmpty else { return nil }
            var models: [AgentModel] = []
            var fastModes: [String: Bool] = [:]
            var efforts: [String: [String]] = [:]
            for entry in entries {
                guard let id = entry["value"]?.stringValue, !id.isEmpty else { continue }
                if entry["supportsFastMode"]?.boolValue == true { fastModes[id] = false }
                if entry["supportsEffort"]?.boolValue == false {
                    efforts[id] = []
                } else if let levels = entry["supportedEffortLevels"]?.arrayValue {
                    efforts[id] = levels.compactMap(\.stringValue)
                }
                guard id != "default" else { continue }
                models.append(AgentModel(provider: .claudeCode, id: id,
                                         displayName: entry["displayName"]?.stringValue ?? id,
                                         description: entry["description"]?.stringValue ?? ""))
            }
            self.models = models
            self.fastModeDefaults = fastModes
            self.efforts = efforts
        }
    }

    func modelCatalog(binary: String) async -> ModelCatalog? {
        guard let process = try? ManagedProcess.launch(
            executable: binary,
            arguments: ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                        "--no-session-persistence", "--strict-mcp-config", "--mcp-config", #"{"mcpServers":{}}"#],
            environment: await resolvedEnvironment(), workingDirectory: FileManager.default.temporaryDirectory.path
        ) else { return nil }
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            await process.terminate()
        }
        defer { timeout.cancel() }
        let lines = process.stdoutLines()
        let request = #"{"type":"control_request","request_id":"rxcode-models","request":{"subtype":"initialize"}}"#
        var result: ModelCatalog?
        do {
            try process.write(line: request)
            for await line in lines {
                result = ModelCatalog(line: line)
                if result != nil { break }
            }
        } catch {
            logger.debug("Claude model discovery failed: \(error.localizedDescription)")
        }
        await process.terminate()
        return result
    }

    // MARK: - Shell PATH Resolution

    /// Compose a PATH that lets the spawned `claude` CLI find `node` and
    /// related tools regardless of where the user installed them.
    ///
    /// Combines, in priority order:
    ///   1. The user's interactive login shell PATH (captures nvm/asdf/.zshrc init)
    ///   2. Well-known tool directories (Homebrew, npm-global, nvm latest)
    ///   3. The GUI process's existing PATH as a final fallback
    /// The merge is cached against the login-shell PATH it was built from, so a
    /// re-probed PATH (the resolver refreshes in the background) rebuilds it
    /// instead of pinning the stale answer for the process.
    func resolvedShellPath() async -> String {
        let loginShellPath = await readUserShellPath()
        if let cached = cachedShellPath, cachedShellPathSource == loginShellPath {
            return cached
        }

        var paths: [String] = []
        var seen = Set<String>()
        func add(_ entry: String) {
            let trimmed = entry.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
            paths.append(trimmed)
        }

        if let loginShellPath {
            for component in loginShellPath.split(separator: ":") { add(String(component)) }
        }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for dir in [
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.npm-global/bin",
        ] { add(dir) }

        if let nvmBin = latestNvmBinDirectory(home: home) { add(nvmBin) }

        if let existing = ProcessInfo.processInfo.environment["PATH"] {
            for component in existing.split(separator: ":") { add(String(component)) }
        }

        let combined = paths.joined(separator: ":")
        cachedShellPath = combined
        cachedShellPathSource = loginShellPath
        logger.info("Resolved shell PATH for subprocess (entries=\(paths.count))")
        return combined
    }

    /// The user's login-shell `$PATH`, via the process-wide resolver so the
    /// `/bin/zsh -ilc` round trip is paid once per machine rather than once per
    /// backend per launch.
    func readUserShellPath() async -> String? {
        await ShellPathResolver.shared.current()
    }

    /// Locate the bin directory of the most recent nvm-installed Node, if any.
    /// Defends against shell readout failure for nvm users.
    func latestNvmBinDirectory(home: String) -> String? {
        let root = "\(home)/.nvm/versions/node"
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: root) else { return nil }
        for entry in entries.sorted(by: >) {
            let bin = "\(root)/\(entry)/bin"
            if fm.isExecutableFile(atPath: "\(bin)/node") { return bin }
        }
        return nil
    }

    /// Build the full environment dictionary for spawned subprocesses,
    /// inheriting the GUI environment but with PATH replaced by ``resolvedShellPath()``.
    func resolvedEnvironment() async -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = await resolvedShellPath()
        return env
    }

    /// Prime the shell PATH cache so the first user message doesn't pay the
    /// `/bin/zsh -ilc` round trip in its critical path. Safe to call multiple
    /// times — `resolvedShellPath()` is idempotent.
    func prewarm() async {
        _ = await resolvedShellPath()
    }

    // MARK: - Binary Discovery

    /// Well-known paths searched in order before falling back to the shell.
    static var candidatePaths: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            AgentRuntimeInstaller.executablePath(for: .claude),
            "/usr/local/bin/claude",
            "/opt/homebrew/bin/claude",
            "\(home)/.local/bin/claude",
            "\(home)/.npm-global/bin/claude",
        ]
    }

    /// Locate the `claude` binary on this machine.
    func findClaudeBinary() async -> String? {
        let fm = FileManager.default

        for path in Self.candidatePaths {
            // Resolve symlinks before checking
            let resolved = (path as NSString).resolvingSymlinksInPath
            if fm.fileExists(atPath: resolved) && fm.isExecutableFile(atPath: path) {
                logger.info("Found claude binary at \(path, privacy: .public) -> \(resolved, privacy: .public)")
                return path
            }
        }

        // Shell fallback
        logger.info("Trying shell fallback to locate claude binary")
        do {
            let result = try await runShellCommand("/bin/zsh", arguments: ["-ilc", "whence -p claude"])
            let path = result.trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty, fm.isExecutableFile(atPath: path) {
                logger.info("Found claude binary via shell at \(path, privacy: .public)")
                return path
            }
        } catch {
            logger.warning("Shell fallback failed: \(error, privacy: .public)")
        }

        logger.error("claude binary not found")
        return nil
    }

    // MARK: - Local Command

    /// Run a local slash command (e.g. "/cost", "/usage") and return stdout.
    func runLocalCommand(_ command: String) async throws -> String {
        guard let binary = await findClaudeBinary() else {
            throw ClaudeError.binaryNotFound
        }

        let output = try await runShellCommand(binary, arguments: ["-p", command, "--output-format", "text"])
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Run `/context` for a session and parse the used percentage.
    /// Returns nil if the session has no context info or parsing fails.
    func fetchContextPercentage(sessionId: String, cwd: String) async -> Double? {
        guard let binary = await findClaudeBinary() else { return nil }
        do {
            let output = try await runShellCommand(
                binary,
                arguments: ["-p", "/context", "--output-format", "text", "--resume", sessionId],
                cwd: cwd
            )
            // Parse "Tokens: 24.2k / 200k (12%)" pattern
            guard let match = output.range(of: #"\((\d+(?:\.\d+)?)%\)"#, options: .regularExpression) else {
                return nil
            }
            let captured = output[match].dropFirst(1).dropLast(2) // remove "(" and "%)"
            return Double(captured)
        } catch {
            logger.warning("Failed to fetch context: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Version Check

    /// Run `claude --version` and return the version string.
    func checkVersion() async throws -> String {
        guard let binary = await findClaudeBinary() else {
            throw ClaudeError.binaryNotFound
        }

        let output = try await runShellCommand(binary, arguments: ["--version"])
        let version = output.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s*\(Claude Code\)"#, with: "", options: .regularExpression)

        guard !version.isEmpty else {
            throw ClaudeError.versionCheckFailed("Empty version output")
        }

        logger.info("Claude CLI version: \(version, privacy: .public)")
        return version
    }

    /// Whether `claude auth status` reports a logged-in account.
    func isSignedIn() async -> Bool {
        guard let binary = await findClaudeBinary(),
              let output = try? await runShellCommand(binary, arguments: ["auth", "status"]),
              let data = output.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return object["loggedIn"] as? Bool ?? false
    }

    /// Try sign-in without a terminal. A prompt or a stalled login lets the
    /// caller retry in Terminal, where the user can answer interactively.
    func signIn() async throws {
        guard let binary = await findClaudeBinary() else { throw ClaudeError.binaryNotFound }
        try await runLoginProcess(binary: binary)
    }

    func signOut() async throws {
        guard let binary = await findClaudeBinary() else { throw ClaudeError.binaryNotFound }
        _ = try await runShellCommand(binary, arguments: ["auth", "logout"])
    }

    func runLoginProcess(
        binary: String,
        timeout: Duration = .seconds(90),
        environment: [String: String]? = nil
    ) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["auth", "login"]
        if let environment {
            process.environment = environment
        } else {
            process.environment = await resolvedEnvironment()
        }
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        enum LoginEvent: Sendable {
            case output(String)
            case exited
            case timedOut
        }
        let (events, continuation) = AsyncStream<LoginEvent>.makeStream()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                continuation.yield(.output(String(decoding: data, as: UTF8.self)))
            }
        }
        process.terminationHandler = { _ in
            continuation.yield(.exited)
        }
        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            continuation.finish()
            throw error
        }
        output.fileHandleForWriting.closeFile()
        let timer = Task {
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { continuation.yield(.timedOut) }
        }
        defer {
            timer.cancel()
            output.fileHandleForReading.readabilityHandler = nil
            continuation.finish()
        }

        var recentOutput = ""
        for await event in events {
            switch event {
            case .output(let text):
                recentOutput = String((recentOutput + text).suffix(4096))
                if Self.requiresInteractiveLogin(recentOutput) {
                    if process.isRunning { process.terminate() }
                    throw ClaudeError.interactiveLoginRequired
                }
            case .timedOut:
                if process.isRunning { process.terminate() }
                throw ClaudeError.interactiveLoginRequired
            case .exited:
                guard process.terminationStatus == 0 else {
                    throw ClaudeError.spawnFailed("Sign-in exited with status \(process.terminationStatus).")
                }
                return
            }
        }
    }

    static func requiresInteractiveLogin(_ output: String) -> Bool {
        let text = output.lowercased()
        return ((text.contains("code") || text.contains("token")) &&
                (text.contains("paste") || text.contains("enter") || text.contains("type"))) ||
            text.contains("press enter") || text.contains("press return") ||
            text.contains("use arrow keys")
    }

    @MainActor
    static func openLoginInTerminal(binary: String) throws {
        let quoted = "'" + binary.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let script = "#!/bin/zsh\n\(quoted) auth login\n"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RxCode-Claude-Login-\(UUID().uuidString).command")
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        guard NSWorkspace.shared.open(url) else {
            throw ClaudeError.spawnFailed("Could not open Terminal.")
        }
    }

    // MARK: - Shell Command Runner

    /// Run a simple command and return its stdout as a String.
    /// Uses async termination handling to avoid blocking the actor's cooperative thread.
    ///
    /// `injectPath` controls whether the spawned process receives the resolved
    /// shell PATH. Set to `false` when this method is itself used to *resolve*
    /// the shell PATH, to break the chicken-and-egg loop.
    func runShellCommand(
        _ command: String,
        arguments: [String] = [],
        cwd: String? = nil,
        injectPath: Bool = true
    ) async throws -> String {
        let proc = Process()
        let pipe = Pipe()

        proc.executableURL = URL(fileURLWithPath: command)
        proc.arguments = arguments
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        proc.environment = injectPath
            ? await resolvedEnvironment()
            : ProcessInfo.processInfo.environment
        if let cwd { proc.currentDirectoryURL = URL(fileURLWithPath: cwd) }

        try proc.run()

        let output = Task { await pipe.fileHandleForReading.readToEndAsync() }
        // Wait for process exit asynchronously instead of blocking
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            proc.terminationHandler = { _ in
                continuation.resume()
            }
        }

        let data = await output.value
        return String(data: data, encoding: .utf8) ?? ""
    }
}
