import SwiftUI
import RxCodeCore
import RxCodeChatKit

/// Compact pill displayed directly above the chat input bar whenever the CLI
/// has pending permission requests, pending `AskUserQuestion` calls,
/// undecided `ExitPlanMode` plans, or ACP session-restore / permission-mode notices.
/// Tapping a permission pill surfaces the corresponding modal/sheet — streaming
/// and typing are never interrupted until the user explicitly opens it.
struct PermissionQueueBanner: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @Environment(ChatBridge.self) private var chatBridge
    var horizontalInset: CGFloat = 16

    private var sessionKey: String {
        windowState.currentSessionId.map(appState.resolveCurrentSessionId) ?? windowState.newSessionKey
    }

    private var sessionState: SessionStreamState? {
        appState.sessionStates[sessionKey]
    }

    private var pendingRequests: [PermissionRequest] {
        windowState.pendingPermissions.filter {
            $0.isShown(inSession: windowState.currentSessionId) && !ComputerUsePresentation.recognizes($0.toolName)
        }
    }

    private var questionCount: Int {
        pendingRequests.filter { $0.toolName == "AskUserQuestion" }.count
    }

    private var permissionCount: Int {
        pendingRequests.count - questionCount
    }

    /// Plans awaiting a user decision. Decided plans are excluded (they only show
    /// as the inline status chip in chat) and so are still-streaming plans whose
    /// markdown hasn't arrived yet — surfacing those would let the user "Review"
    /// an empty plan.
    private var pendingPlans: [PendingPlan] {
        chatBridge.pendingPlans.filter { !$0.isDecided && !$0.isStreaming }
    }

    private var planCount: Int { pendingPlans.count }

    private var totalCount: Int {
        pendingRequests.count + planCount
    }

    private var isEmpty: Bool { totalCount == 0 }

    private var bannerIcon: String {
        if planCount > 0 && permissionCount == 0 && questionCount == 0 {
            return "doc.text.fill"
        }
        if permissionCount > 0 {
            return "exclamationmark.shield.fill"
        }
        return "questionmark.circle.fill"
    }

    private var bannerText: String {
        // Single-category messaging when only one kind is pending.
        if planCount > 0, permissionCount == 0, questionCount == 0 {
            return countText(planCount, singular: "plan pending", plural: "plans pending")
        }
        if questionCount > 0, permissionCount == 0, planCount == 0 {
            return countText(questionCount, singular: "question pending", plural: "questions pending")
        }
        if permissionCount > 0, questionCount == 0, planCount == 0 {
            return countText(permissionCount, singular: "permission request pending", plural: "permission requests pending")
        }
        return countText(totalCount, singular: "request pending", plural: "requests pending")
    }

    private var actionText: String {
        permissionCount == 0 ? "Answer" : "Review"
    }

    var body: some View {
        VStack(spacing: 6) {
            if let restoreFailure = sessionState?.acpRestoreFailure {
                ACPRestoreFailureBanner(
                    failure: restoreFailure,
                    horizontalInset: horizontalInset,
                    onRetry: {
                        Task { await appState.retryACPSessionRestore(in: windowState) }
                    },
                    onStartFresh: {
                        Task { await appState.startFreshACPSession(in: windowState) }
                    }
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if let modeError = sessionState?.acpModeSwitchError {
                ACPModeSwitchWarningBanner(
                    message: modeError,
                    heldForManual: sessionState?.acpHoldNextPromptForManualConfirmation == true,
                    horizontalInset: horizontalInset,
                    onDismiss: {
                        appState.updateState(sessionKey) {
                            $0.acpModeSwitchError = nil
                            $0.acpHoldNextPromptForManualConfirmation = false
                        }
                    }
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if !isEmpty {
                content
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    private var content: some View {
        PendingActionBanner(
            icon: bannerIcon,
            title: bannerText,
            actionTitle: actionText,
            horizontalInset: horizontalInset,
            action: open
        )
        .help(bannerText)
    }

    private func open() {
        // Prefer surfacing pending plans first — they typically block forward
        // progress on the conversation while questions/permissions are usually
        // about a single in-flight tool call.
        if let plan = pendingPlans.first {
            windowState.presentedPlanToolCallId = plan.toolCallId
            return
        }
        windowState.presentedPermissionId = pendingRequests.first?.id
    }

    private func countText(_ count: Int, singular: String, plural: String) -> String {
        "\(count) \(count == 1 ? singular : plural)"
    }
}

/// In-chat banner shown when restoring a persisted ACP session fails.
/// Preserves the saved transcript and any unsent prompt while offering Retry
/// (same session ID) and Start fresh (brand-new session).
private struct ACPRestoreFailureBanner: View {
    let failure: ACPRestoreFailureState
    var horizontalInset: CGFloat = 16
    let onRetry: () -> Void
    let onStartFresh: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusLarge)
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                .font(.system(size: ClaudeTheme.size(16), weight: .semibold))
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 2) {
                Text("Could not restore this conversation")
                    .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                Text(subtitleText)
                    .font(.system(size: ClaudeTheme.size(12)))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                Button("Retry", action: onRetry)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("Start fresh", action: onStartFresh)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.1), in: shape)
        .background(ClaudeTheme.background, in: shape)
        .overlay { shape.strokeBorder(Color.orange.opacity(0.35), lineWidth: 1) }
        .padding(.horizontal, horizontalInset)
        .padding(.bottom, 2)
    }

    private var subtitleText: String {
        if !failure.unsentDisplayText.isEmpty {
            return "Saved history and your unsent prompt are preserved. \(failure.message)"
        }
        return "Your saved history is still readable. \(failure.message)"
    }
}

private struct ACPModeSwitchWarningBanner: View {
    let message: String
    let heldForManual: Bool
    var horizontalInset: CGFloat = 16
    let onDismiss: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusLarge)
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: ClaudeTheme.size(15), weight: .semibold))
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 2) {
                Text(heldForManual ? "Manual approval mode not confirmed" : "Permission mode reverted")
                    .font(.system(size: ClaudeTheme.size(12), weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                Text(message)
                    .font(.system(size: ClaudeTheme.size(12)))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textSecondary)
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.08), in: shape)
        .background(ClaudeTheme.background, in: shape)
        .overlay { shape.strokeBorder(Color.orange.opacity(0.3), lineWidth: 1) }
        .padding(.horizontal, horizontalInset)
        .padding(.bottom, 2)
    }
}

/// Shared presentation for pending actions above the chat composer.
struct PendingActionBanner: View {
    let icon: String
    let title: String
    let actionTitle: String
    var horizontalInset: CGFloat = 16
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusLarge)
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: ClaudeTheme.size(16), weight: .semibold))
                    .foregroundStyle(ClaudeTheme.accent)

                Text(title)
                    .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(actionTitle)
                    .font(.system(size: ClaudeTheme.size(12), weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textOnAccent)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(ClaudeTheme.accent, in: Capsule())
                    .fixedSize()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(ClaudeTheme.accentSubtle, in: shape)
            .background(ClaudeTheme.background, in: shape)
            .overlay { shape.strokeBorder(ClaudeTheme.accent.opacity(isHovered ? 0.55 : 0.35), lineWidth: 1) }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .pointerCursorOnHover()
        .padding(.horizontal, horizontalInset)
        .padding(.bottom, 6)
        .animation(.easeInOut(duration: 0.12), value: isHovered)
    }
}
