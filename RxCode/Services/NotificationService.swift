import AgentManagementUI
import AppKit
import RxAgentManagement
import SwiftUI
import UserNotifications
import RxCodeCore
import RxCodeSync
import os.log

struct ThreadNotificationLink: Equatable {
    let workspaceID: String?
    let projectID: UUID
    let sessionID: String
}

/// Thin wrapper around UNUserNotificationCenter for "response complete" banners.
/// Notifications carry the project ID in userInfo so taps can route back to the
/// correct project window.
@MainActor
final class NotificationService: NSObject {
    static let shared = NotificationService()

    private let logger = Logger(subsystem: "com.idealapp.RxCode", category: "Notification")
    private var didRequestAuthorization = false
    private var agentReplyDelivery: Task<Void, Never>?
    private var readAssistantReplies: [AssistantReplyReceipt] = []

    func markAssistantRepliesRead(_ receipts: [AssistantReplyReceipt]) {
        for receipt in receipts.suffix(256) where !readAssistantReplies.contains(receipt) {
            readAssistantReplies.append(receipt)
        }
        if readAssistantReplies.count > 256 {
            readAssistantReplies.removeFirst(readAssistantReplies.count - 256)
        }
    }

    func hasReadAssistantReply(_ receipt: AssistantReplyReceipt?) -> Bool {
        receipt.map(readAssistantReplies.contains) ?? false
    }

    /// Allow a foreground phone to render the streamed reply and send its receipt.
    private func waitForMobileReadReceipt() async {
        guard !MobileSyncService.shared.pairedDevices.isEmpty else { return }
        try? await Task.sleep(for: .seconds(1.5))
    }

    /// Unit and UI test launches can drive real `AppState` streams. Suppress
    /// hook-driven banners and mobile fan-out for their fixture sessions.
    private let isRunningTests = AppSupport.isTestProcess

    /// Which platforms each notification goes to. Mirrors `AppState.notificationRouting`.
    var routing = NotificationRouting()

    private var onNotificationTapped: ((ThreadNotificationLink) -> Void)?
    private var pendingThreadLink: ThreadNotificationLink?

    func handleThreadLinks(_ handler: @escaping (ThreadNotificationLink) -> Void) {
        onNotificationTapped = handler
        if let pendingThreadLink {
            self.pendingThreadLink = nil
            handler(pendingThreadLink)
        }
    }

    override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    func requestAuthorizationIfNeeded() async {
        guard !isRunningTests, !didRequestAuthorization else { return }
        didRequestAuthorization = true
        do {
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound])
            logger.info("Notification authorization granted=\(granted)")
        } catch {
            logger.error("Notification authorization failed: \(error.localizedDescription)")
        }
    }

    /// Post a "permission needed" notification when the CLI queues a tool approval.
    /// Silently no-ops if the user hasn't granted notification permission.
    func postPermissionNeeded(toolName: String, projectName: String?, projectId: UUID?, sessionId: String?, workspaceID: String?) async {
        guard !isRunningTests else { return }
        let projectSuffixForMirror: String = projectName.map { " — \($0)" } ?? ""
        await fanoutToMobile(for: .permissionRequest, .init(
            kind: .permissionNeeded,
            title: "Permission needed\(projectSuffixForMirror)",
            body: "Approve to run \(toolName)",
            sessionID: sessionId,
            projectID: projectId
        ))
        guard await canPostDesktopBanner(for: .permissionRequest) else { return }

        let content = UNMutableNotificationContent()
        let titleFormat = NSLocalizedString(
            "Permission needed%@",
            comment: "Notification title when Claude queues a tool approval. %@ is replaced with \" — <project name>\" or empty string."
        )
        let projectSuffix: String = projectName.map { " — \($0)" } ?? ""
        content.title = String(format: titleFormat, projectSuffix)
        let bodyFormat = NSLocalizedString(
            "Approve to run %@",
            comment: "Notification body when Claude queues a tool approval. %@ is the tool name."
        )
        content.body = String(format: bodyFormat, toolName)
        content.sound = .default
        var userInfo: [String: Any] = [:]
        if let workspaceID { userInfo["workspaceId"] = workspaceID }
        if let projectId { userInfo["projectId"] = projectId.uuidString }
        if let sessionId { userInfo["sessionId"] = sessionId }
        content.userInfo = userInfo

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )

        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            logger.error("Failed to post permission notification: \(error.localizedDescription)")
        }
    }

    /// Post a "question needed" notification when the CLI invokes AskUserQuestion.
    /// Silently no-ops if the user hasn't granted notification permission.
    func postQuestionNeeded(projectName: String?, projectId: UUID?, sessionId: String?, workspaceID: String?) async {
        guard !isRunningTests else { return }
        let projectSuffixForMirror: String = projectName.map { " — \($0)" } ?? ""
        await fanoutToMobile(for: .question, .init(
            kind: .questionNeeded,
            title: "Assistant has a question\(projectSuffixForMirror)",
            body: "Tap to answer",
            sessionID: sessionId,
            projectID: projectId
        ))
        guard await canPostDesktopBanner(for: .question) else { return }

        let content = UNMutableNotificationContent()
        let titleFormat = NSLocalizedString(
            "Assistant has a question%@",
            comment: "Notification title when Claude invokes AskUserQuestion. %@ is replaced with \" — <project name>\" or empty string."
        )
        let projectSuffix: String = projectName.map { " — \($0)" } ?? ""
        content.title = String(format: titleFormat, projectSuffix)
        content.body = NSLocalizedString(
            "Tap to answer",
            comment: "Notification body when Claude invokes AskUserQuestion."
        )
        content.sound = .default
        var userInfo: [String: Any] = [:]
        if let workspaceID { userInfo["workspaceId"] = workspaceID }
        if let projectId { userInfo["projectId"] = projectId.uuidString }
        if let sessionId { userInfo["sessionId"] = sessionId }
        content.userInfo = userInfo

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )

        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            logger.error("Failed to post question notification: \(error.localizedDescription)")
        }
    }

    /// Post a "MCP server disconnected" notification when a periodic/manual probe
    /// transitions a server from connected to failed. Silently no-ops if the user
    /// hasn't granted notification permission.
    func postMCPDisconnected(name: String, error: String?) async {
        routeToActiveVoice(title: "MCP server disconnected", body: "\(name): \(error ?? "connection lost")")
        guard !isRunningTests else { return }
        let detailForMirror = (error?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 } ?? "connection lost"
        await fanoutToMobile(for: .mcpDisconnected, .init(
            kind: .mcpDisconnected,
            title: "MCP server disconnected",
            body: "\(name) — \(detailForMirror)",
            sessionID: nil,
            projectID: nil
        ))
        guard await canPostDesktopBanner(for: .mcpDisconnected) else { return }

        let content = UNMutableNotificationContent()
        content.title = NSLocalizedString(
            "MCP server disconnected",
            comment: "Notification title when an MCP server transitions from connected to failed."
        )
        let bodyFormat = NSLocalizedString(
            "%@ — %@",
            comment: "Notification body for MCP disconnect: server name and error detail."
        )
        let detail = (error?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? NSLocalizedString("connection lost", comment: "Fallback MCP disconnect detail when no error message is available.")
        content.body = String(format: bodyFormat, name, detail)
        content.sound = .default
        content.userInfo = ["mcpServerName": name]

        let request = UNNotificationRequest(
            identifier: "mcp-disconnect-\(name)",
            content: content,
            trigger: nil
        )

        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            logger.error("Failed to post MCP disconnect notification: \(error.localizedDescription)")
        }
    }

    /// Post a "CI failed" notification when a project's current branch goes red
    /// on GitHub Actions. Fans out to mobile and (when authorized) shows a local
    /// banner. Uses a per-project identifier so a newer failure replaces the
    /// previous banner instead of stacking.
    func postCIFailed(projectName: String?, projectId: UUID?, failingWorkflowNames: [String], runURL: URL?) async {
        guard !isRunningTests else { return }
        let body = Self.ciFailureBody(failingWorkflowNames)
        let projectSuffix: String = projectName.map { " — \($0)" } ?? ""
        await fanoutToMobile(for: .ciFailure, .init(
            kind: .generic,
            title: "CI failed\(projectSuffix)",
            body: runURL.map { "\(body)\n\($0.absoluteString)" } ?? body,
            sessionID: nil,
            projectID: projectId
        ))
        guard await canPostDesktopBanner(for: .ciFailure) else { return }

        let content = UNMutableNotificationContent()
        let titleFormat = NSLocalizedString(
            "CI failed%@",
            comment: "Notification title when GitHub Actions CI fails on a project's current branch. %@ is replaced with \" — <project name>\" or empty string."
        )
        content.title = String(format: titleFormat, projectSuffix)
        content.body = body
        content.sound = .default
        if let projectId { content.userInfo = ["projectId": projectId.uuidString] }

        if let runURL { content.userInfo["ciRunURL"] = runURL.absoluteString }

        // Stable per-project id: a fresh failure replaces the prior banner.
        let identifier = projectId.map { "ci-failed-\($0.uuidString)" } ?? "ci-failed-\(UUID().uuidString)"
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)

        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            logger.error("Failed to post CI failure notification: \(error.localizedDescription)")
        }
    }

    private static func ciFailureBody(_ names: [String]) -> String {
        let cleaned = names.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        switch cleaned.count {
        case 0:
            return NSLocalizedString("A workflow failed", comment: "CI failure notification body when the workflow name is unknown.")
        case 1:
            let format = NSLocalizedString("Workflow “%@” failed", comment: "CI failure notification body for a single failing workflow. %@ is the workflow name.")
            return String(format: format, cleaned[0])
        default:
            let format = NSLocalizedString("%d workflows failed: %@", comment: "CI failure notification body for multiple failing workflows. %1$d is the count, %2$@ is a comma-separated list of names.")
            return String(format: format, cleaned.count, cleaned.joined(separator: ", "))
        }
    }

    /// Post a task board notification — a task entered Pending Review, or its
    /// work was rejected by the completion check or code review. Fans out to
    /// mobile and (when authorized) shows a local banner. Uses a per-task
    /// identifier so a newer update replaces the task's previous banner.
    func postTaskUpdate(title: String, body: String, taskId: UUID, projectId: UUID, sessionId: String?) async {
        routeToActiveVoice(title: title, body: body)
        guard !isRunningTests else { return }
        let cleanBody = stripMarkdown(body)
        await fanoutToMobile(for: .taskUpdate, .init(
            kind: .generic,
            title: title,
            body: cleanBody,
            sessionID: sessionId,
            projectID: projectId
        ))
        guard await canPostDesktopBanner(for: .taskUpdate) else { return }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = cleanBody
        content.sound = .default
        var userInfo: [String: Any] = ["projectId": projectId.uuidString]
        if let sessionId { userInfo["sessionId"] = sessionId }
        content.userInfo = userInfo

        let request = UNNotificationRequest(
            identifier: "task-update-\(taskId.uuidString)",
            content: content,
            trigger: nil
        )

        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            logger.error("Failed to post task notification: \(error.localizedDescription)")
        }
    }

    /// Post a local banner after a paired mobile device remotely changed the
    /// desktop's skill / ACP / MCP configuration. Silently no-ops if the user
    /// has not authorized notifications.
    func postRemoteConfigChanged(title: String, body: String) async {
        routeToActiveVoice(title: title, body: body)
        guard !isRunningTests else { return }
        guard await canPostDesktopBanner(for: nil) else { return }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "remote-config-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )

        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            logger.error("Failed to post remote config notification: \(error.localizedDescription)")
        }
    }

    /// Post a "response complete" notification. Silently no-ops if unauthorized.
    func postResponseComplete(
        title: String, body: String, projectId: UUID, sessionId: String, workspaceID: String?,
        receipt: AssistantReplyReceipt?, shouldDeliver: @escaping @MainActor () -> Bool
    ) async {
        guard !isRunningTests, shouldDeliver() else { return }
        if receipt != nil { await waitForMobileReadReceipt() }
        guard shouldDeliver() else { return }
        // Notification banners (the APNs alert and the macOS local banner) render
        // Markdown syntax literally, so strip it from the assistant-summary body.
        let cleanBody = stripMarkdown(body)
        if cleanBody.isEmpty {
            logger.warning("[Notification] response-complete body empty after strip (incomingLen=\(body.count, privacy: .public)) — substituting \"Response complete\" fallback session=\(sessionId, privacy: .public)")
        } else {
            logger.info("[Notification] response-complete cleanBodyLen=\(cleanBody.count, privacy: .public) session=\(sessionId, privacy: .public)")
        }
        let payload = NotificationPayload(
            kind: .responseComplete,
            title: title,
            body: cleanBody.isEmpty ? "Response complete" : cleanBody,
            sessionID: sessionId,
            projectID: projectId
        )
        if routing[.responseComplete].contains(.pairedDevices) {
            await MobileSyncService.shared.deliverNotification(payload, shouldDeliver: shouldDeliver)
        }
        guard !NSApp.isActive, await canPostDesktopBanner(for: .responseComplete),
              !NSApp.isActive, shouldDeliver() else { return }
        let desktopBody = cleanBody.isEmpty
            ? NSLocalizedString("Response complete", comment: "Notification body when Claude finishes a response")
            : cleanBody
        await postDesktopResponse(payload, workspaceID: workspaceID, body: desktopBody)
    }

    /// Each bubble is a separate notification containing its original Markdown text.
    func postAgentReplies(
        from agent: AgentProfile, replies: [(text: String, receipt: AssistantReplyReceipt, messageReceipt: AssistantReplyReceipt?)],
        sessionId: String, workspaceID: String?, shouldDeliver: @escaping @MainActor () -> Bool
    ) {
        guard !isRunningTests else { return }
        let previous = agentReplyDelivery
        agentReplyDelivery = Task { [weak self] in
            guard let self else { return }
            await waitForMobileReadReceipt()
            await previous?.value
            let postToDevices = routing[.agentResponseComplete].contains(.pairedDevices)
            let postToDesktop = await canPostDesktopBanner(for: .agentResponseComplete)
            let avatar = postToDevices && shouldDeliver() ? await notificationAvatar(for: agent) : nil
            for reply in replies {
                let payload = NotificationPayload(
                    kind: .responseComplete, title: agent.displayName, body: reply.text, sessionID: sessionId,
                    projectID: agent.id, notificationID: UUID(), agentAvatar: avatar
                )
                let isUnread = { @MainActor in
                    shouldDeliver() && !self.hasReadAssistantReply(reply.receipt) && !self.hasReadAssistantReply(reply.messageReceipt)
                }
                if postToDesktop, !NSApp.isActive, isUnread() {
                    await postDesktopResponse(payload, workspaceID: workspaceID)
                }
                if postToDevices {
                    await MobileSyncService.shared.deliverNotification(payload, shouldDeliver: isUnread)
                }
            }
        }
    }

    private func postDesktopResponse(_ payload: NotificationPayload, workspaceID: String?, body: String? = nil) async {
        let content = UNMutableNotificationContent()
        content.title = payload.title
        content.body = body ?? payload.body
        content.sound = .default
        var userInfo: [String: Any] = [:]
        if let workspaceID { userInfo["workspaceId"] = workspaceID }
        if let projectId = payload.projectID { userInfo["projectId"] = projectId.uuidString }
        if let sessionId = payload.sessionID { userInfo["sessionId"] = sessionId }
        content.userInfo = userInfo

        let request = UNNotificationRequest(
            identifier: (payload.notificationID ?? UUID()).uuidString,
            content: content,
            trigger: nil
        )

        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            logger.error("Failed to post notification: \(error.localizedDescription)")
        }
    }

    /// Post a message an agent sent to the user. Goes to paired devices and/or
    /// this Mac per its routing; the banner shows even while RxCode is active
    /// because the agent explicitly asked for the user's attention.
    func postAgentMessage(
        title: String, body: String, projectId: UUID?, sessionId: String?, workspaceID: String?, agent: AgentProfile?
    ) async {
        guard !isRunningTests else { return }
        let cleanBody = stripMarkdown(body)
        let avatar: NotificationAgentAvatar? = if let agent, reachableChannels(for: .agentMessage).contains(.pairedDevices) {
            await notificationAvatar(for: agent)
        } else {
            nil
        }
        await fanoutToMobile(for: .agentMessage, .init(
            kind: .generic,
            title: title,
            body: cleanBody,
            sessionID: sessionId,
            projectID: projectId,
            agentAvatar: avatar
        ))
        guard await canPostDesktopBanner(for: .agentMessage) else { return }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = cleanBody
        content.sound = .default
        var userInfo: [String: Any] = [:]
        if let workspaceID { userInfo["workspaceId"] = workspaceID }
        if let projectId { userInfo["projectId"] = projectId.uuidString }
        if let sessionId { userInfo["sessionId"] = sessionId }
        content.userInfo = userInfo

        let request = UNNotificationRequest(
            identifier: "agent-message-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )

        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            logger.error("Failed to post agent message notification: \(error.localizedDescription)")
        }
    }

    private func notificationAvatar(for agent: AgentProfile) async -> NotificationAgentAvatar? {
        let avatar = AgentManagementUI.AgentAvatarView(
            avatar: agent.managedAgent().avatar, size: 48, tint: Color(hex: agent.colorHex), animated: false
        )
        guard let image = await avatar.stillImage() else { return nil }
        for quality: Float in [65, 40, 20] {
            if let data = WebPEncoder.encode(image, quality: quality), data.count <= 680 {
                return NotificationAgentAvatar(name: String(agent.displayName.prefix(80)), webP: data)
            }
        }
        return nil
    }

    /// Completion, permission, question and CI events are delivered by PetCompanionHook.
    /// Forward the remaining notification kinds here without duplicating those hooks.
    private func routeToActiveVoice(title: String, body: String) {
        let pet = PetController.shared
        guard pet.isVoiceActive else { return }
        pet.notifyProactiveEvent(title: title, spokenText: body, mood: .curious, status: .listening, action: nil)
    }

    /// The platforms `event` can actually reach right now: paired devices only
    /// count when at least one device is paired.
    func reachableChannels(for event: NotificationEvent) -> NotificationChannels {
        var channels = routing[event]
        if MobileSyncService.shared.pairedDevices.isEmpty { channels.remove(.pairedDevices) }
        return channels
    }

    /// Whether to show a macOS banner: `event` is routed to this Mac (a nil
    /// event is a desktop-only system notice) and the user has granted permission.
    private func canPostDesktopBanner(for event: NotificationEvent?) async -> Bool {
        if let event, !routing[event].contains(.desktop) { return false }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional:
            return true
        default:
            return false
        }
    }

    /// Forward the notification to every paired mobile device. Best-effort —
    /// devices that are offline simply miss the live channel and fall back to
    /// the APNs path (when configured). Skipped unless `event` is routed to paired devices.
    private func fanoutToMobile(for event: NotificationEvent, _ payload: NotificationPayload) async {
        guard routing[event].contains(.pairedDevices) else { return }
        MobileSyncService.shared.broadcastNotification(payload)
    }
}

// MARK: - UNUserNotificationCenterDelegate

extension NotificationService: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        if let rawURL = userInfo["ciRunURL"] as? String,
           let url = CIFailedPayload(projectId: nil, projectName: nil, failingWorkflowNames: [], runURL: rawURL).detailsURL {
            await MainActor.run { _ = NSWorkspace.shared.open(url) }
            return
        }
        guard let projectIdString = userInfo["projectId"] as? String,
              let projectId = UUID(uuidString: projectIdString),
              let sessionId = userInfo["sessionId"] as? String else { return }

        let workspaceID = userInfo["workspaceId"] as? String
        await MainActor.run {
            NSApp.activate(ignoringOtherApps: true)
            let link = ThreadNotificationLink(workspaceID: workspaceID, projectID: projectId, sessionID: sessionId)
            if let handler = self.onNotificationTapped {
                handler(link)
            } else {
                self.pendingThreadLink = link
            }
        }
    }
}
