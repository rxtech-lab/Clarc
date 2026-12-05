import SwiftUI
import RxCodeCore

/// Names the subagent behind a prompt shown in its main agent's conversation.
/// Shows nothing when the prompt belongs to the chat being viewed.
struct SubagentPromptSourceLabel: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    /// The thread that raised the prompt.
    let sessionKey: String?

    private var title: String? {
        guard let sessionKey else { return nil }
        let current = windowState.currentSessionId.map(appState.resolveCurrentSessionId)
        guard appState.resolveCurrentSessionId(sessionKey) != current else { return nil }
        return appState.helperPromptSourceTitle(forSession: sessionKey)
    }

    var body: some View {
        if let title {
            Label {
                Text("From subagent “\(title)”")
                    .font(.subheadline)
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .lineLimit(1)
            } icon: {
                Image(systemName: "person.2.fill")
                    .foregroundStyle(ClaudeTheme.accent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("subagent-prompt-source")
        }
    }
}
