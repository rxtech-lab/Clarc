import Foundation
import RxCodeCore

/// The pet can be one of the user's agents. The agent picks the pet's look in
/// the agent editor; the pet picks the agent in Pet Settings and then takes its
/// name, look, model and personality.
extension PetController {
    /// The agent the pet is in the frontmost workspace. `nil` is the classic pet.
    var agentProfile: AgentProfile? {
        appState.flatMap { agentProfile(in: $0) }
    }

    func agentProfile(in app: AppState) -> AgentProfile? {
        configuration.agentProfileId.flatMap { app.agentProfile(id: $0) }
    }

    /// The model of typed chat, daily reports and local speech: the chosen
    /// agent's model, else the pet's own model. `nil` follows the workspace default.
    func generalAgent(in app: AppState) -> TaskAgentConfig? {
        agentProfile(in: app)?.agent ?? configuration.customAgent
    }

    /// The look the pet shows: the chosen agent's look, else the selected look.
    func look(for agent: AgentProfile?) -> PetLook {
        agent?.petLookId.flatMap { id in looks.looks.first { $0.id == id } } ?? looks.selected
    }

    /// Opening lines of the pet's prompt, naming who the pet is.
    static func personaInstructions(_ agent: AgentProfile?, role: String) -> String {
        guard let agent else { return "You are RxBuddy, RxCode's \(role)." }
        var lines = ["You are \(agent.displayName), the user's personal RxCode agent, acting as RxCode's \(role).",
                     "Tone: \(agent.tone.promptDescription)"]
        let personality = agent.personality.trimmingCharacters(in: .whitespacesAndNewlines)
        if !personality.isEmpty { lines.append("Personality:\n\(personality)") }
        let instructions = agent.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !instructions.isEmpty { lines.append("Standing instructions:\n\(instructions)") }
        return lines.joined(separator: "\n")
    }
}
