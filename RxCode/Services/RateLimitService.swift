import Foundation
import RxCodeCore
import os

/// Fetches Claude Code account usage limits through the `claude` CLI's
/// stream-json `get_usage` control request instead of reading OAuth tokens or
/// calling Anthropic's OAuth endpoints directly.
actor RateLimitService {

    static let shared = RateLimitService()

    private let logger = Logger(subsystem: "com.claudework", category: "RateLimitService")
    private let executableURL: URL?
    private let customEnvironment: [String: String]?

    private enum FetchError: LocalizedError {
        case spawnFailed(String)
        case controlFailed(String)
        case timedOut
        case closedBeforeReply

        var errorDescription: String? {
            switch self {
            case .spawnFailed(let detail):
                "Failed to spawn claude CLI: \(detail)"
            case .controlFailed(let detail):
                detail
            case .timedOut:
                "The claude CLI timed out while reading usage."
            case .closedBeforeReply:
                "The claude CLI closed before returning usage."
            }
        }
    }

    static let cliArguments: [String] = [
        "--print",
        "--input-format", "stream-json",
        "--output-format", "stream-json",
        "--verbose",
        "--no-session-persistence",
        "--strict-mcp-config",
        "--tools", "",
        "--disable-slash-commands",
    ]

    init(executableURL: URL? = nil, environment: [String: String]? = nil) {
        self.executableURL = executableURL
        self.customEnvironment = environment
    }

    func fetchUsage(
        using claude: ClaudeCodeServer? = nil,
        forceRefresh: Bool = false,
        timeout: Duration = .seconds(15)
    ) async -> RateLimitUsage? {
        _ = forceRefresh
        if executableURL == nil && AppSupport.isTestProcess {
            return nil
        }

        let binary: String?
        if let executableURL {
            binary = executableURL.path
        } else if let claude {
            binary = await claude.findClaudeBinary()
        } else {
            binary = await Self.discoverClaudeBinary()
        }

        guard let binary else {
            logger.debug("[RateLimit] Skipping Claude usage fetch because no claude binary was found")
            return nil
        }

        let environment: [String: String]
        if let customEnvironment {
            environment = customEnvironment
        } else if let claude {
            environment = Self.sanitizedEnvironment(await claude.resolvedEnvironment())
        } else {
            environment = Self.sanitizedEnvironment(await Self.defaultEnvironment())
        }

        do {
            let usage = try await runUsageControlQuery(
                binary: binary,
                environment: environment,
                timeout: timeout
            )
            if let usage {
                logger.info("[RateLimit] Claude CLI 5h=\(usage.fiveHourPercent)% 7d=\(usage.sevenDayPercent)%")
            } else {
                logger.debug("[RateLimit] Claude CLI reported no active rate limits")
            }
            return usage
        } catch is CancellationError {
            return nil
        } catch {
            logger.warning("[RateLimit] Claude CLI usage fetch failed: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - CLI Process

    private func runUsageControlQuery(
        binary: String,
        environment: [String: String],
        timeout: Duration
    ) async throws -> RateLimitUsage? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = Self.cliArguments
        process.environment = environment

        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            try process.run()
        } catch {
            throw FetchError.spawnFailed(error.localizedDescription)
        }

        let stderrTask = Task.detached {
            _ = await stderr.fileHandleForReading.readToEndAsync()
        }

        let stdinHandle = stdin.fileHandleForWriting
        let stdoutHandle = stdout.fileHandleForReading

        defer {
            try? stdinHandle.close()
            if process.isRunning {
                process.terminate()
                let pid = process.processIdentifier
                Task.detached {
                    try? await Task.sleep(for: .seconds(1))
                    if process.isRunning {
                        kill(pid, SIGKILL)
                    }
                }
            }
            stderrTask.cancel()
        }

        return try await withThrowingTaskGroup(of: RateLimitUsage?.self) { group in
            group.addTask {
                try await Self.requestUsage(stdin: stdinHandle, stdout: stdoutHandle)
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw FetchError.timedOut
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }

    private static func requestUsage(stdin: FileHandle, stdout: FileHandle) async throws -> RateLimitUsage? {
        try Task.checkCancellation()
        let initID = "rxcode-init-1"
        let usageID = "rxcode-usage-2"

        try writeControlRequest(id: initID, subtype: "initialize", to: stdin)
        var waitingForUsage = false

        for await line in stdout.lineStream() {
            try Task.checkCancellation()
            guard let frame = decodeObject(line),
                  frame["type"]?.stringValue == "control_response",
                  let envelope = frame["response"]?.objectValue,
                  let requestID = envelope["request_id"]?.stringValue
            else { continue }

            let subtype = envelope["subtype"]?.stringValue ?? ""
            if !waitingForUsage {
                guard requestID == initID else { continue }
                if subtype == "error" {
                    throw FetchError.controlFailed(envelope["error"]?.stringValue ?? "Claude CLI initialize failed.")
                }
                try writeControlRequest(id: usageID, subtype: "get_usage", to: stdin)
                waitingForUsage = true
            } else {
                guard requestID == usageID else { continue }
                if subtype == "error" {
                    throw FetchError.controlFailed(envelope["error"]?.stringValue ?? "Claude CLI get_usage failed.")
                }
                guard let payload = envelope["response"] else { return nil }
                return parseUsage(from: payload)
            }
        }

        try Task.checkCancellation()
        throw FetchError.closedBeforeReply
    }

    // MARK: - Wire Encoding & Parsing

    private static func writeControlRequest(id: String, subtype: String, to handle: FileHandle) throws {
        let frame: JSONValue = .object([
            "type": .string("control_request"),
            "request_id": .string(id),
            "request": .object(["subtype": .string(subtype)]),
        ])
        let data = try JSONEncoder().encode(frame)
        try handle.write(contentsOf: data)
        try handle.write(contentsOf: Data([0x0A]))
    }

    private static func decodeObject(_ line: String) -> [String: JSONValue]? {
        guard let data = line.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return nil }
        return value.objectValue
    }

    /// Parses the `response` object inside a Claude CLI `get_usage` control response.
    nonisolated static func parseUsage(from payload: JSONValue) -> RateLimitUsage? {
        guard let root = payload.objectValue else { return nil }
        if let available = root["rate_limits_available"]?.boolValue, !available {
            return nil
        }

        let rateLimits = root["rate_limits"]?.objectValue ?? root
        let limitsArray = rateLimits["limits"]?.arrayValue?.compactMap(\.objectValue) ?? []

        let fiveHour = parseWindow(rateLimits["five_hour"]?.objectValue)
            ?? parseWindow(limitsArray.first { entry in
                let kind = entry["kind"]?.stringValue?.lowercased()
                let group = entry["group"]?.stringValue?.lowercased()
                return kind == "session" || kind == "five_hour" || group == "session"
            })

        let sevenDay = parseWindow(rateLimits["seven_day"]?.objectValue)
            ?? parseWindow(limitsArray.first { entry in
                let kind = entry["kind"]?.stringValue?.lowercased()
                let group = entry["group"]?.stringValue?.lowercased()
                return kind == "weekly_all" || kind == "seven_day" || group == "weekly"
            })

        guard fiveHour != nil || sevenDay != nil else { return nil }
        return RateLimitUsage(
            fiveHourPercent: fiveHour?.percent ?? 0,
            sevenDayPercent: sevenDay?.percent ?? 0,
            fiveHourResetsAt: fiveHour?.resetsAt,
            sevenDayResetsAt: sevenDay?.resetsAt
        )
    }

    private struct ParsedWindow {
        let percent: Double
        let resetsAt: Date?
    }

    private nonisolated static func parseWindow(_ object: [String: JSONValue]?) -> ParsedWindow? {
        guard let object else { return nil }
        guard let percent = firstDouble(
            in: object,
            keys: ["utilization_precise", "utilization", "used_percentage", "percent_precise", "percent"]
        ) else { return nil }
        let resetsAt = parseDate(object["resets_at"] ?? object["resetsAt"])
        return ParsedWindow(percent: percent, resetsAt: resetsAt)
    }

    private nonisolated static func firstDouble(in object: [String: JSONValue], keys: [String]) -> Double? {
        for key in keys {
            guard let value = object[key], !value.isNull else { continue }
            if let number = value.numberValue, number.isFinite {
                return number
            }
            if let text = value.stringValue, let parsed = Double(text), parsed.isFinite {
                return parsed
            }
        }
        return nil
    }

    private nonisolated static func parseDate(_ value: JSONValue?) -> Date? {
        guard let value, !value.isNull else { return nil }
        if let seconds = value.numberValue, seconds.isFinite {
            let epoch = seconds > 1e10 ? seconds / 1000 : seconds
            return Date(timeIntervalSince1970: epoch)
        }
        if let str = value.stringValue, !str.isEmpty {
            return parseISO8601(str)
        }
        return nil
    }

    private nonisolated static func parseISO8601(_ str: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: str) {
            return date
        }
        return ISO8601DateFormatter().date(from: str)
    }

    // MARK: - Binary & Environment Fallback

    private static func sanitizedEnvironment(_ environment: [String: String]) -> [String: String] {
        var env = environment
        // Avoid nested-session guards if RxCode itself was launched inside a Claude Code shell.
        env.removeValue(forKey: "CLAUDECODE")
        return env
    }

    private static func defaultEnvironment() async -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        if let shellPath = await ShellPathResolver.shared.current(), !shellPath.isEmpty {
            env["PATH"] = shellPath
        }
        return env
    }

    private static func discoverClaudeBinary() async -> String? {
        let fm = FileManager.default
        for path in ClaudeCodeServer.candidatePaths {
            let resolved = (path as NSString).resolvingSymlinksInPath
            if fm.fileExists(atPath: resolved) && fm.isExecutableFile(atPath: path) {
                return path
            }
        }
        if let shellPath = await ShellPathResolver.shared.current() {
            for dir in shellPath.split(separator: ":") where !dir.isEmpty {
                let candidate = (String(dir) as NSString).appendingPathComponent("claude")
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }
}
