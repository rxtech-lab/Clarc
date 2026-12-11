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

enum ChatToolbarControlsPlacement {
    case toolbar
    case composer
}

struct ChatToolbarControls: View {
    private enum Setting {
        case permissions, model, thinking, branch

        var title: LocalizedStringKey {
            switch self {
            case .permissions: "Permissions"
            case .model: "Model"
            case .thinking: "Thinking"
            case .branch: "Branch"
            }
        }
    }

    @Environment(AppState.self) var appState
    @Environment(WindowState.self) var windowState
    @Environment(\.isAgentConversation) private var isAgentConversation
    @Environment(RepositoryStatus.self) private var repository: RepositoryStatus?
    @State private var showSettings = false
    @State private var selectedSetting: Setting?
    @State private var branchCreation: BranchCreation?

    private struct BranchCreation: Identifiable {
        let id = UUID()
        let head: String
        let path: String
    }

    let placement: ChatToolbarControlsPlacement
    let showsBranch: Bool

    init(placement: ChatToolbarControlsPlacement = .toolbar, showsBranch: Bool = false) {
        self.placement = placement
        self.showsBranch = showsBranch
    }

    var effectiveMode: PermissionMode { windowState.sessionPermissionMode ?? appState.permissionMode }

    /// What the selected agent actually accepts, rather than one list shared by
    /// every provider — Claude's `--effort` and Codex's `model_reasoning_effort`
    /// do not take the same values.
    private var reasoningLevels: [ReasoningLevel] {
        appState.reasoningLevels(for: effectiveProvider, model: effectiveModel)
    }

    /// The provider's levels as picker rows. The one-line rationale rides along
    /// as each row's subtitle, which the SDK's rows surface as a tooltip.
    private var effortItems: [AgentPickerItem] {
        reasoningLevels.map {
            AgentPickerItem(id: $0.id, title: $0.displayName, subtitle: $0.levelDescription)
        }
    }

    private var effortSelection: Binding<String?> {
        Binding(
            get: { appState.effectiveSessionEffort(in: windowState) },
            set: {
                appState.setSessionEffort($0, in: windowState)
                selectedSetting = nil
            }
        )
    }

    /// What the chip reads. Names the axis while nothing is pinned — the icon
    /// alone doesn't say what "Auto" would be auto about — and the chosen level
    /// once there is one.
    ///
    /// Falls back to the raw wire value for an effort the provider didn't
    /// report, so a stale session setting still reads as itself rather than
    /// silently showing the resting label.
    private var effortLabel: String {
        guard let effort = appState.effectiveSessionEffort(in: windowState) else { return String(localized: "Thinking") }
        return reasoningLevels.first { $0.id == effort }?.displayName ?? effortDisplayName(effort)
    }

    /// Names what clearing the pick falls back to, rather than calling it
    /// "Auto".
    private var effortDefaultRowTitle: String {
        appState.defaultEffortTitle(for: effectiveProvider, model: effectiveModel)
    }
    var effectiveModel: String { appState.effectiveModelSelection(in: windowState).model }
    var effectiveProvider: AgentProvider { appState.effectiveModelSelection(in: windowState).provider }

    var body: some View {
        Group {
            if placement == .composer {
                ViewThatFits(in: .horizontal) {
                    if hasUsageChip {
                        HStack(spacing: 8) {
                            usageChip
                            Spacer(minLength: 12)
                            inlineSettings
                        }
                    } else {
                        HStack(spacing: 0) {
                            Spacer(minLength: 0)
                            HStack(spacing: 8) {
                                inlineSettings
                            }
                        }
                    }
                    HStack(spacing: 8) {
                        ViewThatFits(in: .horizontal) {
                            usageChip
                            Color.clear.frame(width: 0, height: 0)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        compactSettingsButton
                    }
                }
            } else {
                HStack(spacing: 4) {
                    inlineSettings
                }
            }
        }
        .task(id: "\(effectiveProvider.rawValue):\(effectiveModel)") {
            let provider = effectiveProvider
            await appState.loadReasoningLevels(for: provider, model: effectiveModel,
                                               cwd: windowState.selectedProject?.path ?? NSHomeDirectory())
            guard !Task.isCancelled else { return }
            appState.reconcileSessionEffort(in: windowState, provider: provider)
        }
        .frame(maxWidth: placement == .composer ? .infinity : nil, alignment: .leading)
        .sheet(item: $branchCreation) { creation in
            CreateBranchSheet(currentBranch: creation.head) {
                Task { await repository?.refresh(at: creation.path) }
            }
        }
    }

    private var hasUsageChip: Bool {
        !isAgentConversation && windowState.currentSessionId != nil
    }

    @ViewBuilder
    private var usageChip: some View {
        if hasUsageChip, let threadID = windowState.currentSessionId {
            ThreadUsageChip(threadID: threadID, preferredProvider: effectiveProvider)
                .id(threadID)
        }
    }

    private var compactSettingsButton: some View {
        Button {
            selectedSetting = nil
            showSettings.toggle()
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: ClaudeTheme.size(14), weight: .medium))
                .foregroundStyle(ClaudeTheme.accent)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerCursorOnHover()
        .help("Chat settings")
        .accessibilityLabel("Chat settings")
        .accessibilityIdentifier("composer-settings-button")
        .popover(isPresented: $showSettings, arrowEdge: .top) {
            settingsPopover
        }
        .onDisappear { showSettings = false }
    }

    @ViewBuilder
    private var inlineSettings: some View {
        if !isAgentConversation {
            permissionMenu
            modelMenu
        }
        if !reasoningLevels.isEmpty { effortMenu }
        if showsBranch { BranchPickerChip() }
    }

    private var settingsPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let selectedSetting {
                    Button { self.selectedSetting = nil } label: {
                        Image(systemName: "chevron.left")
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back to Chat Settings")
                    Text(selectedSetting.title)
                } else {
                    Text("Chat Settings")
                }
            }
            .font(.headline)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)

            if let selectedSetting {
                settingsChoices(for: selectedSetting)
                    .buttonStyle(ComposerSettingsRowStyle())
            } else {
                settingsSummary
            }
        }
        .font(.callout)
        .frame(width: 304)
        .padding(12)
        .background(ClaudeTheme.background)
    }

    private var settingsSummary: some View {
        VStack(spacing: 2) {
            settingRow(.permissions, value: effectiveMode.displayNameText, id: "permission-mode-menu")
            settingRow(.model, value: "\(effectiveProvider.displayNameText) · \(modelTitle)", id: "provider-model-menu")
            if !reasoningLevels.isEmpty {
                let thinking = effortSelection.wrappedValue == nil ? effortDefaultRowTitle : effortLabel
                settingRow(.thinking, value: thinking, id: "effort-menu")
            }
            if showsBranch, let path = appState.sourceControlPath(in: windowState) {
                let state = repository?.path == path ? repository?.state : nil
                let branch = switch state {
                case .ready(let tree): BranchPickerChip.branchLabel(tree)
                case .notRepository: String(localized: "Initialize Git")
                case .unavailable: String(localized: "Unavailable")
                case .loading, nil: String(localized: "Checking…")
                }
                settingRow(.branch, value: branch, id: "composer-branch-menu")
            }
        }
    }

    private func settingRow(_ setting: Setting, value: String, id: String) -> some View {
        Button { selectedSetting = setting } label: {
            HStack(spacing: 8) {
                Text(setting.title)
                    .fontWeight(.medium)
                    .fixedSize()
                Spacer(minLength: 8)
                Text(verbatim: value)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(ComposerSettingsRowStyle())
        .help(value)
        .accessibilityIdentifier(id)
    }

    @ViewBuilder
    private func settingsChoices(for setting: Setting) -> some View {
        switch setting {
        case .permissions:
            VStack(spacing: 2) { permissionChoices }
        case .model:
            ScrollView {
                VStack(alignment: .leading, spacing: 4) { modelChoices(showsSectionLabels: true) }
            }
            .frame(height: 240)
        case .thinking:
            VStack(spacing: 2) { effortChoices }
        case .branch:
            BranchPickerChip(onCreateBranch: { head, path in
                showSettings = false
                branchCreation = BranchCreation(head: head, path: path)
            })
        }
    }

    private var effortChoices: some View {
        AgentPickerRows(items: effortItems, selection: effortSelection, defaultTitle: effortDefaultRowTitle)
    }

    private var effortMenu: some View {
        let isPinned = appState.effectiveSessionEffort(in: windowState) != nil
        return Menu {
            Section("Effort Picker") { effortChoices }
        } label: {
            controlLabel(
                title: effortLabel,
                icon: "brain",
                isAccent: false,
                isActive: isPinned
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Effort level: \(effortLabel)")
        .accessibilityIdentifier("effort-menu")
    }

    private var permissionMenu: some View {
        Menu {
            Section("Permission Mode") { permissionChoices }
        } label: {
            controlLabel(
                title: effectiveMode.displayNameText,
                icon: nil,
                isAccent: placement == .composer,
                isActive: false
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Permission mode: \(effectiveMode.displayNameText)")
        .accessibilityIdentifier("permission-mode-menu")
    }

    private var permissionChoices: some View {
        ForEach(PermissionMode.allCases.filter { $0 != .plan }, id: \.self) { mode in
            Button {
                appState.setSessionPermissionMode(mode, in: windowState)
                selectedSetting = nil
            } label: {
                HStack {
                    Text(mode.displayName)
                    Spacer(minLength: 0)
                    if effectiveMode == mode { Image(systemName: "checkmark") }
                }
            }
        }
    }

    private var modelTitle: String { appState.modelDisplayLabel(effectiveModel, provider: effectiveProvider) }

    private func modelChoices(showsSectionLabels: Bool) -> some View {
        let sections = appState.availableAgentModelSections(in: windowState).map {
            AgentModelSection(id: $0.id, title: $0.title, provider: $0.provider, iconURL: $0.iconURL, models: $0.models)
        }
        return AgentModelMenuRows(
            sections: sections,
            selectedKey: AgentModel.key(for: effectiveModel, provider: effectiveProvider),
            showsSectionLabels: showsSectionLabels
        ) { model in
            appState.setSessionModel(model.id, provider: model.provider, in: windowState)
            selectedSetting = nil
        }
    }

    private var modelMenu: some View {
        let title = effectiveProvider == .codex ? "Codex · \(modelTitle)" : modelTitle
        return Menu {
            Section("Model Picker") { modelChoices(showsSectionLabels: false) }
        } label: {
            controlLabel(
                title: title,
                icon: nil,
                isAccent: false,
                isActive: false
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Model: \(effectiveProvider.displayNameText) · \(modelTitle)")
        .accessibilityIdentifier("provider-model-menu")
        .popoverTip(RxCodeTips.AgentSelectionTip(), arrowEdge: .top)
    }

    @ViewBuilder
    private func controlLabel(
        title: String,
        icon: String?,
        isAccent: Bool,
        isActive: Bool
    ) -> some View {
        switch placement {
        case .toolbar:
            ToolbarChipLabel(title: title, icon: icon, isActive: isActive)
        case .composer:
            ComposerControlLabel(title: title, icon: icon, isAccent: isAccent, isActive: isActive)
        }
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

struct ComposerSettingsRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
            .background(
                configuration.isPressed ? ClaudeTheme.surfaceTertiary : Color.clear,
                in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall)
            )
            .contentShape(Rectangle())
            .pointerCursorOnHover()
    }
}

struct ToolbarChipLabel: View {
    let title: String
    var icon: String? = nil
    var isActive: Bool = false

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: ClaudeTheme.size(11), weight: .medium))
            }
            Text(LocalizedStringKey(title))
                .font(.system(size: ClaudeTheme.size(12), weight: .medium))
        }
        .foregroundStyle(isActive ? ClaudeTheme.accent : ClaudeTheme.textSecondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            isActive
                ? ClaudeTheme.accent.opacity(isHovered ? 0.18 : 0.12)
                : (isHovered ? ClaudeTheme.surfaceTertiary : ClaudeTheme.surfaceSecondary),
            in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall)
        )
        .overlay(
            RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall)
                .strokeBorder(
                    isActive ? ClaudeTheme.accent.opacity(0.45) : ClaudeTheme.borderSubtle,
                    lineWidth: isActive ? 1 : 0.5
                )
        )
        .onHover { isHovered = $0 }
        .pointerCursorOnHover()
        .animation(.easeInOut(duration: 0.15), value: isHovered)
        .animation(.easeInOut(duration: 0.15), value: isActive)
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
        CodingPlanChatSurface(chat: content)
            .onChange(of: controlActiveState == .key ? (windowState.currentSessionId ?? windowState.newSessionKey) : nil, initial: true) { _, id in
                appState.setViewedChat(id, for: chatViewID)
            }
            .onAppear { design?.setChatPresented(true, id: chatViewID) }
            .onDisappear {
                design?.setChatPresented(false, id: chatViewID)
                appState.setViewedChat(nil, for: chatViewID)
            }
            .environment(\.chatTranscriptEndActions, AnyView(CodingSessionRatingButton()))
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
