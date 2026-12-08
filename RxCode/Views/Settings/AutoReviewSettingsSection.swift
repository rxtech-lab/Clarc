import RxCodeCore
import SwiftUI

/// Picks the reviewer that judges ACP actions in Auto mode.
struct AutoReviewSettingsSection: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openWindow) private var openWindow
    @State private var settings = PermissionReviewSettings.load()

    private var store: LocalModelStore { appState.localModels }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Auto Review")
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))

            Text("Choose how RxCode reviews ACP actions in Auto mode. Thread Model reviews actions in RxCode. Apple Intelligence and decision models are used when the client has no native Auto mode.")
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Picker("", selection: $settings.reviewer) {
                Text("Thread Model").tag(PermissionReviewerChoice.threadModel)
                Text("Apple Intelligence").tag(PermissionReviewerChoice.appleIntelligence)
                ForEach(decisionChoices, id: \.id) { choice in
                    Text(choice.title).tag(PermissionReviewerChoice.decisionModel(id: choice.id))
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()

            statusRow

            Button("Manage the Auto Review Model…") {
                openWindow(id: LocalAgentWindows.runtimesID)
            }
            .controlSize(.small)
        }
        // The Runtimes window can switch the reviewer when it installs the model.
        .onAppear { settings = PermissionReviewSettings.load() }
        .onChange(of: settings) { _, new in new.save() }
    }

    /// Installed decision models, plus the selected one if it was removed.
    private var decisionChoices: [(id: String, title: String)] {
        var choices = store.decisionModels.map { (id: $0.id, title: $0.displayName) }
        if case .decisionModel(let id) = settings.reviewer, !choices.contains(where: { $0.id == id }) {
            choices.append((id: id, title: String(localized: "\(Self.shortName(id)) (not installed)")))
        }
        return choices
    }

    @ViewBuilder
    private var statusRow: some View {
        switch settings.reviewer {
        case .threadModel:
            ready(String(localized: "Uses the thread’s ACP client and model in a separate session. The client receives the action details."))
        case .appleIntelligence:
            if let reason = FoundationModelSummarizationService.unavailabilityReason {
                warning(String(localized: "\(reason) Until then, Auto mode asks you about every action."))
            } else {
                ready(String(localized: "Runs on this Mac with Apple Intelligence."))
            }
        case .decisionModel(let id):
            if store.installed.contains(where: { $0.id == id }) {
                ready(String(localized: "Runs on this Mac. Actions run when the model is at least \(Int(settings.lowRiskThreshold * 100))% confident they are routine."))
            } else {
                warning(String(localized: "This model isn't installed. Until it is, Auto mode asks you about every action."))
            }
        }
    }

    private func ready(_ text: String) -> some View {
        Label(text, systemImage: "checkmark.circle.fill")
            .font(.system(size: ClaudeTheme.size(11)))
            .foregroundStyle(ClaudeTheme.statusSuccess)
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: ClaudeTheme.size(11)))
            .foregroundStyle(ClaudeTheme.statusWarning)
    }

    /// `owner/Repo-GGUF/File.gguf` → `File.gguf`.
    static func shortName(_ id: String) -> String {
        id.split(separator: "/").last.map(String.init) ?? id
    }
}
