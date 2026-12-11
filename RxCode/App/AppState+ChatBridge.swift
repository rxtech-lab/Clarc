import Foundation
import os
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

extension AppState {
    /// Configures a `ChatBridge`'s action handlers and starts an observation loop that keeps
    /// the bridge's state properties in sync with the underlying `sessionStates`.
    func setupChatBridge(_ bridge: ChatBridge, for window: WindowState) {
        registerLiveWindow(window)
        window.submitQuestionAnswersHandler = { [weak self, weak window] toolUseId, answers in
            guard let self, let window else { return }
            Task { await self.respondToAskUserQuestion(toolUseId: toolUseId, answers: answers, in: window) }
        }
        window.skipQuestionHandler = { [weak self, weak window] toolUseId in
            guard let self, let window else { return }
            Task { await self.skipAskUserQuestion(toolUseId: toolUseId, in: window) }
        }
        window.planDecisionHandler = { [weak self, weak window] toolUseId, action in
            guard let self, let window else { return }
            Task { await self.respondToPlanDecision(toolUseId: toolUseId, action: action, in: window) }
        }
        bridge.resolveVideoRules = { [weak self, weak window] settings, config in
            guard let self, let window,
                  let model = self.localModels.model(id: self.effectiveModelSelection(in: window).model),
                  model.isVideoModel else { return nil }
            return try await VideoModelAdapterHost.rules(for: model, settings: settings, modelConfig: config)
        }
        bridge.readVideoCheckpointFrameRate = { [weak self, weak window] in
            guard let self, let window,
                  let model = self.localModels.model(id: self.effectiveModelSelection(in: window).model),
                  model.isVideoModel else { return nil }
            let root = self.localModels.modelsRoot
            return await Task.detached(priority: .utility) {
                VideoModelAdapterHost.checkpointFrameRate(for: model, modelsRoot: root)
            }.value
        }
        bridge.mcpMentionNamesHandler = { [mcp] cwd in
            await mcp.mentionNames(projectPath: cwd)
        }
        bridge.projectMentionCandidatesHandler = { [weak self] in
            ProjectMentionCandidate.from(projects: self?.projects ?? [])
        }
        bridge.sendHandler = { [weak self, weak window] in
            guard let self, let window else { return }
            await self.send(in: window)
        }
        bridge.cancelStreamingHandler = { [weak self, weak window] in
            guard let self, let window else { return }
            await self.cancelStreaming(in: window)
        }
        bridge.resumeInterruptedTurnHandler = { [weak self, weak window] sessionID in
            guard let self, let window, window.currentSessionId == sessionID else { return }
            await self.resumeInterruptedTurn(in: window)
        }
        bridge.sendSlashCommandHandler = { [weak self, weak window] command in
            guard let self, let window else { return }
            await self.sendSlashCommand(command, in: window)
        }
        bridge.runTerminalCommandHandler = { [weak self, weak window] command in
            guard let self, let window else { return }
            await self.runTerminalCommand(command, in: window)
        }
        bridge.editAndResendHandler = { [weak self, weak window] messageId, newContent in
            guard let self, let window else { return }
            await self.editAndResend(messageId: messageId, newContent: newContent, in: window)
        }
        bridge.deleteGenerationHandler = { [weak self] sessionID, messageID in
            guard let self else { throw CocoaError(.userCancelled) }
            try await self.deleteGeneration(sessionID: sessionID, messageID: messageID)
        }
        bridge.generateStudioConfigHandler = { [weak self] modelID, previous in
            guard let self else { throw CocoaError(.userCancelled) }
            return try await self.generateStudioConfig(modelID: modelID, previous: previous)
        }
        bridge.fetchLocalModelFooterHandler = { [weak self, weak window] in
            guard let self, let window else { return ("", 0, false, false) }
            let modelID = self.effectiveModelSelection(in: window).model
            let state = await self.localModels.manager.footerState(modelID: modelID)
            return (modelID, state.cached, state.preparing, state.canRelease)
        }
        bridge.releaseLocalModelHandler = { [weak self] modelID in
            guard let self else { return false }
            return await self.localModels.manager.releaseIfAvailable(modelID: modelID)
        }
        bridge.fetchLocalResourcesHandler = { [weak self, weak window] in
            guard let self, let window,
                  let model = self.localModels.model(id: self.effectiveModelSelection(in: window).model) else { return (nil, nil, nil) }
            // Video, image and audio models run as a short-lived engine
            // process per generation; decision models use the server.
            if model.studioKind.isStudio, model.studioKind != .decision {
                return (StableDiffusionProcess.memoryFootprint(), nil, nil)
            }
            let usage = await self.localModels.manager.resourceUsage(modelID: model.id)
            return (usage.memory, usage.gpu,
                    usage.context ?? min(self.localModels.effectiveContextSize,
                                         model.contextLength ?? self.localModels.effectiveContextSize))
        }
        bridge.accountRateLimits = core.accountRateLimits
        bridge.fetchRateLimitHandler = { [weak self] provider in
            await self?.rateLimitUsage(for: provider)
        }
        bridge.refreshACPUsageHandler = { [weak self, weak window] forceRefresh in
            guard let self, let window else { return }
            let selection = self.effectiveModelSelection(in: window)
            if selection.provider == .antigravity {
                await self.refreshACPUsage(
                    for: selection.model,
                    clientID: Self.antigravityCanonicalClientID,
                    forceRefresh: forceRefresh
                )
                return
            }
            guard selection.provider == .acp else { return }
            let sessionClientID = self.streamState(in: window).acpClientId
            await self.refreshACPUsage(
                for: selection.model,
                clientID: sessionClientID,
                forceRefresh: forceRefresh
            )
        }
        bridge.setSessionProviderHandler = { [weak self, weak window] provider in
            guard let self, let window else { return }
            self.setSessionProvider(provider, in: window)
        }
        bridge.selectGoogleAntigravityHandler = { [weak self, weak window] in
            guard let self, let window else { return }
            self.selectGoogleAntigravity(in: window)
        }
        bridge.togglePlanModeHandler = { [weak self, weak window] in
            guard let self, let window else { return }
            self.toggleSessionPlanMode(in: window)
        }
        bridge.enqueueMessageHandler = { [weak self, weak window] text, attachments in
            guard let self, let window else { return }
            self.enqueueMessage(text: text, attachments: attachments, in: window)
        }
        bridge.removeQueuedMessageHandler = { [weak self, weak window] id in
            guard let self, let window else { return }
            self.removeQueuedMessage(id: id, in: window)
        }
        bridge.dequeueNextForFlushHandler = { [weak self, weak window] in
            guard let self, let window else { return nil }
            return self.dequeueNextForFlush(in: window)
        }
        bridge.sendQueuedNowHandler = { [weak self, weak window] id in
            guard let self, let window else { return }
            await self.sendQueuedNow(id: id, in: window)
        }
        bridge.sendAllQueuedAsOneHandler = { [weak self, weak window] in
            guard let self, let window else { return }
            await self.sendAllQueuedAsOne(in: window)
        }
        bridge.steerQueuedMessageHandler = { [weak self, weak window] id in
            guard let self, let window else { return false }
            return await self.steerQueuedMessage(id: id, in: window)
        }
        bridge.steerAllQueuedAsOneHandler = { [weak self, weak window] in
            guard let self, let window else { return false }
            return await self.steerAllQueuedAsOne(in: window)
        }

        bridge.computerUseDecisionHandler = { [weak self, weak window] request, decision in
            guard let self, let window else { return }
            await self.respondToPermission(request, decision: decision, in: window)
        }
        startBridgeObservation(bridge, for: window)
    }

    /// Runs a reactive observation loop: reads AppState + WindowState properties into the bridge,
    /// then re-registers after each change. Stops when the bridge or window is deallocated.
    func startBridgeObservation(_ bridge: ChatBridge, for window: WindowState) {
        weak var observedBridge = bridge
        weak var observedWindow = window
        // Streaming state and global settings are observed in separate loops so that frequent
        // streaming updates don't trigger settings re-pushes (and vice versa).
        func observeStream() {
            guard let bridge = observedBridge, let window = observedWindow else { return }
            withObservationTracking {
                let state = streamState(in: window)
                if bridge.messages.count != state.messages.count || bridge.isLoadingFromDisk != state.isLoadingFromDisk {
                    self.logger.info("[Bridge.observe] push sid=\(window.currentSessionId ?? "<nil>", privacy: .public) messages \(bridge.messages.count)→\(state.messages.count) loading \(bridge.isLoadingFromDisk)→\(state.isLoadingFromDisk) streaming=\(state.isStreaming)")
                }
                bridge.messages = state.messages
                let workingDirectory = (state.isStreaming ? state.activeStreamCwd : nil) ?? effectiveCwd(in: window)
                if bridge.workingDirectory != workingDirectory {
                    bridge.workingDirectory = workingDirectory
                }
                bridge.isStreaming = state.isStreaming
                bridge.isThinking = state.isThinking
                bridge.isLoadingFromDisk = state.isLoadingFromDisk
                if !state.isStreaming, !state.isLoadingFromDisk, let id = window.currentSessionId,
                   allSessionSummaries.first(where: { $0.id == id })?.hasUnfinishedTurn == true {
                    bridge.interruptedSessionID = id
                } else {
                    bridge.interruptedSessionID = nil
                }
                bridge.streamingStartDate = state.streamingStartDate
                bridge.liveOutputTokens = state.currentTurnOutputTokens
                bridge.lastTurnContextUsedPercentage = state.lastTurnContextUsedPercentage
                let selection = effectiveModelSelection(in: window)
                let provider = selection.provider
                let currentModel = selection.model
                bridge.agentProvider = provider
                if bridge.selectedModelID != currentModel {
                    bridge.selectedModelID = currentModel
                }
                let isAntigravity = provider == .antigravity || (provider == .acp && isAntigravitySelection(
                    model: currentModel,
                    clientID: state.acpClientId,
                    sessionIsAntigravity: state.acpIsAntigravity
                ))
                if bridge.isGoogleAntigravity != isAntigravity {
                    bridge.isGoogleAntigravity = isAntigravity
                }
                let hasAntigravity = antigravityInstalled
                if bridge.hasGoogleAntigravity != hasAntigravity {
                    bridge.hasGoogleAntigravity = hasAntigravity
                }
                let supportsACP = provider == .antigravity
                    ? antigravityInstalled
                    : (provider == .acp ? supportsACPUsage(for: currentModel, clientID: state.acpClientId) : false)
                if bridge.supportsACPUsage != supportsACP {
                    bridge.supportsACPUsage = supportsACP
                }
                let acpUsage = provider == .antigravity
                    ? googleAntigravityUsageSnapshot()
                    : (provider == .acp ? acpUsageSnapshot(for: currentModel, clientID: state.acpClientId) : nil)
                if bridge.acpUsageSnapshot != acpUsage {
                    bridge.acpUsageSnapshot = acpUsage
                }
                bridge.canSteer = self.canSteer(in: window)
                bridge.queueDispatchInProgress = state.queueDispatchInProgress
                bridge.modelDisplayName = modelDisplayName(for: currentModel, provider: provider, in: window)
                let studioKind = localStudioKind(currentModel, provider: provider)
                if bridge.studioKind != studioKind { bridge.studioKind = studioKind }
                let studioModelID = studioKind.isStudio ? currentModel : nil
                if bridge.studioModelID != studioModelID { bridge.studioModelID = studioModelID }
                let videoModel = studioKind == .video ? self.localModels.model(id: currentModel) : nil
                if bridge.videoModelDownloadedAt != videoModel?.downloadedAt {
                    bridge.videoModelDownloadedAt = videoModel?.downloadedAt
                }
                let requiresImage = videoModel?.huggingFaceMetadata?.pipelineTag == "image-to-video"
                if bridge.videoRequiresStartImage != requiresImage { bridge.videoRequiresStartImage = requiresImage }
                let advice = rateLimitAdvice(for: provider, model: currentModel)
                if bridge.rateLimitAdvice != advice {
                    bridge.rateLimitAdvice = advice
                }
                bridge.sessionStats = ChatSessionStats(
                    costUsd: state.costUsd,
                    inputTokens: state.inputTokens,
                    outputTokens: state.outputTokens,
                    cacheCreationTokens: state.cacheCreationTokens,
                    cacheReadTokens: state.cacheReadTokens,
                    durationMs: state.durationMs,
                    turns: state.turns
                )
                bridge.planDecisionSummaries = state.planDecisionSummaries
            } onChange: {
                Task { @MainActor in observeStream() }
            }
        }
        func observeSettings() {
            guard let bridge = observedBridge else { return }
            withObservationTracking {
                bridge.autoPreviewSettings = self.autoPreviewSettings
                bridge.appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
                bridge.claudeVersion = self.claudeVersion
                bridge.codexVersion = self.codexVersion
                bridge.antigravityVersion = self.antigravityVersion
            } onChange: {
                Task { @MainActor in observeSettings() }
            }
        }
        Task { @MainActor in observeStream() }
        Task { @MainActor in observeSettings() }
    }
}
