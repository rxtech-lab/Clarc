import Foundation
import Testing
@testable import RxCodeCore

@Suite("Agent fallback models")
struct AgentFallbackTests {
    @Test func profileRoundTripAndLegacyEdits() throws {
        let legacy = try JSONDecoder().decode(AgentProfile.self, from: Data(#"{"id":"\#(UUID().uuidString)"}"#.utf8))
        #expect(legacy.fallbackModels == nil)
        var profile = legacy
        let primary = AgentModel(provider: .codex, id: "primary", displayName: "Main")
        let first = AgentModel(provider: .claudeCode, id: "same", displayName: "First")
        let second = AgentModel(provider: .codex, id: "same", displayName: "Second")
        let third = AgentModel(provider: .acp, id: "client::model", displayName: "Third")
        profile.fallbackModels = [first, primary, first, second, third]
        let saved = try JSONDecoder().decode(AgentProfile.self, from: JSONEncoder().encode(profile))
        #expect(saved.orderedFallbacks(after: .codex, model: "primary") == [first, second, third])
        profile.fallbackModels = []
        let cleared = try JSONDecoder().decode(AgentProfile.self, from: JSONEncoder().encode(profile))
        #expect(cleared.fallbackModels == [])
    }

    @Test func availabilityErrorsOnly() {
        for error in ["server_overloaded", "Rate limit reached", "HTTP 429", "HTTP 503", "Model not found", "Too many requests"] {
            #expect(AgentFallback.isUnavailable(error))
        }
        for error in ["Cancelled", "Permission denied", "Authentication failed", "Approval timed out", "Tool failed"] {
            #expect(!AgentFallback.isUnavailable(error))
        }
    }

    @Test func preventReplayingOutputOrTools() {
        #expect(AgentFallback.startedWork(.textDelta("Hello")))
        #expect(AgentFallback.startedWork(.toolCallStarted(id: "tool", name: "edit")))
        #expect(AgentFallback.startedWork(.unknown("partial event")))
        #expect(!AgentFallback.startedWork(.user(UserMessage(toolUseId: nil, content: "Hi", isError: false, isReplay: true))))
        #expect(!AgentFallback.startedWork(.assistant(AssistantMessage(id: "usage", role: "assistant", content: [], usage: nil))))
    }
}
