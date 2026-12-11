import RxCodeChatKit
import RxCodeCore
import SwiftUI

// MARK: - Menu Bar Agent Selection

enum MenuBarAgentSelection: Hashable {
    case claudeCode
    case codex
    case google
    case other(AgentProvider)

    static let pickerChoices: [MenuBarAgentSelection] = [.claudeCode, .codex, .google]

    var pickerTitle: String {
        switch self {
        case .claudeCode: return AgentProvider.claudeCode.displayNameText
        case .codex: return AgentProvider.codex.displayNameText
        case .google: return "Google"
        case .other(let provider): return provider.displayNameText
        }
    }

    var headerTitle: String {
        "\(pickerTitle) Usage"
    }

    var shortLabel: String {
        switch self {
        case .claudeCode: return "CC"
        case .codex: return "CODEX"
        case .google: return "GOOGLE"
        case .other(.claudeCode): return "CC"
        case .other(.codex): return "CODEX"
        case .other(.antigravity): return "GOOGLE"
        case .other(.acp): return "ACP"
        case .other(.localAgent): return "LOCAL"
        case .other(.flowcy): return "FLOWCY"
        }
    }

    @MainActor
    static func current(in appState: AppState) -> MenuBarAgentSelection {
        switch appState.selectedAgentProvider {
        case .claudeCode: return .claudeCode
        case .codex: return .codex
        case .antigravity: return .google
        case .acp where appState.isSelectedProviderGoogleAntigravity: return .google
        case let other: return .other(other)
        }
    }
}

// MARK: - Menu Bar Label

struct MenuBarLabel: View {
    @Environment(AppState.self) private var appState
    @State private var memoryText = "—"

    var body: some View {
        let inProgress = appState.inProgressSessionCount
        let selection = MenuBarAgentSelection.current(in: appState)
        let metric = metric(for: selection)
        let _ = appState.ciStatusRevision
        let ciFailing = appState.anyCIFailing

        Group {
            if let image = Self.renderLabelImage(agentText: selection.shortLabel, metricText: metric.text, metricLabel: metric.label, inProgress: inProgress, ciFailing: ciFailing) {
                Image(nsImage: image)
            } else {
                Image(systemName: "message")
            }
        }
        .accessibilityLabel("\(selection.pickerTitle), \(metric.text) \(metric.label), \(inProgress) active jobs")
        .help(metric.help)
        .task(id: selection) {
            memoryText = "—"
            guard selection == .other(.localAgent) else { return }
            while !Task.isCancelled {
                let bytes = await appState.localModels.manager.loadedModelMemoryBytes()
                guard !Task.isCancelled else { return }
                memoryText = bytes.map {
                    ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .memory)
                } ?? "—"
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch {
                    break
                }
            }
        }
    }

    private func metric(for selection: MenuBarAgentSelection) -> (text: String, label: String, help: String) {
        switch selection {
        case .claudeCode:
            return rateLimitMetric(for: .claudeCode)
        case .codex:
            return rateLimitMetric(for: .codex)
        case .google:
            let windows = appState.googleAntigravityQuotaWindows()
            let usesFiveHour = windows == nil || windows?.fiveHour != nil
            let percent = usesFiveHour ? windows?.fiveHour?.value : windows?.weekly?.value
            let label = usesFiveHour ? "5h" : "7d"
            let text = percent.map(RateLimitUsage.formattedPercent) ?? "—%"
            return (text, label, "Google \(label) usage limit: \(text)")
        case .other(.localAgent):
            return (memoryText, "Model RAM",
                    "Local model process memory: \(memoryText). Includes model weights, cache, and runtime overhead; excludes other apps and system memory.")
        case .other(.claudeCode):
            return rateLimitMetric(for: .claudeCode)
        case .other(.codex):
            return rateLimitMetric(for: .codex)
        case .other(let provider):
            return ("", "", "\(provider.displayNameText) activity")
        }
    }

    private func rateLimitMetric(for provider: AgentProvider) -> (text: String, label: String, help: String) {
        let usage = appState.cachedRateLimitUsage(for: provider)
        let usesFiveHour = provider == .claudeCode || (usage?.hasFiveHourLimit ?? true)
        let percent = usesFiveHour ? usage?.fiveHourPercent : usage?.sevenDayPercent
        let label = usesFiveHour ? "5h" : "7d"
        let text = percent.map(RateLimitUsage.formattedPercent) ?? "—%"
        return (text, label, "\(provider.displayNameText) \(label) usage limit: \(text)")
    }

    @MainActor
    private static func renderLabelImage(agentText: String, metricText: String, metricLabel: String, inProgress: Int, ciFailing: Bool) -> NSImage? {
        let content = MenuBarLabelContent(
            agentText: agentText,
            metricText: metricText,
            metricLabel: metricLabel,
            statusText: inProgress > 0 ? "\(inProgress)job\(inProgress == 1 ? "" : "s")" : "IDLE",
            ciFailing: ciFailing
        )
        let renderer = ImageRenderer(content: content)
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        guard let cgImage = renderer.cgImage else { return nil }
        let size = NSSize(width: CGFloat(cgImage.width) / renderer.scale,
                          height: CGFloat(cgImage.height) / renderer.scale)
        let image = NSImage(cgImage: cgImage, size: size)
        image.isTemplate = true
        return image
    }
}

private struct MenuBarLabelContent: View {
    private static let textSize: CGFloat = 9

    let agentText: String
    let metricText: String
    let metricLabel: String
    let statusText: String
    let ciFailing: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(agentText)
                .font(.system(size: Self.textSize, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .fixedSize(horizontal: true, vertical: false)
                .frame(height: 18, alignment: .center)

            VStack(alignment: .leading, spacing: -1) {
                if !metricLabel.isEmpty { metricLine }
                Text(statusText)
                    .font(.system(size: Self.textSize, weight: .semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .fixedSize(horizontal: true, vertical: false)

            // Template-rendered, so this shows as a monochrome glyph rather than
            // a red dot — the icon shape signals the CI failure.
            if ciFailing {
                Image(systemName: "xmark.octagon.fill")
                    .font(.system(size: Self.textSize + 1, weight: .bold))
                    .frame(height: 18, alignment: .center)
            }
        }
        .padding(.vertical, 1)
        .fixedSize(horizontal: true, vertical: true)
        .foregroundStyle(.black)
    }

    private var metricLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(metricText)
                .font(.system(size: Self.textSize, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Text(metricLabel)
                .font(.system(size: Self.textSize, weight: .medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - Menu Bar Content

struct MenuBarContentView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openWindow) private var openWindow
    @State private var refreshingSelections: Set<MenuBarAgentSelection> = []
    @State private var showCreateWorkspaceSheet = false
    @State private var showManageWorkspaceSheet = false

    private var selection: MenuBarAgentSelection {
        MenuBarAgentSelection.current(in: appState)
    }

    private var selectedUsage: RateLimitUsage? {
        appState.cachedRateLimitUsage(for: appState.selectedAgentProvider)
    }

    private var googleSnapshot: UsagePluginSnapshot? {
        selection == .google ? appState.googleAntigravityUsageSnapshot() : nil
    }

    private var googleWindows: ACPQuotaWindowPair? {
        googleSnapshot?.acpQuotaWindows()
    }

    private var isRefreshing: Bool {
        refreshingSelections.contains(selection)
    }

    private var hasFiveHourLimit: Bool {
        switch selection {
        case .google: return googleWindows == nil || googleWindows?.fiveHour != nil
        default: return selectedUsage?.hasFiveHourLimit ?? true
        }
    }

    private var fiveHourPercent: Double? {
        switch selection {
        case .google: return googleWindows?.fiveHour?.value
        default: return selectedUsage?.fiveHourPercent
        }
    }

    private var fiveHourResetsAt: Date? {
        switch selection {
        case .google: return googleWindows?.fiveHour?.resetsAt
        default: return selectedUsage?.fiveHourResetsAt
        }
    }

    private var secondaryLimitLabel: String {
        switch selection {
        case .claudeCode, .codex, .google: return "7-day limit"
        case .other: return "Usage"
        }
    }

    private var secondaryLimitPercent: Double? {
        switch selection {
        case .claudeCode, .codex: return selectedUsage?.sevenDayPercent
        case .google: return googleWindows?.weekly?.value
        case .other: return nil
        }
    }

    private var secondaryLimitResetsAt: Date? {
        switch selection {
        case .claudeCode, .codex: return selectedUsage?.sevenDayResetsAt
        case .google: return googleWindows?.weekly?.resetsAt
        case .other: return nil
        }
    }

    private var hasUsageData: Bool {
        switch selection {
        case .google: return googleWindows != nil
        default: return selectedUsage != nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            WorkspaceSwitcher(
                showingCreateSheet: $showCreateWorkspaceSheet,
                showingManageSheet: $showManageWorkspaceSheet
            )
            header
            agentPicker

            VStack(alignment: .leading, spacing: 12) {
                if hasFiveHourLimit {
                    MenuBarUsageBar(
                        label: "5-hour limit",
                        percent: fiveHourPercent,
                        resetsAt: fiveHourResetsAt
                    )
                }

                MenuBarUsageBar(
                    label: secondaryLimitLabel,
                    percent: secondaryLimitPercent,
                    resetsAt: secondaryLimitResetsAt
                )

                if !hasUsageData {
                    Text(emptyUsageText)
                        .font(.system(size: ClaudeTheme.size(10)))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                }
            }

            ClaudeThemeDivider()

            ScrollView {
                VStack(spacing: 8) {
                    ForEach(appState.usageDashboard.cards.filter(\.showInMenuBar)) { card in
                        if let snapshot = appState.usageDashboard.snapshot(for: card) {
                            UsageDashboardCard(snapshot: snapshot, configuration: card)
                        }
                    }
                }
            }.frame(maxHeight: appState.usageDashboard.cards.contains(where: \.showInMenuBar) ? 260 : 0)

            chatActivitySection

            ClaudeThemeDivider()

            desktopPetQuickRow

            if !ciStatusRows.isEmpty {
                ClaudeThemeDivider()
                ciStatusSection
            }

            ClaudeThemeDivider()

            footer
        }
        .padding(14)
        .frame(width: 300)
        .background(ClaudeTheme.background)
        .sheet(isPresented: $showCreateWorkspaceSheet) {
            CreateWorkspaceSheet()
                .environment(appState)
        }
        .sheet(isPresented: $showManageWorkspaceSheet) {
            ManageWorkspacesSheet()
                .environment(appState)
        }
        .task(id: selection) {
            await refreshUsage()
        }
    }

    private func refreshUsage(forceRefresh: Bool = false) async {
        let current = selection
        guard refreshingSelections.insert(current).inserted else { return }
        defer { refreshingSelections.remove(current) }
        await appState.refreshSelectedAgentRateLimitUsage(forceRefresh: forceRefresh)
    }

    private var header: some View {
        HStack {
            Text(selection.headerTitle)
                .font(.system(size: ClaudeTheme.size(12), weight: .semibold))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .textCase(.uppercase)

            Spacer()

            Button {
                Task { await refreshUsage(forceRefresh: true) }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                    .symbolEffect(.rotate, options: .repeat(.continuous), isActive: isRefreshing)
            }
            .buttonStyle(.borderless)
            .disabled(isRefreshing)
            .accessibilityLabel("Refresh usage")
            .help("Refresh usage")
        }
    }

    private var chatActivitySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "circle.dotted")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(ClaudeTheme.accent)
                Text("In progress")
                    .font(.system(size: ClaudeTheme.size(12)))
                Spacer()
                Text("\(appState.inProgressSessionCount)")
                    .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(ClaudeTheme.textSecondary)
            }

            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                Text("Awaiting check")
                    .font(.system(size: ClaudeTheme.size(12)))
                Spacer()
                Text("\(appState.uncheckedFinishedSessionCount)")
                    .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(ClaudeTheme.textSecondary)
            }
        }
    }

    private var desktopPetQuickRow: some View {
        let pet = PetController.shared
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: pet.isVoiceActive ? "waveform.circle.fill" : "pawprint.fill")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(pet.isVoiceActive ? .cyan : ClaudeTheme.accent)
                Text("Desktop Pet")
                    .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                Spacer()
                Toggle("", isOn: Binding(
                    get: { pet.configuration.isEnabled },
                    set: { pet.setPetEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
            }

            HStack(spacing: 8) {
                Button {
                    pet.openWindowAction = { id in openWindow(id: id) }
                    pet.toggleVoice()
                } label: {
                    Label(
                        pet.isVoiceActive ? "Stop Voice" : "Voice Mode",
                        systemImage: pet.isVoiceActive ? "stop.fill" : "mic.fill"
                    )
                    .font(.system(size: ClaudeTheme.size(11)))
                }
                .controlSize(.small)

                Button {
                    pet.openWindowAction = { id in openWindow(id: id) }
                    Task { await pet.triggerDailyReport(speakAloud: true, openSheet: true) }
                } label: {
                    Label("Daily Report", systemImage: "doc.text")
                        .font(.system(size: ClaudeTheme.size(11)))
                }
                .controlSize(.small)

                Spacer(minLength: 0)

                Button {
                    pet.openWindowAction = { id in openWindow(id: id) }
                    pet.openCompanionWindow()
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.system(size: ClaudeTheme.size(11)))
                }
                .buttonStyle(.borderless)
                .help("Open Pet Companion")
            }
        }
    }

    private var agentPicker: some View {
        Picker("Agent", selection: Binding(
            get: { selection },
            set: { newValue in
                switch newValue {
                case .claudeCode:
                    appState.setDefaultAgentProvider(.claudeCode)
                case .codex:
                    appState.setDefaultAgentProvider(.codex)
                case .google:
                    appState.setDefaultGoogleAntigravity()
                case .other(let provider):
                    appState.setDefaultAgentProvider(provider)
                }
            }
        )) {
            // These clients report the quota windows shown in this menu.
            ForEach(MenuBarAgentSelection.pickerChoices, id: \.self) { choice in
                Text(choice.pickerTitle)
                    .tag(choice)
            }
            if !MenuBarAgentSelection.pickerChoices.contains(selection) {
                Text(selection.pickerTitle)
                    .tag(selection)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .accessibilityLabel("Agent")
    }

    private var emptyUsageText: String {
        if isRefreshing { return String(localized: "Loading usage…") }
        switch selection {
        case .claudeCode: return "Sign in to Claude Code to see usage"
        case .codex:
            return appState.codexSignedIn
                ? String(localized: "Codex usage is unavailable. Try refreshing.")
                : String(localized: "Check your Codex sign-in and refresh.")
        case .google:
            if let error = googleSnapshot?.error, !error.isEmpty {
                return error
            }
            if !appState.antigravityInstalled {
                return String(localized: "Install Google Antigravity in Settings to see usage.")
            }
            return appState.antigravitySignedIn
                ? String(localized: "Google usage is unavailable. Try refreshing.")
                : String(localized: "Sign in to Google Antigravity to see usage.")
        case .other(.acp): return "Usage tracking not supported by ACP"
        case .other(.localAgent): return "Local models have no usage limits"
        case .other(.flowcy): return "Flowcy usage is unavailable here"
        case .other(.claudeCode), .other(.codex), .other(.antigravity): return ""
        }
    }

    /// Maximum CI rows shown in the menubar popover. `ciStatusList()` sorts
    /// failures first, so the cap never hides a failing project behind a passing one.
    private static let maxCIStatusRows = 5

    private var ciStatusRows: [(project: Project, status: ProjectCIStatus)] {
        _ = appState.ciStatusRevision
        return Array(appState.ciStatusList().prefix(Self.maxCIStatusRows))
    }

    private var ciStatusSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("CI Status")
                .font(.system(size: ClaudeTheme.size(12), weight: .semibold))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .textCase(.uppercase)
                .padding(.bottom, 4)

            ForEach(ciStatusRows, id: \.project.id) { row in
                CIStatusRow(
                    row: row,
                    destinationURL: ciDestinationURL(for: row.status),
                    help: ciRowHelp(for: row.status)
                )
            }
        }
    }

    /// Where a CI row should navigate when clicked: the pull request if one is
    /// associated with the branch, otherwise the failing workflow run on GitHub.
    private func ciDestinationURL(for status: ProjectCIStatus) -> URL? {
        if let prNumber = status.prNumber {
            return URL(string: "https://github.com/\(status.owner)/\(status.repo)/pull/\(prNumber)")
        }
        if let urlString = status.failing.first?.htmlUrl {
            return URL(string: urlString)
        }
        return nil
    }

    private func ciRowHelp(for status: ProjectCIStatus) -> String {
        if let prNumber = status.prNumber {
            return "Open PR #\(prNumber) on GitHub"
        }
        return "Open failing run on GitHub"
    }

    private var footer: some View {
        HStack {
            Button("Open RxCode") {
                NSApp.activate(ignoringOtherApps: true)
            }
            .buttonStyle(.borderless)
            .font(.system(size: ClaudeTheme.size(12)))

            Spacer()

            Button("Quit") {
                NSApp.terminate(nil)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("q")
            .font(.system(size: ClaudeTheme.size(12)))
            .foregroundStyle(ClaudeTheme.textSecondary)
        }
    }
}

/// A single CI-status row in the menubar popover. Clickable rows (those with a
/// `destinationURL`) draw a menu-style highlight on hover — the `.window`
/// MenuBarExtra style gives no automatic hover effect, so we track it manually.
private struct CIStatusRow: View {
    let row: (project: Project, status: ProjectCIStatus)
    let destinationURL: URL?
    let help: String

    @State private var isHovering = false

    private var isLink: Bool { destinationURL != nil }

    var body: some View {
        content
            .contentShape(Rectangle())
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovering && isLink ? ClaudeTheme.sidebarItemHover : .clear)
            )
            // Extend the highlight past the row's text inset, like a native menu item.
            .padding(.horizontal, -6)
            .onHover { hovering in
                isHovering = hovering
                guard isLink else { return }
                if hovering {
                    NSCursor.pointingHand.push()
                } else {
                    NSCursor.pop()
                }
            }
            .onTapGesture {
                if let url = destinationURL { NSWorkspace.shared.open(url) }
            }
            .help(isLink ? help : "")
    }

    private var content: some View {
        HStack(spacing: 8) {
            Image(systemName: row.status.overallState.sfSymbolName)
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(row.status.overallState.displayColor)
            VStack(alignment: .leading, spacing: 0) {
                Text(row.project.name)
                    .font(.system(size: ClaudeTheme.size(12)))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                    .lineLimit(1)
                if let branch = row.status.branch, !branch.isEmpty {
                    Text(branch)
                        .font(.system(size: ClaudeTheme.size(10)))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if isLink {
                Image(systemName: "arrow.up.right.square")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(ClaudeTheme.textSecondary)
            } else {
                Text(row.status.overallState.label)
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(ClaudeTheme.textSecondary)
            }
        }
    }
}

// MARK: - Usage Bar

private struct MenuBarUsageBar: View {
    let label: String
    let percent: Double?
    let resetsAt: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(label)
                    .font(.system(size: ClaudeTheme.size(13), weight: .medium))

                Spacer()

                if let percent {
                    Text(RateLimitUsage.formattedPercent(percent))
                        .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(ClaudeTheme.textSecondary)
                } else {
                    Text("—")
                        .font(.system(size: ClaudeTheme.size(12)))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                }
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(ClaudeTheme.surfaceSecondary)
                        .frame(height: 6)

                    if let percent {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(barColor(for: percent))
                            .frame(width: max(0, min(1, percent / 100)) * geo.size.width, height: 6)
                    }
                }
            }
            .frame(height: 6)

            if let resetsAt, percent != nil {
                Text("Resets \(Self.resetFormatter.localizedString(for: resetsAt, relativeTo: Date()))")
                    .font(.system(size: ClaudeTheme.size(10)))
                    .foregroundStyle(ClaudeTheme.textTertiary)
            }
        }
    }

    private func barColor(for percent: Double) -> Color {
        switch percent {
        case ..<60: return ClaudeTheme.accent
        case ..<85: return .orange
        default: return .red
        }
    }

    private static let resetFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.locale = .current
        f.unitsStyle = .abbreviated
        return f
    }()
}
