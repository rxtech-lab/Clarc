import SwiftUI
import RxCodeCore

/// Docked under the composer card: where the next turn runs (project, branch,
/// worktree) on the leading edge and how it runs (permission mode) on the
/// trailing edge.
struct ComposerContextFooter: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState

    var body: some View {
        HStack(spacing: 4) {
            if let project = windowState.selectedProject, !project.isGlobalChat {
                Label {
                    Text(verbatim: project.name)
                        .lineLimit(1)
                } icon: {
                    Image(systemName: "folder")
                }
                .labelStyle(.titleAndIcon)
                .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                .foregroundStyle(ClaudeTheme.textTertiary)
                .padding(.leading, 4)
                .help(project.path)
                .accessibilityLabel("Project")
                .accessibilityValue(project.name)

                Image(systemName: "chevron.compact.right")
                    .font(.system(size: ClaudeTheme.size(10), weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textTertiary.opacity(0.7))
                    .accessibilityHidden(true)

                BranchPickerChip(style: .inline)

                if isWorktree(project) {
                    Text("Worktree")
                        .font(.system(size: ClaudeTheme.size(10), weight: .semibold))
                        .foregroundStyle(ClaudeTheme.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ClaudeTheme.accentSubtle, in: Capsule())
                        .help(appState.sourceControlPath(in: windowState) ?? "")
                        .accessibilityIdentifier("composer-worktree-badge")
                }
            }

            Spacer(minLength: 8)

            ChatPermissionMenu()
        }
        .frame(maxWidth: .infinity)
    }

    private func isWorktree(_ project: Project) -> Bool {
        guard let path = appState.sourceControlPath(in: windowState) else { return false }
        return path != project.path
    }
}
