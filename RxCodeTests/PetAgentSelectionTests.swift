import Foundation
import Testing
@testable import RxCode
import RxCodeCore

struct PetAgentSelectionTests {
    @Test("A pet bound to an agent takes the agent's look, model and persona")
    @MainActor
    func petUsesChosenAgent() throws {
        let suite = "PetAgentSelectionTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let controller = PetController(defaults: defaults)
        let look = try #require(PetLook.builtins.last)
        let agent = AgentProfile(name: "Juniper", petLookId: look.id, tone: .concise,
                                 personality: "Dry humor.", instructions: "Guard the release branch.",
                                 agent: TaskAgentConfig(provider: .codex, model: "gpt-5.5"))
        app.agentProfiles = [agent]
        controller.configuration.customAgent = TaskAgentConfig(provider: .claudeCode, model: "claude-opus-5-5")

        #expect(controller.agentProfile(in: app) == nil)
        #expect(controller.generalAgent(in: app) == controller.configuration.customAgent)
        #expect(controller.look(for: nil).id == controller.looks.selected.id)

        controller.configuration.agentProfileId = agent.id
        #expect(PetConfiguration.load(from: defaults).agentProfileId == agent.id)
        #expect(controller.agentProfile(in: app) == agent)
        #expect(controller.generalAgent(in: app) == agent.agent)
        #expect(controller.look(for: agent).id == look.id)

        let prompt = PetController.buildVoiceSystemInstructions(
            appState: app, targetProject: nil, configuration: controller.configuration, persona: agent
        )
        #expect(prompt.contains("You are Juniper"))
        #expect(prompt.contains("Dry humor."))
        #expect(prompt.contains("Guard the release branch."))
        #expect(!prompt.contains("You are RxBuddy"))
        #expect(PetController.buildVoiceSystemInstructions(appState: app, targetProject: nil).contains("You are RxBuddy"))

        // A deleted agent leaves the classic pet.
        app.agentProfiles = []
        #expect(controller.agentProfile(in: app) == nil)
        #expect(controller.generalAgent(in: app) == controller.configuration.customAgent)
    }
}
