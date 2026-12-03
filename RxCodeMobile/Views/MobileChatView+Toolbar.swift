import RxCodeCore
import RxCodeSync
import SwiftUI

extension MobileChatView {
    // MARK: - Thread actions toolbar

    @ToolbarContentBuilder
    var threadActionsToolbar: some ToolbarContent {
        if threadExists {
            ToolbarItem(placement: .principal) {
                navigationTitleView
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        showingBrowser = true
                    } label: {
                        Label("Open in Browser", systemImage: "globe")
                    }
                    Button {
                        showingRunProfiles = true
                    } label: {
                        Label("Run Profiles", systemImage: "play.rectangle")
                    }
                    .disabled(currentProjectID == nil)
                    Button {
                        showingChanges = true
                    } label: {
                        Label("View Changes", systemImage: "plus.forwardslash.minus")
                    }
                    if !isCodeReviewThread {
                        Button {
                            startCodeReview()
                        } label: {
                            Label("Code Review", systemImage: "checklist")
                        }
                        if threadHasFileChanges {
                            Button {
                                startCommitFiles()
                            } label: {
                                Label("Commit Files", systemImage: "checkmark.circle")
                            }
                        }
                    }
                    Divider()
                    Button {
                        showingRenameSheet = true
                    } label: {
                        Label("Rename", systemImage: "pencil")
                    }
                    Button {
                        showingArchiveConfirm = true
                    } label: {
                        Label("Archive", systemImage: "archivebox")
                    }
                    Divider()
                    Button(role: .destructive) {
                        showingDeleteConfirm = true
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("Thread actions")
            }
        }
    }

    /// Tappable navigation-title view. Tapping always opens the todo + summary
    /// sheet so the thread summary stays reachable. When the thread has todos
    /// it also shows a progress indicator; otherwise a subtle chevron hints
    /// that the title is interactive. Mirrors the desktop's todo progress pill.
    @ViewBuilder
    var navigationTitleView: some View {
        let todos = self.todos
        Button {
            showingTodoSheet = true
        } label: {
            HStack(spacing: 8) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let todos, !todos.isEmpty {
                    let done = todos.filter { $0.status == .completed }.count
                    let inProgress = todos.contains { $0.status == .inProgress }
                    MobileTodoProgressIndicator(
                        done: done,
                        total: todos.count,
                        inProgress: inProgress
                    )
                } else {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(navigationTitleAccessibilityLabel)
        .accessibilityHint("Opens todos and thread summary")
    }

    var navigationTitleAccessibilityLabel: String {
        guard let todos, !todos.isEmpty else {
            return "\(title). Tap to view thread summary."
        }
        let done = todos.filter { $0.status == .completed }.count
        return "\(title). Todos, \(done) of \(todos.count) complete. Tap to view todos and thread summary."
    }

    /// A real, persisted thread the desktop can act on — excludes drafts.
    var threadExists: Bool {
        !MobileDraftSessionID.isDraft(sessionID)
            && state.sessions.contains(where: { $0.id == sessionID })
    }

    /// True when the open thread is itself a `[Code Review]` thread — hides the
    /// "Code Review" / "Commit Files" actions since you don't review or commit a
    /// review thread itself (mirrors the session-list context menu gating).
    var isCodeReviewThread: Bool {
        state.sessionSummary(sessionID: sessionID)?.isCodeReviewThread ?? false
    }

    /// Whether the open thread recorded any file edits — gates "Commit Files".
    /// Unknown (summary missing, or an older desktop that didn't sync the count)
    /// keeps the action visible.
    var threadHasFileChanges: Bool {
        state.sessionSummary(sessionID: sessionID)?.hasRecordedFileChanges ?? true
    }

    /// Start a `[Code Review]` thread reviewing this thread's changes (the manual
    /// equivalent of the built-in Code Review hook), then deep-link to the new
    /// review thread once it syncs over from the Mac.
    func startCodeReview() {
        let sid = sessionID
        let projectID = currentProjectID
        Task {
            guard let threadId = try? await state.requestThreadCreateCodeReview(sessionId: sid) else { return }
            await state.refreshSnapshot()
            if let projectID {
                state.pendingDeepLink = MobileDeepLink(sessionID: threadId, projectID: projectID)
            }
        }
    }

    /// Ask the Mac to commit only the files recorded for this thread.
    func startCommitFiles() {
        let sid = sessionID
        let projectID = currentProjectID
        Task {
            guard let threadId = try? await state.requestThreadCommitFiles(sessionId: sid) else { return }
            await state.refreshSnapshot()
            if let projectID {
                state.pendingDeepLink = MobileDeepLink(sessionID: threadId, projectID: projectID)
            }
        }
    }

    func performArchive() {
        Task { await state.archiveThread(sessionID: sessionID) }
        onClose()
    }

    func performDelete() {
        Task { await state.deleteThread(sessionID: sessionID) }
        onClose()
    }

    // MARK: - Queued preview pill

    var queuedPreviewPill: some View {
        Button {
            showingQueueSheet = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 1) {
                    Text("\(queuedMessages.count) queued")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if let first = queuedMessages.first {
                        Text(first.text)
                            .font(.callout)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.regularMaterial)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.secondary.opacity(0.15), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(queuedMessages.count) queued messages. Tap to view all.")
    }

    // MARK: - Confirmation banner

    /// Reopens the native alert for a pending desktop confirmation.
    var confirmationBanner: some View {
        let first = sessionConfirmations.first
        let isDestructive = first?.isDestructive == true
        let tint = isDestructive ? Color.red : ClaudeTheme.accent
        return Button {
            MobileHaptics.buttonTap()
            presentedConfirmation = first
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isDestructive ? "exclamationmark.triangle.fill" : "checkmark.shield.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(tint)

                VStack(alignment: .leading, spacing: 1) {
                    Text(first?.title ?? "")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                        .lineLimit(1)
                    if sessionConfirmations.count > 1 {
                        Text("\(sessionConfirmations.count - 1) more waiting")
                            .font(.system(size: 11))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                    }
                }

                Spacer(minLength: 8)

                Text("Review")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(tint, in: Capsule())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular.tint(tint).interactive(), in: .rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Confirmation needed: \(first?.title ?? ""). Tap to review.")
    }

    /// Scrolls to the permission cards while the user reads earlier messages.
    var permissionBanner: some View {
        let count = sessionPermissions.count
        let title = count == 1
            ? sessionPermissions.first?.title ?? ""
            : String(localized: "\(count) permission requests pending")
        return Button {
            MobileHaptics.buttonTap()
            autoScrollEnabled = true
            requestPackageScrollToBottom(reason: "button")
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(ClaudeTheme.accent)
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("Review")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(ClaudeTheme.accent, in: Capsule())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular.tint(ClaudeTheme.accent).interactive(), in: .rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Permission needed: \(title). Tap to review.")
        .accessibilityIdentifier("permission-banner")
    }

    // MARK: - Question queue banner

    /// Compact pill shown directly above the input bar whenever the agent has
    /// `AskUserQuestion` calls awaiting an answer. Tapping it opens the question
    /// sheet for the first queued request — mirrors the desktop banner.
    var questionQueueBanner: some View {
        Button {
            presentedQuestion = sessionQuestions.first
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "questionmark.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(ClaudeTheme.accent)

                Text(questionBannerText)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ClaudeTheme.textPrimary)

                Spacer(minLength: 8)

                Text("Answer")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(ClaudeTheme.accent, in: Capsule())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(ClaudeTheme.accentSubtle)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(ClaudeTheme.accent.opacity(0.35), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(questionBannerText). Tap to answer.")
    }

    var questionBannerText: String {
        let count = sessionQuestions.count
        return count == 1 ? "1 question pending" : "\(count) questions pending"
    }

    // MARK: - Plan review banner

    /// Compact pill above the input bar shown whenever the agent has produced a
    /// plan awaiting a decision. Tapping it opens the shared `PlanSheetView` —
    /// the same review/accept/modify component the desktop uses.
    var planBanner: some View {
        Button {
            presentedPlan = pendingPlans.first
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "list.bullet.clipboard")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(ClaudeTheme.accent)

                Text(planBannerText)
                    .font(.system(size: 13, weight: .medium))

                Spacer(minLength: 8)

                Text("Review")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(ClaudeTheme.accent, in: Capsule())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular.tint(ClaudeTheme.accent).interactive(), in: .rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(planBannerText). Tap to review.")
    }

    // MARK: - Diff banner

    /// Compact pill above the input bar shown whenever this thread has edited
    /// files. Tapping it opens the thread's changes sheet.
    var diffBanner: some View {
        let edits = diffBannerEdits
        let stats = edits.map(\.diffStat)
        let added = stats.reduce(0) { $0 + $1.added }
        let removed = stats.reduce(0) { $0 + $1.removed }
        let fileText = edits.count == 1 ? "1 file changed" : "\(edits.count) files changed"

        return Button {
            showingChanges = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "plusminus.circle")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.secondary)

                Text(fileText)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)

                HStack(spacing: 6) {
                    if added > 0 {
                        Text("+\(added)").foregroundStyle(.green)
                    }
                    if removed > 0 {
                        Text("−\(removed)").foregroundStyle(.red)
                    }
                }
                .font(.system(size: 11, weight: .semibold, design: .monospaced))

                Spacer(minLength: 8)

                Text("View Diff")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Color.secondary.opacity(0.15), in: Capsule())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.regularMaterial)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.secondary.opacity(0.15), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(fileText), \(added) lines added, \(removed) removed. Tap to view the diff.")
    }

    var planBannerText: String {
        let count = pendingPlans.count
        return count == 1 ? "Plan ready to review" : "\(count) plans ready to review"
    }
}
