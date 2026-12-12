import AgentChatUI
import AppKit
import RxCodeChatKit
import RxCodeCore
import SwiftUI
import TipKit
import UniformTypeIdentifiers

// MARK: - Shared Chat UI Components

func effortDisplayName(_ effort: String) -> String {
    switch effort {
    case "low": return String(localized: "Low")
    case "medium": return String(localized: "Medium")
    case "high": return String(localized: "High")
    case "xhigh": return String(localized: "XHigh")
    case "max": return String(localized: "Max")
    default: return effort.capitalized
    }
}

struct ChatModelControls: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState

    private var modelSelection: (provider: AgentProvider, model: String) {
        appState.effectiveModelSelection(in: windowState)
    }

    private var reasoningLevels: [ReasoningLevel] {
        appState.reasoningLevels(for: modelSelection.provider, model: modelSelection.model)
    }

    private var effortSelection: Binding<String?> {
        Binding(
            get: { appState.effectiveSessionEffort(in: windowState) },
            set: { appState.setSessionEffort($0, in: windowState) }
        )
    }

    private var effortLabel: String {
        guard let effort = effortSelection.wrappedValue else { return String(localized: "Thinking") }
        return reasoningLevels.first { $0.id == effort }?.displayName ?? effortDisplayName(effort)
    }

    var body: some View {
        let (provider, model) = modelSelection
        let acpClientReady = provider != .acp
            || appState.acpSelectionParts(for: model).map { parts in
                appState.acpClients.contains { $0.id == parts.clientId && $0.enabled }
            } ?? false
        HStack(spacing: 6) {
            modelMenu(provider: provider, model: model)
            if !reasoningLevels.isEmpty {
                effortMenu(provider: provider, model: model)
                    .layoutPriority(1)
            }
        }
        .task(id: "\(AgentModel.key(for: model, provider: provider))|\(acpClientReady)") {
            await appState.loadReasoningLevels(for: provider, model: model,
                                               cwd: windowState.selectedProject?.path ?? NSHomeDirectory())
            guard !Task.isCancelled else { return }
            appState.reconcileSessionEffort(in: windowState, provider: provider)
        }
    }

    private func modelMenu(provider: AgentProvider, model: String) -> some View {
        let modelTitle = appState.modelDisplayLabel(model, provider: provider)
        let fullTitle = provider == .codex ? "Codex · \(modelTitle)" : modelTitle
        return Menu {
            let sections = appState.availableAgentModelSections(in: windowState).map {
                AgentModelSection(id: $0.id, title: $0.title, provider: $0.provider, iconURL: $0.iconURL, models: $0.models)
            }
            AgentModelMenuRows(sections: sections, selectedKey: AgentModel.key(for: model, provider: provider)) { selected in
                appState.setSessionModel(selected.id, provider: selected.provider, in: windowState)
            }
        } label: {
            ViewThatFits(in: .horizontal) {
                Text(verbatim: fullTitle).fixedSize()
                Text(verbatim: modelTitle)
            }
            .lineLimit(1)
            .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
            .foregroundStyle(ClaudeTheme.accent)
        }
        .menuStyle(.borderlessButton)
        .frame(minWidth: 54)
        .padding(.horizontal, 8)
        .frame(minHeight: 26)
        .background(ClaudeTheme.accent.opacity(0.1), in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall))
        .pointerCursorOnHover()
        .help("Model: \(provider.displayNameText) · \(modelTitle)")
        .accessibilityLabel("Model")
        .accessibilityValue("\(provider.displayNameText) · \(modelTitle)")
        .accessibilityIdentifier("provider-model-menu")
        .popoverTip(RxCodeTips.AgentSelectionTip(), arrowEdge: .top)
    }

    private func effortMenu(provider: AgentProvider, model: String) -> some View {
        let items = reasoningLevels.map {
            AgentPickerItem(id: $0.id, title: $0.displayName, subtitle: $0.levelDescription)
        }
        return Menu {
            Section("Thinking Level") {
                AgentPickerRows(items: items, selection: effortSelection,
                                defaultTitle: appState.defaultEffortTitle(for: provider, model: model))
            }
        } label: {
            ComposerControlLabel(title: effortLabel, icon: "brain", isAccent: false)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Thinking level: \(effortLabel)")
        .accessibilityLabel("Thinking level")
        .accessibilityValue(effortLabel)
        .accessibilityIdentifier("effort-menu")
    }
}

struct ChatPermissionMenu: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState

    private var sessionKey: String {
        windowState.currentSessionId.map(appState.resolveCurrentSessionId) ?? windowState.newSessionKey
    }

    private var sessionState: SessionStreamState? {
        appState.sessionStates[sessionKey]
    }

    private var selectedMode: PermissionMode {
        sessionState?.permissionMode ?? windowState.sessionPermissionMode ?? appState.permissionMode
    }

    private var activeProvider: AgentProvider {
        sessionState?.agentProvider ?? appState.effectiveModelSelection(in: windowState).provider
    }

    private var activeACPSpec: ACPClientSpec? {
        guard activeProvider == .acp else { return nil }
        let model = sessionState?.model ?? appState.effectiveModelSelection(in: windowState).model
        let clientId = appState.acpSelectionParts(for: model)?.clientId
            ?? sessionState?.acpClientId
            ?? appState.selectedACPClientId
        return appState.acpClients.first { $0.id == clientId }
    }

    private var isAntigravity: Bool {
        if sessionState?.acpIsAntigravity == true { return true }
        return activeACPSpec.map { AppState.isAntigravityClient($0) } ?? false
    }

    private var hasNativeAuto: Bool {
        guard activeProvider == .acp else { return true }
        if sessionState?.acpAvailablePermissionModes != nil {
            return sessionState?.acpHasNativeAutoMode == true
        }
        if isAntigravity {
            return PermissionReviewSettings.load().reviewer != .threadModel
        }
        return false
    }

    private var availableModes: [PermissionMode] {
        guard activeProvider == .acp else {
            return PermissionMode.allCases.filter { $0 != .plan }
        }
        if let liveModes = sessionState?.acpAvailablePermissionModes, !liveModes.isEmpty {
            return liveModes.filter { $0 != .plan }
        }
        if isAntigravity {
            return [.default, .acceptEdits, .auto]
        }
        return PermissionMode.allCases.filter { $0 != .plan }
    }

    private var activeDisplayedMode: PermissionMode {
        if activeProvider == .acp, let confirmed = sessionState?.acpConfirmedPermissionMode {
            return confirmed
        }
        if availableModes.contains(selectedMode) {
            return selectedMode
        }
        return availableModes.first ?? .default
    }

    private var isSwitchingMode: Bool {
        guard activeProvider == .acp,
              sessionState?.isStreaming == true,
              let confirmed = sessionState?.acpConfirmedPermissionMode else { return false }
        return confirmed != selectedMode
    }

    private func label(for option: PermissionMode) -> String {
        if option == .auto, activeProvider == .acp {
            if isAntigravity && hasNativeAuto {
                return String(localized: "Antigravity Auto")
            }
            if !hasNativeAuto {
                return String(localized: "RxCode Auto Review")
            }
        }
        return option.displayNameText
    }

    private var buttonTitle: String {
        if isSwitchingMode {
            return String(localized: "Switching…")
        }
        return label(for: activeDisplayedMode)
    }

    private var helpText: String {
        if let error = sessionState?.acpModeSwitchError {
            return "Permission mode: \(label(for: activeDisplayedMode)) — \(error)"
        }
        if isSwitchingMode {
            return "Switching permission mode to \(label(for: selectedMode)) (currently \(label(for: activeDisplayedMode)))"
        }
        return "Permission mode: \(label(for: activeDisplayedMode))"
    }

    var body: some View {
        Menu {
            Section("Permission Mode") {
                ForEach(availableModes, id: \.self) { option in
                    Button {
                        appState.setSessionPermissionMode(option, in: windowState)
                    } label: {
                        Text(label(for: option))
                        if activeDisplayedMode == option { Image(systemName: "checkmark") }
                    }
                }
            }
        } label: {
            ComposerControlLabel(
                title: buttonTitle,
                icon: sessionState?.acpModeSwitchError != nil ? "exclamationmark.triangle.fill" : nil,
                isAccent: sessionState?.acpModeSwitchError != nil
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .layoutPriority(1)
        .help(helpText)
        .accessibilityLabel("Permission mode")
        .accessibilityValue(buttonTitle)
        .accessibilityIdentifier("permission-mode-menu")
    }
}

struct AgentModelMenuRows: View {
    @Environment(AppState.self) private var appState
    let sections: [AgentModelSection]
    let selectedKey: String?
    var showsSectionLabels = false
    let onSelect: (AgentModel) -> Void

    var body: some View {
        ForEach(sections) { section in
            Section {
                if showsSectionLabels {
                    Text(section.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.top, 4)
                }
                ForEach(section.models, id: \.key) { model in
                    Button {
                        onSelect(model)
                    } label: {
                        let title = selectedKey == model.key ? "\(model.displayName) ✓" : model.displayName
                        if let iconURL = section.iconURL {
                            Label {
                                Text(title)
                            } icon: {
                                ACPIconView(url: iconURL, size: 14)
                            }
                        } else {
                            Text(title)
                        }
                    }
                }
                if section.provider == .flowcy, appState.isSignedIn {
                    Button("Reload Flowcy Models") { Task { await appState.refreshFlowcyModels() } }
                        .disabled(appState.flowcyModelRequestID != nil)
                        .help(appState.flowcyModelError ?? "Refresh the model list from Flowcy.")
                }
            } header: {
                if !showsSectionLabels { Text(section.title) }
            }
        }
    }
}

struct ComposerControlLabel: View {
    let title: String
    var icon: String? = nil
    let isAccent: Bool
    var isActive: Bool = false

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: ClaudeTheme.size(12), weight: .medium))
            }
            Text(LocalizedStringKey(title))
                .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle((isAccent || isActive) ? ClaudeTheme.accent : ClaudeTheme.textSecondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(
            isActive
                ? ClaudeTheme.accent.opacity(isHovered ? 0.18 : 0.12)
                : (isHovered ? ClaudeTheme.surfaceSecondary.opacity(0.85) : Color.clear),
            in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall)
        )
        .overlay(
            RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall)
                .strokeBorder(
                    isActive ? ClaudeTheme.accent.opacity(0.45) : Color.clear,
                    lineWidth: isActive ? 1 : 0
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall))
        .onHover { isHovered = $0 }
        .pointerCursorOnHover()
        .animation(.easeInOut(duration: 0.12), value: isHovered)
        .animation(.easeInOut(duration: 0.15), value: isActive)
    }
}

struct ChatDetailModifiers: ViewModifier {
    @Environment(AppState.self) var appState
    @Environment(WindowState.self) var windowState
    @Environment(ChatBridge.self) var chatBridge
    @Environment(WorkspaceDesignSession.self) private var design: WorkspaceDesignSession?
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var chatViewID = UUID()

    var presentedRequest: PermissionRequest? {
        guard let id = windowState.presentedPermissionId else { return nil }
        return windowState.pendingPermissions.first {
            $0.id == id && $0.isShown(inSession: windowState.currentSessionId)
        }
    }

    var presentedPermissionModalRequest: PermissionRequest? {
        guard let request = presentedRequest, request.toolName != "AskUserQuestion" else { return nil }
        return request
    }

    var questionSheetBinding: Binding<Bool> {
        Binding(
            get: { presentedRequest?.toolName == "AskUserQuestion" },
            set: { isPresented in
                if !isPresented, presentedRequest?.toolName == "AskUserQuestion" {
                    windowState.presentedPermissionId = nil
                }
            }
        )
    }

    var presentedPlan: PendingPlan? {
        guard let id = windowState.presentedPlanToolCallId else { return nil }
        return chatBridge.pendingPlans.first { $0.toolCallId == id }
    }

    var planSheetBinding: Binding<Bool> {
        Binding(
            get: { presentedPlan != nil },
            set: { isPresented in
                if !isPresented {
                    windowState.presentedPlanToolCallId = nil
                }
            }
        )
    }

    func body(content: Content) -> some View {
        CodingPlanChatSurface(chat: content, sessionID: windowState.currentSessionId)
            .onChange(of: controlActiveState == .key ? (windowState.currentSessionId ?? windowState.newSessionKey) : nil, initial: true) { _, id in
                appState.setViewedChat(id, for: chatViewID)
            }
            .onAppear { design?.setChatPresented(true, id: chatViewID) }
            .onDisappear {
                design?.setChatPresented(false, id: chatViewID)
                appState.setViewedChat(nil, for: chatViewID)
            }
            .environment(\.chatTranscriptEndActions, AnyView(HStack(spacing: 8) {
                if let id = windowState.currentSessionId {
                    ThreadCleanupButton(threadID: id).id(id)
                }
                CodingSessionRatingButton()
            }))
            .contentShape(Rectangle())
            .contextMenu {
                if let sessionID = windowState.currentSessionId,
                   let summary = appState.allSessionSummaries.first(where: { $0.id == sessionID })
                    ?? appState.threadStore.fetch(id: sessionID)?.toSummary() {
                    ChatCreationActions(sessionID: sessionID) { windowState.chatCreationIntent = $0 }
                    Divider()
                    HookContextMenuItems(items: appState.threadContextMenuItems(for: summary))
                }
            }
            .animation(.spring(response: 0.3, dampingFraction: 0.85), value: windowState.pendingPermissions.count)
            .overlay {
                ComputerUseMonitorOverlay(sessionKey: windowState.currentSessionId ?? windowState.newSessionKey)
            }
            .overlay {
                if let request = presentedPermissionModalRequest {
                    ZStack {
                        Color.black.opacity(0.4).ignoresSafeArea()
                            .onTapGesture { windowState.presentedPermissionId = nil }
                        PermissionModal(request: request, onClose: { windowState.presentedPermissionId = nil })
                            .clipShape(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusLarge))
                            .shadow(color: ClaudeTheme.shadowColor, radius: 20)
                            .transition(.scale(scale: 0.95).combined(with: .opacity))
                    }
                    .animation(.spring(response: 0.3, dampingFraction: 0.85), value: windowState.presentedPermissionId)
                }
            }
            .sheet(isPresented: questionSheetBinding) {
                if let request = presentedRequest, request.toolName == "AskUserQuestion" {
                    QuestionSheetView(
                        request: request,
                        remainingCount: max(0, windowState.pendingPermissions.count - 1),
                        onSubmit: { answers in
                            windowState.submitQuestionAnswersHandler?(request.id, answers)
                        },
                        onClose: {
                            // Just dismiss — keep the request in the queue so the user
                            // can re-open it from the banner later.
                            windowState.presentedPermissionId = nil
                        },
                        onSkipAll: {
                            windowState.skipQuestionHandler?(request.id)
                        }
                    )
                    .environment(appState)
                    .environment(windowState)
                }
            }
            .onChange(of: windowState.pendingPermissions.map(\.id)) { _, newIds in
                if let id = windowState.presentedPermissionId, !newIds.contains(id) {
                    windowState.presentedPermissionId = nil
                }
            }
            .sheet(isPresented: planSheetBinding) {
                if let plan = presentedPlan {
                    PlanSheetView(
                        plan: plan,
                        remainingCount: max(0, chatBridge.pendingPlans.filter { !$0.isDecided }.count - 1),
                        onSubmit: { toolCallId, action in
                            windowState.planDecisionHandler?(toolCallId, action)
                            // Decision recorded — close the sheet. The chip in chat
                            // will reflect the new status once the result lands.
                            windowState.presentedPlanToolCallId = nil
                        },
                        onClose: {
                            // Just dismiss — the plan stays in the queue so the user
                            // can re-open it from the banner or inline chip later.
                            windowState.presentedPlanToolCallId = nil
                        }
                    )
                    .environment(appState)
                    .environment(windowState)
                    .environment(chatBridge)
                }
            }
            .onChange(of: chatBridge.pendingPlans.map(\.toolCallId)) { _, newIds in
                if let id = windowState.presentedPlanToolCallId, !newIds.contains(id) {
                    windowState.presentedPlanToolCallId = nil
                }
            }
            .sheet(isPresented: Bindable(windowState).showModelPicker) {
                ModelPickerSheet()
                    .environment(appState)
                    .environment(windowState)
            }
            .sheet(isPresented: Bindable(windowState).showAntigravitySetup) {
                AntigravitySetupSheet(targetWindow: windowState)
                    .environment(appState)
            }
            .sheet(isPresented: Bindable(windowState).showEffortPicker) {
                EffortPickerSheet()
                    .environment(appState)
                    .environment(windowState)
            }
            .sheet(item: Bindable(windowState).interactiveTerminal) { terminal in
                InteractiveTerminalPopup(state: terminal)
            }
    }
}
