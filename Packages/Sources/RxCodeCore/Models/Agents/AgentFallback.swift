import Foundation

/// Only availability failures before generation can safely move to another model.
public enum AgentFallback {
    public static func isUnavailable(_ message: String) -> Bool {
        let text = message.lowercased()
        guard !["cancel", "interrupt", "permission denied", "unauthorized", "forbidden",
                "approval", "authentication", "invalid api key", "context length"].contains(where: text.contains)
        else { return false }
        return ["server_overloaded", "serveroverloaded", "overloaded", "over capacity", "high demand",
                "too many requests", "rate limit", "rate_limit", "ratelimit", "usage limit", "usagelimit",
                "quota exceeded", "temporarily unavailable", "service unavailable", "server unavailable",
                "model unavailable", "model not found", "model_not_found", "modelnotfound", "model is unavailable",
                "no local model is installed", "binary not found", "could not find the codex cli binary", "no acp client configured",
                "connection refused", "failed to connect", "timed out", "http 429", "http 503", "http 529"]
            .contains(where: text.contains)
    }

    public static func startedWork(_ event: StreamEvent) -> Bool {
        switch event {
        case .assistant(let message): !message.content.isEmpty
        case .system(let event): event.taskId != nil
        case .user(let message): message.toolUseId != nil
        case .result, .rateLimitEvent, .acpModelsDiscovered, .acpThinkingLevelsDiscovered,
             .acpSteeringAvailable, .acpModeStateChanged: false
        case .textDelta, .thinkingDelta, .toolCallStarted, .toolCallInput, .computerUseWindows,
             .todoSnapshot, .acpSteeredMessage, .acpRestoreFailed, .unknown: true
        }
    }
}
