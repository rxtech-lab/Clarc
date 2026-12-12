import RxCodeChatKit
import RxCodeCore
import SwiftUI
import TipKit

// MARK: - Settings Window

struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(SettingsNavigation.self) private var navigation

    @AppStorage("showExtensionsSettings") private var showExtensionsSettings = false
    @State private var selectedPane = SettingsPane.general
    @State private var scrollRequest: SettingsNavigation.Request?
    @State private var showUserManual = false
    @State private var showOnboarding = false
    @State private var showWhatsNew = false

    var body: some View {
        NavigationSplitView {
            List(selection: Binding($selectedPane)) {
                ForEach(SettingsPane.allCases) { pane in
                    Label {
                        Text(pane.label.title)
                    } icon: {
                        Image(systemName: pane.label.icon)
                    }
                    .themedListRow(pane, selected: pane == selectedPane, usesAccent: false)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .background(ClaudeTheme.sidebarBackground.ignoresSafeArea())
            .navigationSplitViewColumnWidth(min: 160, ideal: 200, max: 260)
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .scrollContentBackground(.hidden)
                .background(ClaudeTheme.background.ignoresSafeArea())
                .navigationTitle("Settings")
        }
        .frame(minWidth: 820, idealWidth: 940, minHeight: 620, idealHeight: 680)
        .background(ClaudeTheme.background)
        .onAppear {
            selectedPane = showExtensionsSettings ? .extensions : .general
            showExtensionsSettings = false
            openRequestedDestination()
        }
        .onChange(of: navigation.request) {
            openRequestedDestination()
        }
        .onChange(of: showExtensionsSettings) { _, open in
            if open { selectedPane = .extensions; showExtensionsSettings = false }
        }
        .onChange(of: selectedPane) {
            if scrollRequest?.pane != selectedPane { scrollRequest = nil }
        }
        .sheet(isPresented: $showUserManual) {
            UserManualView()
        }
        .sheet(isPresented: $showOnboarding) {
            OnboardingView {
                showOnboarding = false
            }
            .environment(appState)
        }
        .sheet(isPresented: $showWhatsNew) {
            WhatsNewSheet(features: WhatsNewFeature.all) {
                showWhatsNew = false
            }
            .environment(appState)
        }
    }

    private func openRequestedDestination() {
        guard let request = navigation.request else { return }
        selectedPane = request.pane
        scrollRequest = request
        navigation.request = nil
    }

    @ViewBuilder private var detail: some View {
        switch selectedPane {
        case .general:
            GeneralSettingsTab(
                showUserManual: $showUserManual,
                showOnboarding: $showOnboarding,
                showWhatsNew: $showWhatsNew,
                scrollRequest: scrollRequest
            )
        case .notifications:
            NotificationsSettingsTab(onOpenMobileSettings: { selectedPane = .mobile })
        case .agent: AgentSettingsTab()
        case .memory: MemorySettingsTab()
        case .media: MediaGenerationSettingsTab()
        case .message: ChatSettingsTab(scrollRequest: scrollRequest)
        case .commands: CommandsSettingsTab()
        case .skills: SkillMarketView(isEmbedded: true)
        case .extensions: ExtensionsSettingsTab()
        case .mcp: MCPSettingsTab()
        case .mobile: MobileSettingsTab()
        case .flowcy: AutopilotSettingsTab()
        case .tasks: TasksSettingsTab()
        case .developer: DeveloperSettingsTab()
        }
    }
}

// MARK: - General Settings Tab

struct GeneralSettingsTab: View {
    @Environment(AppState.self) private var appState
    @Environment(WorkspaceManager.self) private var workspaceManager
    @Binding var showUserManual: Bool
    @Binding var showOnboarding: Bool
    @Binding var showWhatsNew: Bool
    var scrollRequest: SettingsNavigation.Request?
    @State private var showThemePicker = false
    @State private var showCacheStorage = false
    @State private var showTemporaryFiles = false
    @State private var showBrowserEngine = false
    @State private var occupiedBytes: Int64?
    @AppStorage("showMenuBarExtra") private var showMenuBarExtra: Bool = true

    private var browserEngineManager: BrowserEngineManager { .shared }

    var body: some View {
        @Bindable var appState = appState
        SettingsScrollView(request: scrollRequest, firstSection: .theme) {
            VStack(alignment: .leading, spacing: 24) {
                themeSection.id(SettingsSection.theme)
                ClaudeThemeDivider()
                fontSizeSection.id(SettingsSection.fontSize)
                ClaudeThemeDivider()
                inAppBrowserSection.id(SettingsSection.browser)
                ClaudeThemeDivider()
                PetSettingsSection().id(SettingsSection.pet)
                ClaudeThemeDivider()
                githubActionsSection(isOn: $appState.enableAutoCIFix).id(SettingsSection.githubActions)
                ClaudeThemeDivider()
                menuBarSection.id(SettingsSection.menuBar)
                ClaudeThemeDivider()
                searchIndexSection.id(SettingsSection.searchIndex)
                ClaudeThemeDivider()
                cacheSection.id(SettingsSection.storage)
                ClaudeThemeDivider()
                AgentPromptsSettingsSection().id(SettingsSection.prompts)
                ClaudeThemeDivider()
                HooksSettingsSection().id(SettingsSection.hooks)
                ClaudeThemeDivider()
                CustomMenusSettingsSection().id(SettingsSection.contextMenus)
                ClaudeThemeDivider()
                VStack(alignment: .leading, spacing: 8) {
                    onboardingSection
                    whatsNewSection
                    helpSection
                    sourceCodeSection
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(ClaudeTheme.background)
        .sheet(isPresented: $showCacheStorage) {
            CacheStorageSheet(workspaceManager: workspaceManager)
        }
        .sheet(isPresented: $showTemporaryFiles) {
            TemporaryFilesSheet { await workspaceManager.settingsThreadCleanup() }
        }
        .sheet(isPresented: $showBrowserEngine) {
            BrowserEngineSheet()
                .frame(minWidth: 500, idealWidth: 560, minHeight: 420, idealHeight: 480)
        }
        .task { await refreshOccupiedSpace() }
        .onChange(of: showCacheStorage) { _, isPresented in
            if !isPresented { Task { await refreshOccupiedSpace() } }
        }
    }

    private var inAppBrowserSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("In-App Browser")
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
            Text("Choose the rendering engine for the workspace browser and manage the optional downloadable Chrome runtime.")
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(ClaudeTheme.textSecondary)
            Text("Current engine: \(browserEngineManager.summaryLabel)")
                .font(.system(size: ClaudeTheme.size(12)))
            Button("Configure Browser Engine…") { showBrowserEngine = true }
                .accessibilityIdentifier("settings-browser-engine")
        }
    }

    private func refreshOccupiedSpace() async {
        occupiedBytes = await CacheStorageService.shared.occupiedBytes()
    }

    private var cacheSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Storage and Cache")
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
            Text("View total occupied space and clear cached data across all workspaces, including briefings.")
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(ClaudeTheme.textSecondary)
            Text("Total occupied space: \(occupiedBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "Calculating…")")
                .font(.system(size: ClaudeTheme.size(12)))
                .monospacedDigit()
            HStack {
                Button("Clear Cached Data…") { showCacheStorage = true }
                Button("Manage Temporary Files…") { showTemporaryFiles = true }
                    .accessibilityIdentifier("settings-temporary-files")
            }
        }
    }

    // MARK: - Search Index Section

    private var searchIndexSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Search Index")
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Reindex all threads")
                        .font(.system(size: ClaudeTheme.size(13)))
                    Text("Wipe cached embeddings and re-embed every thread for semantic search. Use this if global search results look stale or empty.")
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button {
                    Task { await appState.reindexAllThreads() }
                } label: {
                    if let progress = appState.reindexProgress {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            if progress.total > 0 {
                                Text(verbatim: "\(progress.done)/\(progress.total)")
                                    .font(.system(size: ClaudeTheme.size(12)))
                                    .monospacedDigit()
                            }
                        }
                    } else {
                        Text("Reindex Now")
                    }
                }
                .disabled(appState.reindexProgress != nil)
            }
        }
    }

    // MARK: - Menu Bar Section

    private var menuBarSection: some View {
        toggleSection(
            title: "Menu Bar",
            label: "Show menu bar icon",
            detail: "Shows in-progress chat counts and Claude Code usage limits in the macOS menu bar.",
            isOn: $showMenuBarExtra
        )
    }

    // MARK: - Toggle Section

    private func toggleSection(
        title: LocalizedStringKey,
        label: LocalizedStringKey,
        detail: LocalizedStringKey,
        isOn: Binding<Bool>
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))

            Toggle(isOn: isOn) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label)
                        .font(.system(size: ClaudeTheme.size(13)))
                    Text(detail)
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch)
        }
    }

    // MARK: - Font Size Section

    private var fontSizeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Font Size")
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
            fontSizeRow(
                label: "Interface",
                value: appState.fontSizeAdjustment,
                onDecrease: { appState.decreaseFontSize() },
                onIncrease: { appState.increaseFontSize() },
                onReset: { appState.fontSizeAdjustment = 0 }
            )
            fontSizeRow(
                label: "Messages",
                value: appState.messageFontSizeAdjustment,
                onDecrease: { appState.decreaseMessageFontSize() },
                onIncrease: { appState.increaseMessageFontSize() },
                onReset: { appState.messageFontSizeAdjustment = 0 }
            )
            Text("font.size.hint")
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(ClaudeTheme.textSecondary)
        }
    }

    private func fontSizeRow(label: LocalizedStringKey, value: Int, onDecrease: @escaping () -> Void, onIncrease: @escaping () -> Void, onReset: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: ClaudeTheme.size(12)))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .frame(width: 72, alignment: .leading)
            fontStepButton(systemName: "minus", action: onDecrease)
                .disabled(value <= ThemeStore.minFontSizeAdjustment)
            Group {
                if value == 0 {
                    Text("Default")
                } else {
                    Text(verbatim: value > 0 ? "+\(value)" : "\(value)")
                }
            }
            .font(.system(size: ClaudeTheme.size(13), weight: .medium))
            .frame(minWidth: 48, alignment: .center)
            fontStepButton(systemName: "plus", action: onIncrease)
                .disabled(value >= ThemeStore.maxFontSizeAdjustment)
            if value != 0 {
                Button("Reset", action: onReset)
                    .buttonStyle(.plain)
                    .font(.system(size: ClaudeTheme.size(12)))
                    .foregroundStyle(ClaudeTheme.accentText)
            }
        }
    }

    private func fontStepButton(systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .frame(width: 26, height: 26)
                .background(ClaudeTheme.surfacePrimary)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(ClaudeTheme.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    // MARK: - GitHub Actions Section

    private func githubActionsSection(isOn: Binding<Bool>) -> some View {
        toggleSection(
            title: "GitHub Actions",
            label: "Auto-fix CI failures",
            detail: "When CI fails on a project's current branch, automatically start a thread so an agent can fix it. CI failure notifications are set in Notifications; this only controls the automatic fix.",
            isOn: isOn
        )
    }

    // MARK: - Theme Section

    private var themeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Theme")
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))

            Button {
                showThemePicker.toggle()
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(appState.selectedTheme.colors.accent)
                        .frame(width: 10, height: 10)
                    Text(appState.selectedTheme.displayName)
                        .font(.system(size: ClaudeTheme.size(13)))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: ClaudeTheme.size(10)))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ClaudeTheme.surfacePrimary)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(ClaudeTheme.border, lineWidth: 1)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showThemePicker, arrowEdge: .bottom) {
                VStack(spacing: 0) {
                    ForEach(AppTheme.allCases) { theme in
                        ThemePickerRow(
                            theme: theme,
                            isSelected: appState.selectedTheme == theme
                        ) {
                            appState.selectedTheme = theme
                            showThemePicker = false
                        }
                    }
                }
                .padding(4)
                .frame(minWidth: 220)
                .focusable(false)
            }
        }
    }

    // MARK: - Source Code Section

    private var sourceCodeSection: some View {
        Link(destination: URL(string: "https://github.com/rxtech-lab/rxcode")!) {
            HStack(spacing: 10) {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: ClaudeTheme.size(14)))
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Open Source")
                        .font(.system(size: ClaudeTheme.size(13)))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                    Text(verbatim: "github.com/rxtech-lab/rxcode")
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                Spacer()
                Image(systemName: "arrow.up.right.square")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(ClaudeTheme.textSecondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(ClaudeTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(ClaudeTheme.border, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Help Section

    private var onboardingSection: some View {
        Button {
            showOnboarding = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .font(.system(size: ClaudeTheme.size(14)))
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Show Onboarding")
                        .font(.system(size: ClaudeTheme.size(13)))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                    Text("Review the CLI setup check")
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(ClaudeTheme.textSecondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(ClaudeTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(ClaudeTheme.border, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var whatsNewSection: some View {
        Button {
            showWhatsNew = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "wand.and.stars")
                    .font(.system(size: ClaudeTheme.size(14)))
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text("What's New")
                        .font(.system(size: ClaudeTheme.size(13)))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                    Text("See the latest features and updates")
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(ClaudeTheme.textSecondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(ClaudeTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(ClaudeTheme.border, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var helpSection: some View {
        Button {
            showUserManual = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "book.fill")
                    .font(.system(size: ClaudeTheme.size(14)))
                    .frame(width: 20)
                Text("User Guide")
                    .font(.system(size: ClaudeTheme.size(13)))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(ClaudeTheme.textSecondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(ClaudeTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(ClaudeTheme.border, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

#Preview {
    SettingsView()
        .environment(AppState())
        .environment(WorkspaceManager())
        .environment(SettingsNavigation())
        .environment(WindowState())
}
