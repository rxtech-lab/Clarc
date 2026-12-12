import Foundation
import Testing
@testable import RxCodeCore

struct AvatarPoseDecisionTests {
    @Test func restrictsPromptAndResponseToAvailableMotions() async {
        let poses = AvatarPoseDecision.available(extras: ["custom-review"])
        let message = "private prefix" + String(repeating: "x", count: 2000) + "Please review"
        let choice = await AvatarPoseDecision.choose(text: message, poses: poses, fallback: "thinking") { prompt in
            #expect(prompt.contains(poses.joined(separator: ", ")))
            #expect(prompt.hasSuffix("Please review"))
            #expect(!prompt.contains("private prefix"))
            return " CUSTOM-REVIEW\n"
        }
        #expect(choice == "custom-review")
        #expect(AvatarPoseDecision.available(extras: ["custom-review", "bad"]) == AvatarPoseDecision.rows)
        for invalid in [nil, "unknown", "custom-missing", "wave, happy"] {
            let result = await AvatarPoseDecision.choose(text: message, poses: poses, fallback: "thinking") { _ in invalid }
            #expect(result == "thinking")
        }
    }

    @Test @MainActor func pairedReactionSupersedesLocalAndExpires() async throws {
        let state = PetReactions()
        state.respond(to: "example", key: "one", poses: ["thinking"], fallback: "thinking")
        state.play(.init(pose: "wave", expiresAt: .now.addingTimeInterval(0.1)), key: "one")
        state.play(.init(pose: "happy", expiresAt: .distantPast), key: "one")
        #expect(state["one"]?.pose == "wave")
        #expect(state["two"] == nil)
        try await Task.sleep(for: .milliseconds(180))
        #expect(state["one"] == nil)
    }
}
