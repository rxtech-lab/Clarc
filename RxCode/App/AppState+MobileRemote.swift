import Foundation
import os
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

extension AppState {
    // MARK: - Mobile: Skills / ACP / MCP remote management

    /// Error for malformed remote skill/ACP/MCP requests; its description is
    /// surfaced verbatim to the mobile client.
    enum MobileRemoteConfigError: LocalizedError {
        case invalidRequest(String)

        var errorDescription: String? {
            switch self {
            case .invalidRequest(let detail): return detail
            }
        }
    }

    /// The marketplace catalog flattened into wire DTOs with current install
    /// state. `forceRefresh` bypasses the 5-minute marketplace cache.
    func mobileSkillPlugins(forceRefresh: Bool = false) async -> [MobileSkillPlugin] {
        let catalog = await marketplace.fetchCatalog(forceRefresh: forceRefresh)
        let installed = await marketplace.installedPluginNames()
        return catalog.map { plugin in
            MobileSkillPlugin(
                id: plugin.id,
                name: plugin.name,
                summary: plugin.description,
                author: plugin.author,
                category: plugin.category,
                categoryLabel: plugin.categoryLabel,
                marketplace: plugin.marketplace,
                marketplaceLabel: plugin.marketplaceLabel,
                homepage: plugin.homepage,
                isInstalled: installed.contains(plugin.name)
            )
        }
    }

    func mobileSkillSources() async -> [MobileSkillSource] {
        await marketplace.customSources().map { source in
            MobileSkillSource(id: source.id, displayName: source.displayName)
        }
    }

    func handleMobileSkillCatalogRequest(_ request: SkillCatalogRequestPayload, fromHex: String) async {
        logger.info("[MobileSync] skill catalog handler start requestID=\(request.clientRequestID.uuidString, privacy: .public) forceRefresh=\(request.forceRefresh, privacy: .public) mobileKey=\(String(fromHex.prefix(12)), privacy: .public)")
        let plugins = await mobileSkillPlugins(forceRefresh: request.forceRefresh)
        let sources = await mobileSkillSources()
        logger.info("[MobileSync] skill catalog handler result requestID=\(request.clientRequestID.uuidString, privacy: .public) plugins=\(plugins.count, privacy: .public) sources=\(sources.count, privacy: .public) mobileKey=\(String(fromHex.prefix(12)), privacy: .public)")
        let result = SkillCatalogResultPayload(
            clientRequestID: request.clientRequestID,
            ok: true,
            errorMessage: nil,
            plugins: plugins,
            sources: sources
        )
        await MobileSyncService.shared.send(.skillCatalogResult(result), toHex: fromHex)
    }

    func handleMobileSkillMutationRequest(_ request: SkillMutationRequestPayload, fromHex: String) async {
        let catalog = await marketplace.fetchCatalog()
        guard let plugin = catalog.first(where: { $0.id == request.pluginID }) else {
            let result = SkillMutationResultPayload(
                clientRequestID: request.clientRequestID,
                operation: request.operation,
                pluginID: request.pluginID,
                ok: false,
                errorMessage: "Skill not found in the marketplace catalog.",
                plugins: await mobileSkillPlugins(),
                sources: await mobileSkillSources()
            )
            await MobileSyncService.shared.send(.skillMutationResult(result), toHex: fromHex)
            return
        }

        var ok = true
        var errorMessage: String?
        do {
            switch request.operation {
            case .install:
                try await marketplace.installPlugin(plugin)
                marketplaceInstalledNames.insert(plugin.name)
                marketplacePluginStates[plugin.id] = .installed
            case .uninstall:
                try await marketplace.uninstallPlugin(plugin)
                marketplaceInstalledNames.remove(plugin.name)
                marketplacePluginStates[plugin.id] = .notInstalled
            }
        } catch {
            ok = false
            errorMessage = error.localizedDescription
            logger.error("[MobileSync] skill mutation failed plugin=\(plugin.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }

        if ok {
            let verb = request.operation == .install ? "installed" : "removed"
            await hookManager.dispatchRemoteConfigChanged(RemoteConfigChangedPayload(
                title: "Skill \(verb) remotely",
                body: plugin.name
            ))
        }

        let result = SkillMutationResultPayload(
            clientRequestID: request.clientRequestID,
            operation: request.operation,
            pluginID: request.pluginID,
            ok: ok,
            errorMessage: errorMessage,
            plugins: await mobileSkillPlugins(),
            sources: await mobileSkillSources()
        )
        await MobileSyncService.shared.send(.skillMutationResult(result), toHex: fromHex)
    }

    func handleMobileSkillSourceMutationRequest(_ request: SkillSourceMutationRequestPayload, fromHex: String) async {
        var ok = true
        var errorMessage: String?
        var sourceID = request.sourceID
        var bannerTitle: String?
        var bannerBody: String?

        do {
            switch request.operation {
            case .add:
                guard let gitURL = request.gitURL,
                      !gitURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw MobileRemoteConfigError.invalidRequest("Missing Git repository URL.")
                }
                let source = try await marketplace.addCustomGitSource(url: gitURL, ref: request.ref)
                sourceID = source.id
                marketplaceCustomSources = await marketplace.customSources()
                bannerTitle = "Skill Git source added remotely"
                bannerBody = source.displayName
            case .remove:
                let currentSources = await marketplace.customSources()
                guard let sourceID = request.sourceID,
                      let source = currentSources.first(where: { $0.id == sourceID }) else {
                    throw MobileRemoteConfigError.invalidRequest("Skill Git source not found.")
                }
                try await marketplace.removeCustomGitSource(source)
                marketplaceCustomSources = await marketplace.customSources()
                bannerTitle = "Skill Git source removed remotely"
                bannerBody = source.displayName
            }
        } catch {
            ok = false
            errorMessage = error.localizedDescription
            logger.error("[MobileSync] skill source mutation failed operation=\(request.operation.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }

        let plugins = await mobileSkillPlugins(forceRefresh: true)
        let sources = await mobileSkillSources()
        marketplaceCatalog = await marketplace.fetchCatalog()
        marketplaceInstalledNames = await marketplace.installedPluginNames()

        if ok, let bannerTitle, let bannerBody {
            await hookManager.dispatchRemoteConfigChanged(RemoteConfigChangedPayload(title: bannerTitle, body: bannerBody))
        }

        let result = SkillSourceMutationResultPayload(
            clientRequestID: request.clientRequestID,
            operation: request.operation,
            sourceID: sourceID,
            ok: ok,
            errorMessage: errorMessage,
            plugins: plugins,
            sources: sources
        )
        await MobileSyncService.shared.send(.skillSourceMutationResult(result), toHex: fromHex)
    }

    func mobileACPRegistryAgents() -> [MobileACPRegistryAgent] {
        let installedRegistryIDs = Set(acpClients.compactMap(\.registryId))
        return (acpRegistry?.agents ?? []).map { agent in
            MobileACPRegistryAgent(
                id: agent.id,
                name: agent.name,
                version: agent.version,
                summary: agent.description,
                authors: agent.authors ?? [],
                license: agent.license,
                website: agent.website,
                iconURL: agent.icon,
                isInstalled: installedRegistryIDs.contains(agent.id),
                hasBinary: agent.distribution.binary?[ACPPlatform.current] != nil,
                hasNpx: agent.distribution.npx != nil,
                hasUvx: agent.distribution.uvx != nil
            )
        }
    }

    func mobileACPClients() -> [MobileACPClient] {
        acpClients.map { spec in
            MobileACPClient(
                id: spec.id,
                registryId: spec.registryId,
                displayName: spec.displayName,
                enabled: spec.enabled,
                launchKind: spec.launch.displayKind,
                modelCount: spec.models.count,
                iconURL: spec.iconURL
            )
        }
    }

    func handleMobileACPRegistryRequest(_ request: ACPRegistryRequestPayload, fromHex: String) async {
        logger.info("[MobileSync] acp registry handler start requestID=\(request.clientRequestID.uuidString, privacy: .public) forceRefresh=\(request.forceRefresh, privacy: .public) mobileKey=\(String(fromHex.prefix(12)), privacy: .public)")
        await refreshACPRegistry(forceRefresh: request.forceRefresh)
        let ok = acpRegistry != nil
        let agents = mobileACPRegistryAgents()
        let clients = mobileACPClients()
        logger.info("[MobileSync] acp registry handler result requestID=\(request.clientRequestID.uuidString, privacy: .public) ok=\(ok, privacy: .public) agents=\(agents.count, privacy: .public) clients=\(clients.count, privacy: .public) mobileKey=\(String(fromHex.prefix(12)), privacy: .public)")
        let result = ACPRegistryResultPayload(
            clientRequestID: request.clientRequestID,
            ok: ok,
            errorMessage: ok ? nil : "Could not load the ACP agent registry.",
            registryAgents: agents,
            installedClients: clients
        )
        await MobileSyncService.shared.send(.acpRegistryResult(result), toHex: fromHex)
    }

    func handleMobileACPMutationRequest(_ request: ACPMutationRequestPayload, fromHex: String) async {
        var ok = true
        var errorMessage: String?
        var bannerTitle: String?
        var bannerBody: String?
        do {
            switch request.operation {
            case .install:
                guard let agentID = request.registryAgentID else {
                    throw MobileRemoteConfigError.invalidRequest("Missing registry agent id.")
                }
                if acpRegistry == nil { await refreshACPRegistry() }
                guard let agent = acpRegistry?.agents.first(where: { $0.id == agentID }) else {
                    throw MobileRemoteConfigError.invalidRequest("Agent not found in the registry.")
                }
                let spec = try await installACPClient(from: agent)
                addACPClient(spec)
                bannerTitle = "ACP agent installed remotely"
                bannerBody = agent.name
            case .uninstall:
                guard let clientID = request.clientID,
                      let client = acpClients.first(where: { $0.id == clientID })
                else {
                    throw MobileRemoteConfigError.invalidRequest("Installed client not found.")
                }
                removeACPClient(id: clientID)
                bannerTitle = "ACP agent removed remotely"
                bannerBody = client.displayName
            case .setEnabled:
                guard let clientID = request.clientID,
                      let enabled = request.enabled,
                      var client = acpClients.first(where: { $0.id == clientID })
                else {
                    throw MobileRemoteConfigError.invalidRequest("Installed client not found.")
                }
                client.enabled = enabled
                updateACPClient(client)
                bannerTitle = "ACP agent \(enabled ? "enabled" : "disabled") remotely"
                bannerBody = client.displayName
            }
        } catch {
            ok = false
            errorMessage = error.localizedDescription
            logger.error("[MobileSync] acp mutation failed operation=\(request.operation.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }

        if ok, let bannerTitle, let bannerBody {
            await hookManager.dispatchRemoteConfigChanged(RemoteConfigChangedPayload(title: bannerTitle, body: bannerBody))
        }

        let result = ACPMutationResultPayload(
            clientRequestID: request.clientRequestID,
            operation: request.operation,
            ok: ok,
            errorMessage: errorMessage,
            registryAgents: mobileACPRegistryAgents(),
            installedClients: mobileACPClients()
        )
        await MobileSyncService.shared.send(.acpMutationResult(result), toHex: fromHex)
    }

    func mobileMCPServer(_ record: MCPServerRecord) -> MobileMCPServer {
        let env = record.env
            .sorted { $0.key < $1.key }
            .map { MobileMCPKeyValue(key: $0.key, value: $0.value) }
        let headers = record.headers
            .sorted { $0.key < $1.key }
            .map { MobileMCPKeyValue(key: $0.key, value: $0.value) }
        let endpoint: String
        if record.transport == .stdio {
            endpoint = ([record.command ?? ""] + record.args)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        } else {
            endpoint = record.url ?? ""
        }
        return MobileMCPServer(
            name: record.name,
            transport: record.transport.rawValue,
            url: record.url,
            command: record.command,
            args: record.args,
            env: env,
            headers: headers,
            isGloballyEnabled: record.isGloballyEnabled,
            endpoint: endpoint
        )
    }

    func mobileMCPServers() async throws -> [MobileMCPServer] {
        try await mcp.globalRecords().map { mobileMCPServer($0) }
    }

    func mcpServerSpec(from server: MobileMCPServer) -> MCPServerSpec {
        MCPServerSpec(
            name: server.name,
            transport: MCPTransport(rawValue: server.transport) ?? .stdio,
            url: server.url ?? "",
            headers: server.headers.map { MCPKeyValue(key: $0.key, value: $0.value) },
            command: server.command ?? "",
            args: server.args,
            env: server.env.map { MCPKeyValue(key: $0.key, value: $0.value) }
        )
    }

    func handleMobileMCPConfigRequest(_ request: MCPConfigRequestPayload, fromHex: String) async {
        do {
            let servers = try await mobileMCPServers()
            let result = MCPConfigResultPayload(
                clientRequestID: request.clientRequestID,
                ok: true,
                errorMessage: nil,
                servers: servers
            )
            await MobileSyncService.shared.send(.mcpConfigResult(result), toHex: fromHex)
        } catch {
            let result = MCPConfigResultPayload(
                clientRequestID: request.clientRequestID,
                ok: false,
                errorMessage: error.localizedDescription,
                servers: []
            )
            await MobileSyncService.shared.send(.mcpConfigResult(result), toHex: fromHex)
        }
    }

    func handleMobileMCPMutationRequest(_ request: MCPMutationRequestPayload, fromHex: String) async {
        var ok = true
        var errorMessage: String?
        var bannerTitle: String?
        do {
            switch request.operation {
            case .add:
                guard let server = request.server else {
                    throw MobileRemoteConfigError.invalidRequest("Missing server definition.")
                }
                try await mcp.add(spec: mcpServerSpec(from: server), scope: .user, projectPath: nil)
                bannerTitle = "MCP server saved remotely"
            case .remove:
                try await mcp.remove(name: request.serverName, scope: .user)
                bannerTitle = "MCP server removed remotely"
            case .setEnabled:
                guard let enabled = request.enabled else {
                    throw MobileRemoteConfigError.invalidRequest("Missing enabled flag.")
                }
                try await mcp.setGlobalEnabled(name: request.serverName, enabled: enabled)
                bannerTitle = "MCP server \(enabled ? "enabled" : "disabled") remotely"
            }
            await refreshMCPServers()
        } catch {
            ok = false
            errorMessage = error.localizedDescription
            logger.error("[MobileSync] mcp mutation failed server=\(request.serverName, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }

        if ok, let bannerTitle {
            await hookManager.dispatchRemoteConfigChanged(RemoteConfigChangedPayload(title: bannerTitle, body: request.serverName))
        }

        var servers: [MobileMCPServer] = []
        do {
            servers = try await mobileMCPServers()
        } catch {
            logger.error("[MobileSync] failed reading mcp servers for reply: \(error.localizedDescription, privacy: .public)")
        }
        let result = MCPMutationResultPayload(
            clientRequestID: request.clientRequestID,
            operation: request.operation,
            serverName: request.serverName,
            ok: ok,
            errorMessage: errorMessage,
            servers: servers
        )
        await MobileSyncService.shared.send(.mcpMutationResult(result), toHex: fromHex)
    }

    func handleMobileCancelStream(_ cancel: CancelStreamPayload) async {
        // The mobile may hold a session id the CLI has since advanced
        // (pending-→real swap, or a compaction boundary). Follow the redirect
        // chain so the cancel lands on the live, streaming thread — otherwise
        // `sessionStates[sessionID]` is nil and the stop button is a no-op.
        let sessionID = resolveCurrentSessionId(cancel.sessionID)
        guard sessionStates[sessionID]?.isStreaming == true else {
            logger.info("[MobileSync] cancel ignored — thread=\(sessionID, privacy: .public) (from \(cancel.sessionID, privacy: .public)) is not streaming")
            return
        }
        let window = WindowState()
        window.currentSessionId = sessionID
        // Resolve the project so cancelStreaming can persist the partial
        // messages accumulated up to the cancellation point.
        if let summary = allSessionSummaries.first(where: { $0.id == sessionID }) {
            window.selectedProject = sessionProject(id: summary.projectId)
        }
        await cancelStreaming(in: window)
        // cancelStreaming intentionally skips finalizeStreamSession, so no
        // status update is emitted — broadcast it so the mobile flips its
        // stop button back to send.
        broadcastMobileSessionStatus(sessionID: sessionID)
    }

    func handleMobileUserMessage(_ message: UserMessagePayload, fromHex: String) async {
        let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        let sessionID = resolveCurrentSessionId(message.sessionID)
        guard let summary = allSessionSummaries.first(where: { $0.id == sessionID }),
              let project = sessionProject(id: summary.projectId)
        else {
            logger.error("[MobileSync] user message for unknown thread=\(message.sessionID, privacy: .public)")
            await sendMobileSnapshot(toHex: fromHex, activeSessionID: nil)
            return
        }

        await hydrateSessionIfNeeded(summary: summary, project: project)
        if message.resumeInterruptedTurn == true {
            let window = WindowState()
            window.selectedProject = project
            window.currentSessionId = sessionID
            window.sessionPermissionMode = summary.permissionMode
            window.sessionPlanMode = sessionStates[sessionID]?.planMode ?? false
            await resumeInterruptedTurn(in: window)
            await sendMobileSnapshot(toHex: fromHex, activeSessionID: window.currentSessionId)
            return
        }
        updateMobilePlaceholderTitleIfNeeded(sessionID: sessionID, firstUserMessage: text)

        // If a turn is already streaming, the mobile message goes into the
        // shared (threadStore-backed) queue so it flushes once the current turn
        // ends — same behavior as the macOS InputBarView's enqueue path.
        let isAgentChat = isAgentProject(project.id)
        let projectIDs = resolveMobileProjectMentions(message.referencedProjectIDs, cloudIDs: message.referencedCloudProjectIDs)
        if !isAgentChat && (stateForSession(sessionID).isStreaming || stateForSession(sessionID).queueDispatchInProgress) {
            let queued = QueuedMessage(text: text, attachments: [], referencedProjectIDs: projectIDs)
            threadStore.appendQueued(sessionKey: sessionID, message: queued)
            appendToWindowQueueMirrors(sessionID: sessionID, message: queued)
            broadcastMobileSessionStatus(sessionID: sessionID)
            return
        }

        // The ongoing conversation has one intake for the Mac and every phone.
        if let agent = agentProfile(id: project.id), agentConversationSummary(agent)?.id == sessionID {
            do {
                try await receiveAgentMessage(agent.id, text: text, messageID: message.clientMessageID, referencedProjectIDs: projectIDs)
            } catch {
                logger.error("[MobileSync] agent message failed: \(error.localizedDescription, privacy: .public)")
            }
            await sendMobileSnapshot(toHex: fromHex, activeSessionID: sessionID)
            return
        }

        let window = WindowState()
        window.selectedProject = project
        window.currentSessionId = sessionID
        if sessionID.hasPrefix("pending-mobile-") {
            window.insertPendingPlaceholder(sessionID)
        }
        _ = await sendPrompt(text, displayText: text, deliverToActiveTurn: isAgentChat, referencedProjectIDs: projectIDs, in: window)
        await sendMobileSnapshot(toHex: fromHex, activeSessionID: window.currentSessionId)
    }

    func resolveMobileProjectMentions(_ localIDs: [UUID]?, cloudIDs: [String]?) -> [UUID] {
        var result = localIDs ?? []
        guard let cloudIDs, !cloudIDs.isEmpty else { return result }
        let cloud = Set(cloudIDs)
        var seen = Set(result)
        for project in projects where !project.isGlobalChat {
            guard let id = project.cloudId, cloud.contains(id), seen.insert(project.id).inserted else { continue }
            result.append(project.id)
        }
        return result
    }

    func handleMobileQueueAction(_ payload: QueueMessageActionPayload) async {
        let sessionID = resolveCurrentSessionId(payload.sessionID)
        guard !stateForSession(sessionID).queueDispatchInProgress,
              let target = threadStore.loadQueue(sessionKey: sessionID).first(where: { $0.id == payload.queuedMessageID }),
              // Assigned work runs as its own turn, in the agent's words.
              !target.requiresSeparateTurn else { return }
        if let text = payload.text {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            threadStore.editQueued(id: target.id, text: text)
            for window in registeredWindows() {
                if window.currentSessionId == sessionID,
                   let index = window.messageQueue.firstIndex(where: { $0.id == target.id }) {
                    window.messageQueue[index].text = text
                }
                if let index = window.draftQueues[sessionID]?.firstIndex(where: { $0.id == target.id }) {
                    window.draftQueues[sessionID]?[index].text = text
                }
            }
        } else {
            guard let summary = allSessionSummaries.first(where: { $0.id == sessionID }),
                  let project = sessionProject(id: summary.projectId) else { return }
            let provider = sessionStates[sessionID]?.agentProvider ?? summary.agentProvider ?? selectedAgentProvider
            if payload.interrupt == true, provider == .acp {
                let window = WindowState()
                window.currentSessionId = sessionID
                window.selectedProject = project
                _ = await interruptACPAndSend([target], in: window)
            } else if payload.interrupt != true {
                _ = await steerQueuedMessages(
                    [target], sessionID: sessionID, projectID: project.id, fallbackProvider: provider
                )
            }
        }
        broadcastMobileSessionStatus(sessionID: sessionID)
    }

    func handleMobileRemoveQueuedMessage(_ payload: RemoveQueuedMessagePayload) {
        guard !stateForSession(resolveCurrentSessionId(payload.sessionID)).queueDispatchInProgress else { return }
        threadStore.removeQueued(id: payload.queuedMessageID)
        evictFromWindowQueueMirrors(sessionID: payload.sessionID, queuedID: payload.queuedMessageID)
        queuedAssignmentRemoved(payload.queuedMessageID)
        broadcastMobileSessionStatus(sessionID: payload.sessionID)
    }

    /// Flushes the next queued message from threadStore as a new user turn.
    /// AppState is the single auto-flush authority — both macOS-side and
    /// mobile-side queued items are flushed here, so the two flows never
    /// race on duplicate sends. Triggered at the tail of `finalizeStreamSession`.
    ///
    /// Any macOS window currently viewing the session keeps a mirror copy of
    /// the queue in `window.messageQueue`; clear the popped entry from those
    /// mirrors so the UI doesn't show a stale queued row.
    func flushNextQueuedMessageIfNeeded(sessionID: String) async {
        let state = stateForSession(sessionID)
        guard !state.isStreaming else { return }
        if state.queueDispatchInProgress {
            updateState(sessionID) { $0.queueFlushDeferred = true }
            return
        }
        let queue = threadStore.loadQueue(sessionKey: sessionID)
        guard let next = queue.first else { return }
        // A report stays in FIFO order until direct chat has had its turn.
        if next.reportedJobIDs != nil, hasPendingAgentChat(in: sessionID) { return }
        // Agent conversations live in virtual projects; the phone queues into them too.
        guard let summary = allSessionSummaries.first(where: { $0.id == sessionID }),
              let project = sessionProject(id: summary.projectId)
        else { return }

        updateState(sessionID) { $0.queueDispatchInProgress = true }
        defer { endQueueDispatch(sessionID: sessionID) }
        threadStore.removeQueued(id: next.id)
        evictFromWindowQueueMirrors(sessionID: sessionID, queuedID: next.id)
        broadcastMobileSessionStatus(sessionID: sessionID)

        if next.assignmentJobID != nil, await !prepareQueuedAssignment(next) {
            // Cancelled while it waited; the thread moves on.
            updateState(sessionID) { $0.queueFlushDeferred = true }
            return
        }
        if next.reportedJobIDs != nil { agentReportTurns.insert(next.id) }

        // Older versions queued voice turns alongside text messages.
        if next.voiceProvider != nil {
            recordStreamCompletion(streamId: next.id, sessionId: sessionID, assistantText: "",
                                   error: "The voice call has ended.")
            updateState(sessionID) { $0.queueFlushDeferred = true }
            return
        }

        let window = WindowState()
        window.selectedProject = project
        window.currentSessionId = sessionID
        let (attachments, temporaryPaths) = AttachmentFactory.resolvingClipboardImages(next.attachments)
        let reportReplyID = next.reportedJobIDs != nil
            ? AgentJob.Report.deterministicReplyMessageID(for: next.id)
            : nil
        _ = await sendPrompt(
            buildPromptWithAttachments(next.text, attachments: attachments),
            displayText: next.text,
            attachments: attachments, messageID: next.id,
            skipAppendingUserMessage: next.reportedJobIDs != nil, tempFilePaths: temporaryPaths,
            streamId: next.id,
            referencedProjectIDs: next.referencedProjectIDs,
            assistantMessageID: reportReplyID,
            in: window
        )
    }

    /// Mirror of `enqueueMessage` for queue items appended by AppState itself
    /// (e.g. when a mobile-sent message arrives while the session is streaming).
    /// Every desktop window currently viewing the session keeps an in-memory
    /// copy in `messageQueue` and `draftQueues[sessionID]`; push the new entry
    /// into those mirrors so the chat UI shows the queued row immediately,
    /// matching the macOS enqueue path.
    func appendToWindowQueueMirrors(sessionID: String, message: QueuedMessage) {
        for window in registeredWindows() where window.currentSessionId == sessionID {
            if !window.messageQueue.contains(where: { $0.id == message.id }) {
                window.messageQueue.append(message)
            }
            var mirror = window.draftQueues[sessionID] ?? []
            if !mirror.contains(where: { $0.id == message.id }) {
                mirror.append(message)
            }
            window.draftQueues[sessionID] = mirror
        }
    }

    /// macOS windows hold an in-memory mirror of the queue in `messageQueue` and
    /// in `draftQueues[sessionID]`. When AppState pops an entry from threadStore
    /// (auto-flush or remote remove), drop it from every registered window so
    /// the UI doesn't show a phantom queued row.
    func evictFromWindowQueueMirrors(sessionID: String, queuedID: UUID) {
        // Windows opened later start from this launch-time copy.
        persistedQueues[sessionID]?.removeAll { $0.id == queuedID }
        for window in registeredWindows() {
            if window.currentSessionId == sessionID {
                window.messageQueue.removeAll { $0.id == queuedID }
            }
            // Inactive threads also retain a queue that is restored on navigation.
            if var mirror = window.draftQueues[sessionID] {
                mirror.removeAll { $0.id == queuedID }
                if mirror.isEmpty {
                    window.draftQueues.removeValue(forKey: sessionID)
                } else {
                    window.draftQueues[sessionID] = mirror
                }
            }
        }
    }

    func createMobilePlaceholderSession(project: Project, requestID: UUID) -> String {
        let sessionID = "pending-mobile-\(requestID.uuidString)"
        if allSessionSummaries.contains(where: { $0.id == sessionID }) {
            return sessionID
        }

        let selection = defaultModelSelection(for: project)
        let session = ChatSession(
            id: sessionID,
            projectId: project.id,
            title: ChatSession.defaultTitle,
            agentProvider: selection.provider,
            model: selection.model,
            origin: selection.provider.defaultSessionOrigin
        )
        allSessionSummaries.insert(session.summary, at: 0)
        threadStore.upsert(session.summary)
        publishThreadCreated(session.summary)
        updateState(sessionID) { state in
            state.agentProvider = selection.provider
            state.model = selection.model
        }
        return sessionID
    }

    func updateMobilePlaceholderTitleIfNeeded(sessionID: String, firstUserMessage: String) {
        guard let index = allSessionSummaries.firstIndex(where: { $0.id == sessionID }) else { return }
        let current = allSessionSummaries[index]
        guard current.title == ChatSession.defaultTitle || current.title.isEmpty else { return }
        allSessionSummaries[index].title = ChatSession.placeholderTitle(from: firstUserMessage)
        allSessionSummaries[index].updatedAt = Date()
        threadStore.upsert(allSessionSummaries[index])
    }

}
