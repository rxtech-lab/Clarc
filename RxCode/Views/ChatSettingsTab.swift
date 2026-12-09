import RxCodeChatKit
import RxCodeCore
import SwiftUI
import TipKit

// MARK: - Chat Settings Tab

struct ChatSettingsTab: View {
    @Environment(AppState.self) private var appState
    @State private var generalAIModel: GeneralAIModel = .taskAgent
    var scrollRequest: SettingsNavigation.Request?

    var body: some View {
        @Bindable var appState = appState
        SettingsScrollView(request: scrollRequest, firstSection: .defaultModel) {
            VStack(alignment: .leading, spacing: 24) {
                modelSection.id(SettingsSection.defaultModel)
                ClaudeThemeDivider()
                summarizationSection.id(SettingsSection.summarization)
                ClaudeThemeDivider()
                generalAISection.id(SettingsSection.generalAI)
                ClaudeThemeDivider()
                permissionModeSection.id(SettingsSection.permissionMode)
                ClaudeThemeDivider()
                AutoReviewSettingsSection().id(SettingsSection.autoReview)
                ClaudeThemeDivider()
                effortSection.id(SettingsSection.effort)
                ClaudeThemeDivider()
                focusModeSection.id(SettingsSection.focusMode)
                ClaudeThemeDivider()
                autoPreviewSection.id(SettingsSection.autoPreview)
                ClaudeThemeDivider()
                archiveSection.id(SettingsSection.archive)
                ClaudeThemeDivider()
                autoDeleteSection.id(SettingsSection.autoDelete)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }

    }

    // MARK: - Archive Section

    private var archiveSection: some View {
        @Bindable var appState = appState
        return VStack(alignment: .leading, spacing: 12) {
            Text("Archive")
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))

            Text("Inactive chats are moved to the archive automatically. Pinned chats are never auto-archived.")
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(.secondary)

            Toggle(isOn: $appState.autoArchiveEnabled) {
                Text("Auto-archive inactive chats")
            }
            .toggleStyle(.switch)
            .fixedSize()

            HStack(spacing: 10) {
                Text("Archive after")
                    .font(.system(size: ClaudeTheme.size(12)))
                    .foregroundStyle(.secondary)
                Stepper(
                    value: $appState.archiveRetentionDays,
                    in: 1...365
                ) {
                    Text("\(appState.archiveRetentionDays) day\(appState.archiveRetentionDays == 1 ? "" : "s") of inactivity")
                        .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                }
                .fixedSize()
            }
            .disabled(!appState.autoArchiveEnabled)
            .opacity(appState.autoArchiveEnabled ? 1 : 0.5)
        }
    }

    // MARK: - Auto-Delete Section

    private var autoDeleteSection: some View {
        @Bindable var appState = appState
        return VStack(alignment: .leading, spacing: 12) {
            Text("Auto-delete")
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))

            Text("Permanently delete archived chats after the retention window. Pinned chats are never auto-deleted. This cannot be undone.")
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(.secondary)

            Toggle(isOn: $appState.autoDeleteEnabled) {
                Text("Auto-delete archived chats")
            }
            .toggleStyle(.switch)
            .fixedSize()

            HStack(spacing: 10) {
                Text("Delete after")
                    .font(.system(size: ClaudeTheme.size(12)))
                    .foregroundStyle(.secondary)
                Stepper(
                    value: $appState.deleteRetentionDays,
                    in: 1...365
                ) {
                    Text("\(appState.deleteRetentionDays) day\(appState.deleteRetentionDays == 1 ? "" : "s") after archiving")
                        .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                }
                .fixedSize()
            }
            .disabled(!appState.autoDeleteEnabled)
            .opacity(appState.autoDeleteEnabled ? 1 : 0.5)
        }
    }

    // MARK: - Model Section

    private var modelSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Default Model")
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))

            Text("Used for new sessions. You can override the model per session from the toolbar.")
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(.secondary)

            Picker("", selection: defaultModelKey) {
                ForEach(appState.availableAgentModelSections(includeFlowcy: true), id: \.id) { section in
                    Section(section.title) {
                        ForEach(section.models, id: \.key) { model in
                            Text(model.displayName).tag(model.key)
                        }
                    }
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()

            Text(selectedDefaultModel.description)
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(.secondary)
        }
    }

    private var defaultModelKey: Binding<String> {
        Binding(
            get: {
                let selection = appState.defaultModelSelection(for: nil)
                return AgentModel.key(for: selection.model, provider: selection.provider)
            },
            set: { key in
                let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
                guard parts.count == 2, let provider = AgentProvider(rawValue: parts[0]) else { return }
                appState.selectedAgentProvider = provider
                appState.selectedModel = parts[1]
            }
        )
    }

    private var selectedDefaultModel: AgentModel {
        let selection = appState.defaultModelSelection(for: nil)
        return appState.availableAgentModelSections(includeFlowcy: true)
            .flatMap(\.models)
            .first { $0.provider == selection.provider && $0.id == selection.model }
            ?? AgentModel(
                provider: selection.provider,
                id: selection.model,
                displayName: appState.modelDisplayLabel(selection.model, provider: selection.provider),
                description: AppState.modelDescription(selection.model, provider: selection.provider)
            )
    }

    // MARK: - Summarization Section

    private var summarizationSection: some View {
        @Bindable var appState = appState
        return VStack(alignment: .leading, spacing: 12) {
            Text("Summarization Model")
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))

            Text("Used to generate short session titles. The default follows each thread's model.")
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(.secondary)

            Picker("Provider", selection: $appState.summarizationProvider) {
                ForEach(SummarizationProvider.availableCases) { provider in
                    Text(provider.displayName).tag(provider)
                }
            }
            .pickerStyle(.menu)
            .fixedSize()
            .popoverTip(RxCodeTips.SummarizationModelTip(), arrowEdge: .trailing)
            .onChange(of: appState.summarizationProvider) { _, newValue in
                guard newValue == .openAI, appState.openAISummarizationModels.isEmpty else { return }
                Task { await appState.refreshOpenAISummarizationModels() }
            }

            switch appState.summarizationProvider {
            case .selectedClient:
                Text("Uses the model saved on the current thread.")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(.secondary)
            case .openAI:
                openAISummarizationForm
            case .appleFoundationModel:
                appleFoundationModelStatus
            }
        }
    }

    // MARK: - General AI Tasks Section

    private var generalAISection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("General AI Tasks")
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))

            Text("Used to auto-fill task and story forms, create tasks and stories from natural language, generate cron schedules, and write Swift filters and context-menu conditions. ACP clients run in a separate session.")
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            SuggestionAgentMenu(agent: $generalAIModel)
                .accessibilityIdentifier("general-ai-model")

            switch generalAIModel {
            case .taskAgent:
                Text("Uses the default task agent from the Tasks tab (\(appState.taskAgentLabel(appState.defaultTaskAgent()))).")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(.secondary)
            case .appleIntelligence:
                appleFoundationModelStatus
            case .agent:
                EmptyView()
            }
        }
        .onAppear { generalAIModel = appState.generalAIModel() }
    }

    private var appleFoundationModelStatus: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Runs on-device with Apple Intelligence. Private, free, and offline.")
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(.secondary)
            if let reason = FoundationModelSummarizationService.unavailabilityReason {
                Text(reason)
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(ClaudeTheme.statusError)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var openAISummarizationForm: some View {
        @Bindable var appState = appState
        return VStack(alignment: .leading, spacing: 10) {
            settingsTextFieldRow(
                label: "Endpoint",
                text: $appState.openAISummarizationEndpoint,
                prompt: AppState.defaultOpenAISummarizationEndpoint
            )

            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("API Key")
                    .font(.system(size: ClaudeTheme.size(12)))
                    .foregroundStyle(.secondary)
                    .frame(width: 84, alignment: .leading)
                SecureField("sk-...", text: $appState.openAISummarizationAPIKey)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: ClaudeTheme.size(12), design: .monospaced))
            }

            HStack(spacing: 10) {
                Picker("Model", selection: $appState.openAISummarizationModel) {
                    if !appState.openAISummarizationModel.isEmpty,
                       !appState.openAISummarizationModels.contains(appState.openAISummarizationModel)
                    {
                        Text(appState.openAISummarizationModel).tag(appState.openAISummarizationModel)
                    }
                    ForEach(appState.openAISummarizationModels, id: \.self) { model in
                        Text(model).tag(model)
                    }
                    if appState.openAISummarizationModels.isEmpty && appState.openAISummarizationModel.isEmpty {
                        Text("Fetch models first").tag("")
                    }
                }
                .pickerStyle(.menu)
                .frame(width: 260, alignment: .leading)

                Button {
                    Task { await appState.refreshOpenAISummarizationModels() }
                } label: {
                    if appState.isLoadingOpenAISummarizationModels {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Fetch Models", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(appState.isLoadingOpenAISummarizationModels)
            }

            if let error = appState.openAISummarizationModelsError {
                Text(error)
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(ClaudeTheme.statusError)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            guard appState.openAISummarizationModels.isEmpty else { return }
            Task { await appState.refreshOpenAISummarizationModels() }
        }
    }

    private func settingsTextFieldRow(label: String, text: Binding<String>, prompt: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.system(size: ClaudeTheme.size(12)))
                .foregroundStyle(.secondary)
                .frame(width: 84, alignment: .leading)
            TextField(prompt, text: text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: ClaudeTheme.size(12), design: .monospaced))
        }
    }

    // MARK: - Permission Mode Section

    private var permissionModeSection: some View {
        @Bindable var appState = appState
        return VStack(alignment: .leading, spacing: 12) {
            Text("Default Permission Mode")
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))

            Text("Used for new sessions. You can override the permission mode per session from the toolbar.")
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(.secondary)

            Picker("", selection: $appState.permissionMode) {
                ForEach(PermissionMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()

            Text(AppState.permissionModeDescription(appState.permissionMode))
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Effort Section

    private var effortSection: some View {
        @Bindable var appState = appState
        return VStack(alignment: .leading, spacing: 12) {
            Text("Default Effort Level")
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))

            Text("Used for new sessions. You can override the effort level per session from the toolbar.")
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(.secondary)

            Picker("", selection: $appState.selectedEffort) {
                Text("Auto").tag("auto")
                ForEach(appState.availableEfforts, id: \.self) { effort in
                    Text(effortDisplayName(effort)).tag(effort)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()

            Text(AppState.effortDescription(appState.selectedEffort))
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Focus Mode Section

    private var focusModeSection: some View {
        @Bindable var appState = appState
        return VStack(alignment: .leading, spacing: 12) {
            Text("Focus Mode")
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))

            Text("focus.mode.desc")
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(.secondary)

            Toggle(isOn: $appState.focusMode) {
                Text("Enable Focus Mode")
            }
            .toggleStyle(.switch)
            .fixedSize()
        }
    }

    // MARK: - Auto-Preview Attachments Section

    private var autoPreviewSection: some View {
        @Bindable var appState = appState
        return VStack(alignment: .leading, spacing: 12) {
            Text("Auto-preview Attachments")
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))

            Text("auto.preview.desc")
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 6) {
                Toggle("URL links", isOn: $appState.autoPreviewSettings.url)
                Toggle("File paths", isOn: $appState.autoPreviewSettings.filePath)
                Toggle("Images", isOn: $appState.autoPreviewSettings.image)
                Toggle("Long text (200+ characters)", isOn: $appState.autoPreviewSettings.longText)
            }
            .toggleStyle(.checkbox)
        }
    }

    private func effortDisplayName(_ effort: String) -> String {
        switch effort {
        case "low": return "Low"
        case "medium": return "Medium"
        case "high": return "High"
        case "xhigh": return "Extra High"
        case "max": return "Max"
        default: return effort.capitalized
        }
    }
}
