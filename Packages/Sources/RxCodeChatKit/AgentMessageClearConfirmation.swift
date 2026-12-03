import LocalAuthentication
import SwiftUI

public extension View {
    func confirmClearingAgentMessages(
        isPresented: Binding<Bool>, agentName: String,
        clear: @escaping @MainActor () async throws -> Void
    ) -> some View {
        modifier(AgentMessageClearConfirmation(isPresented: isPresented, agentName: agentName, clear: clear))
    }
}

private struct AgentMessageClearConfirmation: ViewModifier {
    @Binding var isPresented: Bool
    let agentName: String
    let clear: @MainActor () async throws -> Void
    @State private var clearing = false
    @State private var errorMessage: String?

    func body(content: Content) -> some View {
        content
            .disabled(clearing)
            .confirmationDialog("Clear all messages with \(agentName)?", isPresented: $isPresented, titleVisibility: .visible) {
                Button("Clear All Messages", role: .destructive) { clearing = true }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This permanently deletes your conversations with this agent and its messages to your phone.")
            }
            .overlay {
                if clearing { ProgressView("Clearing messages…").padding().background(.regularMaterial, in: .rect(cornerRadius: 12)) }
            }
            .alert("Couldn’t Clear Messages", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("OK") {}
            } message: { Text(errorMessage ?? "") }
            .task(id: clearing) {
                guard clearing else { return }
                defer { clearing = false }
                let context = LAContext()
                context.localizedFallbackTitle = ""
                defer { context.invalidate() }
                do {
                    let allowed = try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                        localizedReason: String(localized: "Clear all messages with \(agentName)."))
                    try Task.checkCancellation()
                    guard allowed else { return }
                    try await clear()
                    #if os(iOS)
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    #endif
                } catch let error as LAError where [.userCancel, .systemCancel, .appCancel].contains(error.code) {
                    return
                } catch is CancellationError {
                    return
                } catch {
                    errorMessage = error.localizedDescription
                    #if os(iOS)
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                    #endif
                }
            }
    }
}
