import SwiftUI
import RxCodeCore
import RxCodeChatKit

/// Compact pill displayed directly above the chat input bar whenever the CLI
/// has pending permission requests, pending `AskUserQuestion` calls, or
/// undecided `ExitPlanMode` plans. Tapping it surfaces the corresponding
/// modal/sheet for the first queued item — streaming/typing is never
/// interrupted until the user explicitly opens it.
struct PermissionQueueBanner: View {
    @Environment(WindowState.self) private var windowState
    @Environment(ChatBridge.self) private var chatBridge
    var horizontalInset: CGFloat = 16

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
        if !isEmpty {
            content
                .transition(.move(edge: .bottom).combined(with: .opacity))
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
