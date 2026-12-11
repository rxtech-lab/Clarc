import Foundation
import RxCodeCore
import os

extension ACPService {
    enum SteeringMode: Equatable, Sendable {
        case none
        /// Experimental ACP `_session/steering` (codex-acp >= 2.4.0, claude-agent-acp >= 0.65.0).
        case hostOwnedRPC
        /// Official Google Antigravity CLI (`agy acp` >= 1.5.0): steer a running turn by
        /// sending an overlapping `session/prompt` request on the active session.
        case overlappingPrompt
    }

    enum SteeringOutcome: Equatable, Sendable {
        case injected
        case declined
        case unconfirmed
    }

    struct SteeringRequest {
        let id: Int
        let mode: SteeringMode
        let message: ChatMessage?
        let reply: CheckedContinuation<SteeringOutcome, Never>
        let timer: Task<Void, Never>
        var promptCompletion: CheckedContinuation<Void, Never>?
        var updates: [JSONValue] = []
    }

    /// Grace window for overlapping `session/prompt` steering (`agy acp`) to catch
    /// immediate JSON-RPC rejections (such as `-32603` when blocked on a permission
    /// or question prompt) before committing the steered message to the transcript.
    static let overlappingPromptAckWindow: Duration = .milliseconds(200)

    static func steeringMode(for initializeResult: JSONValue, spec: ACPClientSpec) -> SteeringMode {
        if supportsHostOwnedSteering(initializeResult) {
            return .hostOwnedRPC
        }
        if supportsOverlappingPromptSteering(initializeResult, spec: spec) {
            return .overlappingPrompt
        }
        return .none
    }

    static func supportsHostOwnedSteering(_ initializeResult: JSONValue) -> Bool {
        guard initializeResult["protocolVersion"]?.intValue == 1,
              initializeResult["_meta"]?["steering"]?["supported"] == .bool(true),
              let name = initializeResult["agentInfo"]?["name"]?.stringValue,
              let version = initializeResult["agentInfo"]?["version"]?.stringValue,
              ACPPackageVersion.isValid(version),
              let release = version.split(separator: "+").first, !release.contains("-")
        else { return false }

        // The capability alone also describes older adapters that may start a
        // detached turn. Require the releases that support a host-owned fallback
        // and keep an injected steer within the prompt lifecycle.
        switch name {
        case "@agentclientprotocol/codex-acp":
            return release.hasPrefix("2.") && release.compare("2.4.0", options: .numeric) != .orderedAscending
        case "@agentclientprotocol/claude-agent-acp":
            return release.hasPrefix("0.") && release.compare("0.65.0", options: .numeric) != .orderedAscending
        default:
            return false
        }
    }

    static func supportsOverlappingPromptSteering(_ initializeResult: JSONValue, spec: ACPClientSpec) -> Bool {
        guard initializeResult["protocolVersion"]?.intValue == 1,
              Self.isAntigravityClient(spec),
              let version = initializeResult["agentInfo"]?["version"]?.stringValue,
              ACPPackageVersion.isValid(version),
              let release = version.split(separator: "+").first.map(String.init)
        else { return false }
        let core = release.split(separator: "-").first.map(String.init) ?? release
        return core.compare("1.5.0", options: .numeric) != .orderedAscending
    }

    func canSteerOverlappingPrompt(entry: SessionEntry) -> Bool {
        entry.steeringMode == .overlappingPrompt
            && entry.acceptingUpdates
            && !entry.cancellationRequested
            && entry.permissionRequests.isEmpty
    }

    func publishSteeringAvailability(key: String) {
        guard let entry = sessions[key] else { return }
        let available: Bool
        switch entry.steeringMode {
        case .none:
            available = false
        case .hostOwnedRPC:
            available = entry.acceptingUpdates && !entry.cancellationRequested
        case .overlappingPrompt:
            available = canSteerOverlappingPrompt(entry: entry)
        }
        entry.continuation?.yield(.acpSteeringAvailable(available))
    }

    func steer(streamId: UUID, prompt: String, message: ChatMessage?) async -> SteeringOutcome {
        guard let key = streamToKey[streamId], let entry = sessions[key],
              entry.currentStreamId == streamId, let sessionId = entry.agentSessionId,
              entry.acceptingUpdates, entry.steeringMode != .none, !entry.cancellationRequested,
              entry.steering == nil, !Task.isCancelled else { return .declined }

        switch entry.steeringMode {
        case .none:
            return .declined

        case .hostOwnedRPC:
            let id = nextRequestId(key: key)
            return await withCheckedContinuation { reply in
                let timer = Task {
                    try? await Task.sleep(for: .seconds(5))
                    guard !Task.isCancelled, sessions[key]?.generation == entry.generation,
                          sessions[key]?.steering?.id == id else { return }
                    finishSteering(key: key, outcome: .unconfirmed)
                }
                mutateSession(key) {
                    $0.steering = SteeringRequest(id: id, mode: .hostOwnedRPC, message: message, reply: reply, timer: timer)
                }
                do {
                    try writeFrame(key: key, frame: .object([
                        "jsonrpc": .string("2.0"),
                        "id": .number(Double(id)),
                        "method": .string("_session/steering"),
                        "params": .object([
                            "sessionId": .string(sessionId),
                            "prompt": Self.textPrompt(prompt),
                            "_meta": .object(["steering": .object(["idleBehavior": .string("promptRequired")])])
                        ])
                    ]))
                } catch {
                    // A failed write can leave delivery ambiguous. Avoid replaying
                    // a prompt that the agent may already have accepted.
                    finishSteering(key: key, outcome: .unconfirmed)
                }
            }

        case .overlappingPrompt:
            // `agy acp` rejects overlapping `session/prompt` with -32603 while
            // waiting on a permission or question response. Decline cleanly so
            // the message remains queued until the user answers.
            guard entry.permissionRequests.isEmpty else { return .declined }
            let id = nextRequestId(key: key)
            return await withCheckedContinuation { reply in
                let timer = Task {
                    try? await Task.sleep(for: Self.overlappingPromptAckWindow)
                    guard !Task.isCancelled, sessions[key]?.generation == entry.generation,
                          sessions[key]?.steering?.id == id else { return }
                    finishSteering(key: key, outcome: .injected)
                }
                mutateSession(key) {
                    $0.activePromptRequestIds.insert(id)
                    $0.steering = SteeringRequest(id: id, mode: .overlappingPrompt, message: message, reply: reply, timer: timer)
                }
                do {
                    try writeFrame(key: key, frame: .object([
                        "jsonrpc": .string("2.0"),
                        "id": .number(Double(id)),
                        "method": .string("session/prompt"),
                        "params": .object([
                            "sessionId": .string(sessionId),
                            "prompt": Self.textPrompt(prompt)
                        ])
                    ]))
                } catch {
                    mutateSession(key) { $0.activePromptRequestIds.remove(id) }
                    finishSteering(key: key, outcome: .unconfirmed)
                    completeTurnIfIdle(key: key)
                }
            }
        }
    }

    func resolveSteering(key: String, body: [String: JSONValue]) {
        let outcome: SteeringOutcome
        switch (body["result"]?["outcome"]?.stringValue, body["error"]?["code"]?.intValue) {
        case ("injected", _):
            outcome = .injected
        case ("promptRequired", _), (_, -32600), (_, -32601), (_, -32602):
            outcome = .declined
        default:
            outcome = .unconfirmed
        }
        finishSteering(key: key, outcome: outcome)
        if body["error"]?["code"]?.intValue == -32601 {
            mutateSession(key) { $0.steeringMode = .none }
            sessions[key]?.continuation?.yield(.acpSteeringAvailable(false))
        }
    }

    func resolvePromptResponse(key: String, id: Int, body: [String: JSONValue]) {
        let errorInfo: (code: Int, error: ACPError)? = body["error"]?.objectValue.map { err in
            let summary = err["message"]?.stringValue ?? "ACP error"
            let detail = err["data"]?.objectValue?["message"]?.stringValue
            let msg = detail.map { $0 == summary ? summary : "\(summary): \($0)" } ?? summary
            let code = err["code"]?.intValue ?? -1
            logger.error("[ACP] ← prompt error id=\(id) code=\(code) msg=\(msg, privacy: .public)")
            return (code, ACPError.agentError(code: code, message: msg))
        }
        let result: JSONValue? = errorInfo == nil ? (body["result"] ?? .null) : nil
        if let result {
            logger.info("[ACP] ← prompt ok id=\(id) result=\(result.shortDescription, privacy: .public)")
        }

        let isPendingOverlappingSteer = sessions[key]?.steering?.mode == .overlappingPrompt
            && sessions[key]?.steering?.id == id

        var remaining = 0
        mutateSession(key) { entry in
            entry.activePromptRequestIds.remove(id)
            remaining = entry.activePromptRequestIds.count
            if isPendingOverlappingSteer {
                if let result {
                    entry.latestPromptResult = result
                    entry.latestPromptError = nil
                }
            } else if let errorInfo {
                // Only record a prompt error when no newer overlapping prompt is
                // still running to supersede this request.
                if remaining == 0 {
                    entry.latestPromptError = errorInfo.error
                }
            } else if let result {
                entry.latestPromptResult = result
                entry.latestPromptError = nil
            }
        }

        if isPendingOverlappingSteer {
            if let errorInfo {
                finishSteering(key: key, outcome: .declined)
                if errorInfo.code == -32601 {
                    mutateSession(key) { $0.steeringMode = .none }
                    sessions[key]?.continuation?.yield(.acpSteeringAvailable(false))
                }
            } else {
                finishSteering(key: key, outcome: .injected)
            }
        }

        completeTurnIfIdle(key: key)
    }

    func completeTurnIfIdle(key: String) {
        guard sessions[key]?.activePromptRequestIds.isEmpty == true else { return }
        var completion: CheckedContinuation<JSONValue, Error>?
        var result: JSONValue = .null
        var error: Error?
        mutateSession(key) { entry in
            entry.acceptingUpdates = false
            completion = entry.promptCompletion
            entry.promptCompletion = nil
            result = entry.latestPromptResult ?? .null
            error = entry.latestPromptError
        }
        if let error {
            completion?.resume(throwing: error)
        } else {
            completion?.resume(returning: result)
        }
    }

    func finishSteering(key: String, outcome: SteeringOutcome) {
        guard let request = sessions[key]?.steering else { return }
        mutateSession(key) { $0.steering = nil }
        request.timer.cancel()
        if outcome != .declined, let message = request.message {
            sessions[key]?.continuation?.yield(.acpSteeredMessage(message, confirmed: outcome == .injected))
        }
        for update in request.updates { handleSessionUpdate(key: key, params: update) }
        request.reply.resume(returning: outcome)
        request.promptCompletion?.resume()
    }

    func waitForSteeringResponse(key: String) async {
        guard sessions[key]?.steering != nil else { return }
        await withCheckedContinuation { completion in
            mutateSession(key) { $0.steering?.promptCompletion = completion }
        }
    }

    static func textPrompt(_ prompt: String) -> JSONValue {
        .array([.object(["type": .string("text"), "text": .string(prompt)])])
    }
}
