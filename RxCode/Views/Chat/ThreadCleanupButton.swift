import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct ThreadCleanupButton: View {
    let threadID: String
    @Environment(AppState.self) private var appState
    @Environment(ChatBridge.self) private var chatBridge
    @Environment(WindowState.self) private var windowState
    @State private var items: [ThreadTemporaryFiles.Item] = []
    @State private var reviewing = false

    var body: some View {
        Group {
            if !items.isEmpty || reviewing {
                Button { reviewing = true } label: {
                    Label("Clean Up…", systemImage: "trash")
                        .font(.system(size: ClaudeTheme.messageSize(11), weight: .medium))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .padding(.horizontal, 9)
                        .frame(height: 26)
                        .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(ClaudeTheme.border, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .help("Review temporary files for this thread")
                .accessibilityIdentifier("thread-cleanup")
                .sheet(isPresented: $reviewing, onDismiss: { Task { await refresh() } }) {
                    ThreadCleanupSheet(items: items) { selection in
                        guard windowState.currentSessionId == threadID,
                              let scope = appState.cleanupScope(for: threadID) else { return [] }
                        return await scope.trash(selection)
                    }
                }
            } else {
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .task(id: chatBridge.messages.last?.id) { await refresh() }
    }

    private func refresh() async {
        let found = await appState.cleanupScope(for: threadID)?.items() ?? []
        guard !Task.isCancelled else { return }
        items = found
    }
}
