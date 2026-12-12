import Foundation
import RxCodeCore
import os

extension CodexAppServer {
    func fetchRateLimits() async -> RateLimitUsage? {
        guard let binary = await findCodexBinary() else {
            logger.warning("Skipping Codex rate-limit fetch because no codex binary was found")
            return nil
        }
        do {
            let streamId = UUID()
            let handles = try await spawnAppServer(binary: binary, streamId: streamId, cwd: nil)
            defer { finalize(streamId: streamId) }
            let usage = try await readRateLimits(stdin: handles.stdin, stdout: handles.stdout.fileHandleForReading)
            logger.info("Codex rate limits 5h=\(usage.fiveHourPercent)% 7d=\(usage.sevenDayPercent)%")
            return usage
        } catch is CancellationError {
            return nil
        } catch {
            logger.warning("Codex rate-limit fetch failed: \(error.localizedDescription)")
            return nil
        }
    }

    func readRateLimits(stdin: FileHandle, stdout: FileHandle, timeout: Duration = .seconds(15)) async throws -> RateLimitUsage {
        try await withThrowingTaskGroup(of: RateLimitUsage.self) { group in
            group.addTask { try await self.requestRateLimits(stdin: stdin, stdout: stdout) }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw CodexError.rateLimitsFailed("The app server timed out.")
            }
            defer { group.cancelAll() }
            guard let usage = try await group.next() else { throw CancellationError() }
            return usage
        }
    }

    private func requestRateLimits(stdin: FileHandle, stdout: FileHandle) async throws -> RateLimitUsage {
        try Task.checkCancellation()
        try Self.writeJSONLine(Self.request(id: 1, method: "initialize", params: initializeParams()), to: stdin)
        var pendingID = "1"
        for await line in stdout.lineStream() {
            try Task.checkCancellation()
            // Rolling notifications can be sparse or describe a different quota bucket.
            guard let object = Self.decodeObject(line), let id = Self.idString(object["id"]) else { continue }
            if object["method"] != nil {
                try Self.writeJSONLine(Self.response(id: id, result: [:]), to: stdin)
                continue
            }
            guard id == pendingID else { continue }
            if let error = object["error"] {
                throw CodexError.rateLimitsFailed(error.objectValue?["message"]?.stringValue ?? "The app server rejected the request.")
            }
            guard let result = object["result"], !result.isNull else {
                throw CodexError.rateLimitsFailed("The app server returned no result.")
            }
            if id == "1" {
                try Self.writeJSONLine(Self.notification(method: "initialized", params: [:]), to: stdin)
                try Self.writeJSONLine(Self.request(id: 2, method: "account/rateLimits/read", params: .null), to: stdin)
                pendingID = "2"
            } else {
                guard let usage = Self.parseCodexRateLimits(from: result) else {
                    throw CodexError.rateLimitsFailed("The account returned no usage windows.")
                }
                return usage
            }
        }
        try Task.checkCancellation()
        throw CodexError.rateLimitsFailed("The app server closed before replying.")
    }

    func fetchModelsFromDebugCommand(binary: String) async -> [AgentModel] {
        do {
            let output = try await runShellCommand(binary, arguments: ["debug", "models"])
            guard let value = Self.decodeJSONValue(output) else {
                logger.warning("Could not decode codex debug models output as JSON")
                return []
            }
            return Self.parseModels(from: value)
        } catch {
            logger.warning("Codex debug models failed: \(error.localizedDescription)")
            return []
        }
    }

    func spawnAppServer(binary: String, streamId: UUID, cwd: String?, configOverrides: [String] = []) async throws -> (process: Process, stdin: FileHandle, stdout: Pipe) {
        let launchStartedAt = Date()
        logger.info("[CodexAppServer] launch start stream=\(streamId) cwd=\(cwd ?? "<nil>", privacy: .public) overrides=\(configOverrides.count)")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        let env = await resolvedEnvironment()
        var arguments = ["app-server", "--listen", "stdio://"] + configOverrides
        // Recent Codex routes tool execution (terminal commands, apply_patch)
        // through a separate `codex-code-mode-host` sidecar binary. The Homebrew
        // Cask ships only the main `codex` binary, so the sidecar is missing and
        // every edit/command fails with "code-mode host ... No such file". When we
        // can't locate the sidecar, disable the feature so execution runs directly.
        if !Self.codeModeHostAvailable(binary: binary, path: env["PATH"]) {
            arguments += ["-c", "features.code_mode_host=false"]
            logger.warning("[CodexAppServer] codex-code-mode-host sidecar not found; disabling code_mode_host feature so tool execution runs directly")
        }
        process.arguments = arguments
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        process.environment = env

        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            try AgentProcessLifetime.run(process)
        } catch {
            throw CodexError.spawnFailed([cwd, error.localizedDescription].compactMap { $0 }.joined(separator: "\n"))
        }
        let elapsed = Date().timeIntervalSince(launchStartedAt)
        logger.info("[CodexAppServer] process launched pid=\(process.processIdentifier) stream=\(streamId) after=\(String(format: "%.2f", elapsed), privacy: .public)s binary=\(binary, privacy: .public)")

        let stdinHandle = stdin.fileHandleForWriting
        running[streamId] = RunningProcess(process: process, stdin: stdinHandle)
        readStderr(stderr, process: process)
        return (process, stdinHandle, stdout)
    }

    func readStderr(_ stderr: Pipe, process: Process) {
        // A blocking `readDataToEndOfFile()` here would pin a cooperative
        // thread for the whole life of the app server; with a few servers
        // alive that starves the pool and every Codex turn stalls.
        Task.detached { [weak self] in
            for await line in stderr.fileHandleForReading.lineStream() {
                await self?.appendStderr(line + "\n", process: process)
            }
        }
    }

    private func appendStderr(_ text: String, process: Process) {
        // An Agent process can belong to a different stream on its next turn.
        guard let streamId = running.first(where: { $0.value.process === process })?.key else { return }
        appendStderr(text, streamId: streamId)
    }

    func appendStderr(_ text: String, streamId: UUID) {
        stderrBuffers[streamId, default: ""] += text
    }

    /// Whether the `codex-code-mode-host` sidecar (spawned by Codex for tool
    /// execution when the `code_mode_host` feature is on) can be located. Mirrors
    /// how Codex resolves it: the `CODEX_CODE_MODE_HOST_PATH` env override, a
    /// sibling of the `codex` binary (and of its symlink target — the Homebrew
    /// symlink dir differs from the Caskroom target dir), the native binary dir
    /// of an npm install, or the shell `PATH`. A false negative is costly: newer
    /// Codex refuses every tool call with "code-mode host is disabled".
    static func codeModeHostAvailable(binary: String, path: String?) -> Bool {
        let fm = FileManager.default
        let hostName = "codex-code-mode-host"

        if let explicit = ProcessInfo.processInfo.environment["CODEX_CODE_MODE_HOST_PATH"],
           !explicit.isEmpty, fm.isExecutableFile(atPath: explicit) {
            return true
        }

        let binaryDir = (binary as NSString).deletingLastPathComponent
        let resolvedDir = ((binary as NSString).resolvingSymlinksInPath as NSString).deletingLastPathComponent
        for dir in [binaryDir, resolvedDir] where !dir.isEmpty {
            if fm.isExecutableFile(atPath: (dir as NSString).appendingPathComponent(hostName)) {
                return true
            }
        }

        for dir in npmVendorBinDirs(resolvedCodexDir: resolvedDir) {
            if fm.isExecutableFile(atPath: (dir as NSString).appendingPathComponent(hostName)) {
                return true
            }
        }

        if let path, !path.isEmpty {
            for dir in path.split(separator: ":") where !dir.isEmpty {
                if fm.isExecutableFile(atPath: (String(dir) as NSString).appendingPathComponent(hostName)) {
                    return true
                }
            }
        }

        return false
    }

    /// Native `bin` dirs of an npm-installed Codex. There `codex` resolves to the
    /// `@openai/codex/bin/codex.js` launcher, while the real binary and its
    /// sidecar live in a platform package's `vendor/<target-triple>/bin` — either
    /// inside `@openai/codex` itself, nested under its `node_modules`, or hoisted
    /// as a sibling (`@openai/codex-darwin-arm64`).
    static func npmVendorBinDirs(resolvedCodexDir: String) -> [String] {
        let fm = FileManager.default
        let packageRoot = (resolvedCodexDir as NSString).deletingLastPathComponent
        let scopeDir = (packageRoot as NSString).deletingLastPathComponent
        guard (scopeDir as NSString).lastPathComponent == "@openai" else { return [] }

        func packages(in dir: String) -> [String] {
            let names = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
            return names.filter { $0.hasPrefix("codex") }.map { (dir as NSString).appendingPathComponent($0) }
        }

        let packageDirs = [packageRoot]
            + packages(in: (packageRoot as NSString).appendingPathComponent("node_modules/@openai"))
            + packages(in: scopeDir)
        var result: [String] = []
        for package in packageDirs {
            let vendor = (package as NSString).appendingPathComponent("vendor")
            for triple in (try? fm.contentsOfDirectory(atPath: vendor)) ?? [] {
                result.append(((vendor as NSString).appendingPathComponent(triple) as NSString).appendingPathComponent("bin"))
            }
        }
        return result
    }

    func findNvmCodexBinary(root: String) -> String? {
        let fm = FileManager.default
        guard let versions = try? fm.contentsOfDirectory(atPath: root) else { return nil }
        for version in versions.sorted(by: >) {
            let candidate = "\(root)/\(version)/bin/codex"
            let resolved = (candidate as NSString).resolvingSymlinksInPath
            if fm.fileExists(atPath: resolved) && fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    /// The environment for spawned `codex` processes: the GUI environment with
    /// the login-shell `PATH`.
    ///
    /// The resolver owns the caching (shared with the other backends, and
    /// remembered across launches), so asking it every time costs an actor hop
    /// and picks up a re-probed PATH without a relaunch.
    func resolvedEnvironment() async -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        if let shellPath = await ShellPathResolver.shared.current(), !shellPath.isEmpty {
            env["PATH"] = shellPath
        }
        return env
    }

    /// Prime the shell PATH cache so the first user message doesn't pay the
    /// `/bin/zsh -ilc` round trip in its critical path.
    func prewarm() async {
        _ = await resolvedEnvironment()
    }

    func runShellCommand(_ executable: String, arguments: [String], injectPath: Bool = true) async throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if injectPath {
            process.environment = await resolvedEnvironment()
        }
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        // Wait for exit asynchronously. `waitUntilExit()` parked this actor — and
        // a cooperative thread — for the whole spawn, which on a cold launch is
        // seconds of an agent CLI starting up.
        let exited = Self.terminationSignal(for: process)
        try process.run()
        let output = Task { await stdout.fileHandleForReading.readToEndAsync() }
        let errors = Task { await stderr.fileHandleForReading.readToEndAsync() }
        await exited.value
        let out = String(decoding: await output.value, as: UTF8.self)
        if process.terminationStatus != 0 {
            let err = String(decoding: await errors.value, as: UTF8.self)
            throw CodexError.versionCheckFailed(err.isEmpty ? out : err)
        }
        return out
    }

    /// Install a termination handler on `process` and return a task that
    /// completes once it exits. Call this *before* `run()`: a process that exits
    /// immediately would otherwise finish before anyone is listening. The stream
    /// buffers the finish, so an early exit still wakes the awaiting caller.
    nonisolated static func terminationSignal(for process: Process) -> Task<Void, Never> {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in continuation.finish() }
        return Task { for await _ in stream {} }
    }
}
