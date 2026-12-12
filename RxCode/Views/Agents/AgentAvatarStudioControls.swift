import RxAuthSwift
import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct LocalAvatarModels: View {
    @Environment(AppState.self) private var appState
    @Bindable var session: PetLookCreationSession
    @State private var models: [FlowcyMediaModel] = []

    var body: some View {
        MediaModelMenu(kind: .image, selection: $session.imageSelection, appState: appState, cloudModels: models)
            .task {
                guard appState.rxAuth.isAuthenticated else { return }
                do { models = try await FlowcyMediaClient(auth: appState.rxAuth).allModels() }
                catch { if !Task.isCancelled, session.error == nil { session.error = error.localizedDescription } }
            }
    }
}

/// Error callout for the studio side panel. Server error codes such as
/// `GOOGLE_AI_NOT_CONFIGURED` are shown as a readable sentence with the code underneath.
struct StudioErrorRow: View {
    let message: String

    static func isCode(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isUppercase || $0.isNumber || $0 == "_" }
    }

    static func friendly(_ text: String) -> String {
        guard isCode(text) else { return text }
        if text.hasSuffix("_NOT_CONFIGURED") {
            return "Avatar generation isn't configured on the server yet."
        }
        let words = text.split(separator: "_").map { $0.count <= 2 ? String($0) : $0.lowercased() }
        let sentence = words.joined(separator: " ")
        return sentence.prefix(1).uppercased() + sentence.dropFirst() + "."
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text(Self.friendly(message))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                if Self.isCode(message) {
                    Text(message)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}
