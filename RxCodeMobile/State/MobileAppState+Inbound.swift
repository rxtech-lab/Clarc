import Foundation
import Combine
import CryptoKit
import RxCodeCore
import RxCodeChatKit
import RxCodeSync
import SwiftUI
import UIKit
import os.log
#if DEBUG
import QuartzCore
#endif
extension MobileAppState {
    // MARK: - Inbound events

    func handle(_ event: RelayClient.Event) {
        switch event {
        case .stateChanged(let state):
            logger.info("[Relay] connection state changed: \(String(describing: state), privacy: .public) relay=\(self.relayURL.absoluteString, privacy: .public) desktopKey=\(String(self.pairedDesktopPubkey.prefix(12)), privacy: .public)")
            let previous = connectionState
            if previous != state { connectionState = state }
            triggerConnectionFeedback(from: previous, to: state)
            switch state {
            case .connected:
                voicePush.refresh(self)
                MobileCallCoordinator.shared.reconcile()
                if isPaired { Task { await self.requestSnapshot(reason: "relay_connected") } }
            case .connecting:
                // Transient: keep showing the last snapshot while the socket
                // comes back; a failed attempt reports `.reconnecting`.
                break
            case .disconnected where relaySuspendedForBackground:
                // We stopped the relay ourselves on backgrounding.
                break
            case .disconnected, .reconnecting:
                MobileCallCoordinator.shared.lostConnection()
                if !desktopTaskUnavailable {
                    logger.warning("[MobileSync] desktop marked unavailable: relay state=\(String(describing: state), privacy: .public) previous=\(String(describing: previous), privacy: .public)")
                }
                desktopTaskUnavailable = true
            }
        case .deliveryFailed(let toHex):
            if MobileCallCoordinator.shared.current?.host == toHex { MobileCallCoordinator.shared.lostConnection() }
            if toHex == pairedDesktopPubkey {
                if !desktopTaskUnavailable {
                    logger.warning("[MobileSync] desktop marked unavailable: relay could not deliver to active desktop")
                }
                desktopTaskUnavailable = true
            }
            logger.warning("[Relay] delivery failed to desktopKey=\(String(toHex.prefix(12)), privacy: .public)")
        case .inbound(let inbound):
            handleInbound(inbound)
        case .pathChanged(let peerHex, let path, let rttMillis):
            // No entry means the relay (see `activeConnectionRoute`), so a relay
            // report after `resetConnectionPaths()` is not a path switch.
            let previousPath = activePathByDesktop[peerHex] ?? .relay
            logger.info("[Direct] active path for desktopKey=\(String(peerHex.prefix(12)), privacy: .public) is now \(String(describing: path), privacy: .public) previous=\(String(describing: previousPath), privacy: .public)")
            if previousPath != path { activePathByDesktop[peerHex] = path }
            if directRTTByDesktop[peerHex] != rttMillis { directRTTByDesktop[peerHex] = rttMillis }
            if previousPath != path, MobileCallCoordinator.shared.current?.host == peerHex {
                MobileCallCoordinator.shared.lostConnection()
                MobileCallCoordinator.shared.reconcile()
            }
            // Re-sync only on a real path switch: data in flight on the old
            // path may have been lost.
            if peerHex == pairedDesktopPubkey, previousPath != path, !relaySuspendedForBackground {
                Task { await self.requestSnapshot(reason: "connection_path_changed") }
            }
        }
    }

    func handleInbound(_ inbound: RelayClient.Inbound) {
        switch inbound.payload {
        case .pairAck(let ack):
            pairingTimeoutTask?.cancel()
            pairingTimeoutTask = nil
            if ack.accepted {
                upsertPairedDesktop(
                    PairedDesktop(
                        pubkeyHex: inbound.fromHex,
                        displayName: ack.desktopName,
                        pairedAt: .now,
                        lastSeen: .now,
                        relayURL: relayURL.absoluteString
                    )
                )
                setActiveDesktop(pubkeyHex: inbound.fromHex)
                pairingStatus = .idle
                voicePush.refresh(self)
                logger.info("[Pairing] accepted desktop=\(ack.desktopName, privacy: .public) desktopKey=\(String(inbound.fromHex.prefix(12)), privacy: .public) mobileKey=\(String(self.identity.publicKeyHex.prefix(12)), privacy: .public) relay=\(self.relayURL.absoluteString, privacy: .public)")
                MobileHaptics.connected()
                savePairedDesktops()
                Task {
                    await self.requestSnapshot()
                    await self.reportAPNsTokenIfPending()
                }
            } else {
                failPairing(String(localized: "Your Mac declined the pairing request."))
            }
        case .unpair:
            // The unpair arrived over the relay this client is currently connected
            // to, so it targets the pairing for that specific relay. Matching by
            // pubkey alone would remove an entry for the same Mac on a *different*
            // relay (see `PairedDesktop.matchForUnpair`).
            guard let desktop = PairedDesktop.matchForUnpair(
                in: pairedDesktops,
                fromHex: inbound.fromHex,
                currentRelay: relayURL.absoluteString
            ) else { return }
            Task { await self.removePairedDesktopAfterRemoteUnpair(desktop) }
        case .voiceCall(let control):
            MobileCallCoordinator.shared.receive(control, from: inbound.fromHex)
        case .voiceCallMedia(let media):
            MobileCallCoordinator.shared.receive(media, from: inbound.fromHex)
        case .snapshot(let snap):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "snapshot") else { return }
            // Drop out-of-order snapshots so a delayed older snapshot doesn't
            // overwrite a fresher one that already landed. The desktop stamps
            // `seq` monotonically per send; legacy desktops send `nil` and we
            // accept those unconditionally (no sequencing to enforce).
            if let incoming = snap.seq {
                if let applied = lastAppliedSnapshotSeq, incoming <= applied {
                    logger.warning("[MobileSync] dropped stale snapshot seq=\(incoming, privacy: .public) lastApplied=\(applied, privacy: .public) from desktopKey=\(String(inbound.fromHex.prefix(12)), privacy: .public)")
                    return
                }
                lastAppliedSnapshotSeq = incoming
            }
            if let id = activePairedDesktop?.id, let index = pairedDesktops.firstIndex(where: { $0.id == id }),
               pairedDesktops[index].voiceCalls != snap.voiceCalls {
                pairedDesktops[index].voiceCalls = snap.voiceCalls
                savePairedDesktops()
                voicePush.refresh(self)
            }
            MobileCallCoordinator.shared.hostReachable(inbound.fromHex)
            let profileProjectCount = snap.runProfiles?.count ?? 0
            let profileTotal = snap.runProfiles?.reduce(0) { $0 + $1.profiles.count } ?? 0
            logger.info("[MobileSync] applying snapshot seq=\(snap.seq ?? 0, privacy: .public) projects=\(snap.projects.count, privacy: .public) sessions=\(snap.sessions.count, privacy: .public) runProfileProjects=\(profileProjectCount, privacy: .public) runProfileTotal=\(profileTotal, privacy: .public) runTasks=\(snap.runTasks?.count ?? 0, privacy: .public) from desktopKey=\(String(inbound.fromHex.prefix(12)), privacy: .public)")
            // Every @Published write re-renders all views observing this
            // object, so only write values the snapshot actually changed.
            let applyStart = Date()
            let previousWidgetJobCount = sessions.count(where: \.isStreaming)
            var changedFields: [String] = []
            func apply<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<MobileAppState, T>, _ value: T, _ name: String) {
                guard self[keyPath: keyPath] != value else { return }
                self[keyPath: keyPath] = value
                changedFields.append(name)
            }
            apply(\.projects, snap.projects, "projects")
            apply(\.sessions, snap.sessions, "sessions")
            apply(\.branchBriefings, snap.branchBriefings ?? [], "branchBriefings")
            apply(\.briefingPlans, snap.briefingPlans ?? [], "briefingPlans")
            apply(\.briefingDocuments, snap.briefingDocuments ?? [], "briefingDocuments")
            apply(\.usageDashboard, snap.usageDashboard ?? UsageDashboard(), "usageDashboard")
            apply(\.threadSummaries, snap.threadSummaries ?? [], "threadSummaries")
            apply(\.ciStatusByProject, Dictionary(uniqueKeysWithValues: (snap.ciStatuses ?? []).map { ($0.projectId, $0.status) }), "ciStatuses")
            apply(\.desktopSettings, snap.settings, "settings")
            apply(\.desktopUsage, snap.usage, "usage")
            apply(\.desktopHostMetrics, snap.hostMetrics, "hostMetrics")
            apply(\.desktopWebProxy, snap.webProxy, "webProxy")
            if let webProxy = snap.webProxy {
                logger.info("[WebBrowserSync] snapshot web proxy host=\(webProxy.host, privacy: .public) port=\(webProxy.port, privacy: .public)")
            } else {
                logger.warning("[WebBrowserSync] snapshot missing web proxy info")
            }
            if let runProfiles = snap.runProfiles {
                apply(\.runProfilesByProject, Dictionary(
                    uniqueKeysWithValues: runProfiles.map { ($0.projectId, $0.profiles) }
                ), "runProfiles")
            }
            if let tasks = snap.runTasks {
                apply(\.runTasks, tasks.sorted { $0.startedAt > $1.startedAt }, "runTasks")
            }
            if let branches = snap.projectBranches {
                apply(\.projectBranches, Dictionary(uniqueKeysWithValues: branches.map { ($0.projectId, $0.currentBranch) }), "projectBranches")
                apply(\.availableBranchesByProject, Dictionary(
                    uniqueKeysWithValues: branches.compactMap { info -> (UUID, [String])? in
                        guard let list = info.availableBranches else { return nil }
                        return (info.projectId, list)
                    }
                ), "availableBranches")
                apply(\.projectDirtyByProject, Dictionary(
                    uniqueKeysWithValues: branches.compactMap { info -> (UUID, Bool)? in
                        guard let dirty = info.hasUncommittedChanges else { return nil }
                        return (info.projectId, dirty)
                    }
                ), "projectDirty")
            }
            if let active = snap.activeSessionID {
                if let messages = snap.activeSessionMessages {
                    // Open chats merge the refreshed page with their local
                    // history. Unopened threads may have a live update already,
                    // so an empty snapshot must also leave their messages intact.
                    let existing = messagesBySession[active]?.count ?? 0
                    if restoredThreadHistories.contains(active) {
                        applyThreadHistoryPage(messages, hasMore: snap.activeSessionHasMore == true,
                                               session: active, agentRelayRevision: snap.agentRelayRevision)
                    } else if !messages.isEmpty || existing == 0 {
                        if messagesBySession[active] != messages {
                            messagesBySession[active] = messages
                            changedFields.append("activeSessionMessages")
                        }
                        if snap.activeSessionHasMore == true {
                            if !sessionsWithMoreMessages.contains(active) { sessionsWithMoreMessages.insert(active) }
                        } else if sessionsWithMoreMessages.contains(active) {
                            sessionsWithMoreMessages.remove(active)
                        }
                        if loadingMoreSessions.contains(active) { loadingMoreSessions.remove(active) }
                    } else {
                        logger.warning("[MobileSync] refused to overwrite \(existing) messages with empty page for session=\(active, privacy: .public)")
                    }
                }
                if let deletions = snap.activeSessionAgentMessageDeletions {
                    applyAgentMessageDeletions(deletions, session: active)
                }
                // A nil page acknowledges an unavailable transcript. Only a
                // successful page (including []) establishes a history cache.
                finishLoadingThreadMessages(for: active)
                // The snapshot's activeSessionID is metadata that labels the
                // carried activeSessionMessages — it must not be treated as a
                // navigation command. Only adopt it when our local selection
                // is the optimistic draft id produced by startNewSession and
                // we're waiting for the desktop to assign a real id; otherwise
                // a reconnect-driven snapshot would yank the user out of the
                // thread they're currently reading.
                if snap.activeSessionMessages != nil, let current = activeSessionID, MobileDraftSessionID.isDraft(current) {
                    activeSessionID = active
                }
            }
            if desktopTaskUnavailable {
                logger.info("[MobileSync] desktop available again after snapshot")
                desktopTaskUnavailable = false
            }
            if !hasReceivedInitialSnapshot { hasReceivedInitialSnapshot = true }
            if isResumingFromBackground, !relaySuspendedForBackground {
                logger.info("[MobileSync] fresh snapshot after foreground resume; workspace is live again")
                isResumingFromBackground = false
            }
            if !cachedDesktopTaskProjects.isEmpty { cachedDesktopTaskProjects = [] }
            let applyMillis = Int(Date().timeIntervalSince(applyStart) * 1000)
            logger.info("PERFORMANCE: [MobileSync] applied snapshot seq=\(snap.seq ?? 0, privacy: .public) in \(applyMillis, privacy: .public)ms changed=[\(changedFields.joined(separator: ","), privacy: .public)]")
            if !changedFields.isEmpty {
                scheduleTaskCacheSave()
            }
            // Host metrics and transcript snapshots arrive during scrolling.
            // Only widget inputs justify synchronous App Group writes/reloads.
            if changedFields.contains("usageDashboard")
                || changedFields.contains("usage")
                || sessions.count(where: \.isStreaming) != previousWidgetJobCount {
                refreshWidgetData()
            }
        case .moreMessages(let page):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "more_messages") else { return }
            applyMoreMessages(page)
        case .sessionUpdate(let update):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "session_update") else { return }
            #if DEBUG
            let updateStart = CACurrentMediaTime()
            defer {
                let phase = activeSessionID == update.sessionID ? "session_update_active" : "session_update_background"
                MobileChatPerformanceDiagnostics.record(phase, since: updateStart,
                    messages: messagesBySession[update.sessionID]?.count ?? 0)
            }
            #endif
            let previousJobCount = sessions.count(where: \.isStreaming)
            applySessionUpdate(update)
            // Chat tokens do not affect widget content. Saving every token
            // writes App Group defaults and requests WidgetKit timeline reloads
            // on the main actor while the user is scrolling the transcript.
            if sessions.count(where: \.isStreaming) != previousJobCount {
                refreshWidgetData()
            }
        case .permissionRequest(let req):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "permission_request") else { return }
            pendingPermission = req
            MobileHaptics.attentionNeeded()
        case .questionQueue(let queue):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "question_queue") else { return }
            let grew = queue.questions.count > pendingQuestions.count
            pendingQuestions = queue.questions
            if grew { MobileHaptics.attentionNeeded() }
        case .confirmationQueue(let queue):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "confirmation_queue") else { return }
            let known = Set(pendingConfirmations.map(\.id))
            pendingConfirmations = queue.confirmations
            if queue.confirmations.contains(where: { !known.contains($0.id) }) {
                MobileHaptics.attentionNeeded()
            }
        case .notification:
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "notification") else { return }
            // Foreground notifications arriving over WS — iOS won't show a
            // banner automatically; UI surfaces these in a toast/badge.
            break
        case .searchResults(let results):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "search_results") else { return }
            guard let pending = pendingSearchID, results.clientRequestID == pending else { return }
            searchProjectIDs = results.projectIDs
            searchThreadHits = results.threadHits
            searchDocHits = results.docHits ?? []
            isSearching = false
        case .threadChangesResult(let result):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "thread_changes_result") else { return }
            guard let pending = pendingThreadChangesID, result.clientRequestID == pending else { return }
            pendingThreadChangesID = nil
            isLoadingThreadChanges = false
            threadChanges = result
        case .remoteFileResult(let result):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "remote_file_result") else { return }
            guard let pending = pendingRemoteFileID, result.clientRequestID == pending else { return }
            pendingRemoteFileID = nil
            isLoadingRemoteFile = false
            remoteFileResult = result
        case .briefingContentResult(let result):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "briefing_content_result") else { return }
            guard pendingBriefingContentID == result.clientRequestID else { return }
            if let path = result.assetPath, result.ok {
                guard let encoded = result.assetBase64,
                      let data = Data(base64Encoded: encoded),
                      let offset = result.assetOffset,
                      let total = result.assetTotalBytes,
                      offset == briefingAssetBytesReceived,
                      total >= 0,
                      Int64(data.count) <= total - offset,
                      (data.count > 0 || offset == total),
                      let handle = briefingAssetWriteHandle else {
                    pendingBriefingContentID = nil
                    isLoadingBriefingContent = false
                    briefingAssetWriteHandle?.closeFile()
                    briefingAssetWriteHandle = nil
                    briefingContentResult = BriefingContentResultPayload(
                        clientRequestID: result.clientRequestID, briefingID: result.briefingID,
                        assetPath: path, ok: false, errorMessage: "The file transfer was incomplete."
                    )
                    return
                }
                do {
                    try handle.write(contentsOf: data)
                    briefingAssetBytesReceived += Int64(data.count)
                } catch {
                    pendingBriefingContentID = nil
                    isLoadingBriefingContent = false
                    briefingAssetWriteHandle?.closeFile()
                    briefingAssetWriteHandle = nil
                    briefingContentResult = BriefingContentResultPayload(
                        clientRequestID: result.clientRequestID, briefingID: result.briefingID,
                        assetPath: path, ok: false, errorMessage: error.localizedDescription
                    )
                    return
                }
                if briefingAssetBytesReceived < total {
                    let nextOffset = briefingAssetBytesReceived
                    Task { await self.requestNextBriefingAssetChunk(
                        id: result.briefingID, path: path, offset: nextOffset,
                        requestID: result.clientRequestID
                    ) }
                    return
                }
                handle.closeFile()
                briefingAssetWriteHandle = nil
                briefingAssetFileURL = briefingAssetPendingURL
            }
            pendingBriefingContentID = nil
            isLoadingBriefingContent = false
            if !result.ok {
                briefingAssetWriteHandle?.closeFile()
                briefingAssetWriteHandle = nil
            }
            briefingContentResult = result
        case .branchOpResult(let result):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "branch_op_result") else { return }
            inFlightBranchOps.remove(result.clientRequestID)
            if !result.ok {
                lastBranchOpError = result.errorMessage ?? String(localized: "Branch operation failed.")
            }
        case .folderTreeResult(let result):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "folder_tree_result") else { return }
            guard pendingFolderTreeRequestID == result.clientRequestID else { return }
            pendingFolderTreeRequestID = nil
            remoteFolderIsLoading = false
            if result.ok, let root = result.root {
                remoteFolderRoot = root
                remoteFolderError = nil
            } else {
                remoteFolderError = result.errorMessage ?? String(localized: "Failed to load folders.")
            }
        case .createProjectResult(let result):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "create_project_result") else { return }
            guard pendingCreateProjectRequestID == result.clientRequestID else { return }
            pendingCreateProjectRequestID = nil
            remoteProjectCreateInFlight = false
            if result.ok, let project = result.project {
                if !projects.contains(where: { $0.id == project.id }) {
                    projects.append(project)
                }
                lastCreatedProjectID = project.id
                remoteProjectCreateError = nil
                Task { await self.requestSnapshot() }
            } else {
                remoteProjectCreateError = result.errorMessage ?? String(localized: "Failed to add project.")
            }
        case .deleteProjectResult(let result):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "delete_project_result") else { return }
            guard pendingDeleteProjectRequestID == result.clientRequestID else { return }
            pendingDeleteProjectRequestID = nil
            if result.ok {
                // Already removed optimistically; ensure it's gone and reconcile.
                projects.removeAll { $0.id == result.projectID }
                sessions.removeAll { $0.projectId == result.projectID }
                remoteProjectDeleteError = nil
                Task { await self.requestSnapshot() }
            } else {
                remoteProjectDeleteError = result.errorMessage ?? String(localized: "Failed to delete project.")
                // Restore the project the desktop refused to delete.
                Task { await self.requestSnapshot() }
            }
        case .runProfileResult(let result):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "run_profile_result") else { return }
            logger.info("[RunProfiles] received result id=\(result.clientRequestID.uuidString, privacy: .public) ok=\(result.ok, privacy: .public) project=\(result.projectID.uuidString, privacy: .public) profiles=\(result.profiles?.count ?? 0, privacy: .public) task=\(result.task?.taskId.uuidString ?? "<nil>", privacy: .public) error=\(result.errorMessage ?? "<nil>", privacy: .public)")
            applyRunProfileResult(result)
        case .runTaskUpdate(let update):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "run_task_update") else { return }
            upsertRunTask(update.task)
        case .runnableDetectResult(let result):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "runnable_detect_result") else { return }
            applyRunnableDetectResult(result)
        case .skillCatalogResult(let result):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "skill_catalog_result") else { return }
            applySkillCatalogResult(result)
        case .skillMutationResult(let result):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "skill_mutation_result") else { return }
            applySkillMutationResult(result)
        case .skillSourceMutationResult(let result):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "skill_source_mutation_result") else { return }
            applySkillSourceMutationResult(result)
        case .acpRegistryResult(let result):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "acp_registry_result") else { return }
            applyACPRegistryResult(result)
        case .acpMutationResult(let result):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "acp_mutation_result") else { return }
            applyACPMutationResult(result)
        case .mcpConfigResult(let result):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "mcp_config_result") else { return }
            applyMCPConfigResult(result)
        case .mcpMutationResult(let result):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "mcp_mutation_result") else { return }
            applyMCPMutationResult(result)
        case .autopilotResult(let result):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "autopilot_result") else { return }
            if let continuation = pendingAutopilotRequests.removeValue(forKey: result.clientRequestID) {
                continuation.resume(returning: result)
            }
        case .taskBoardResult(let result):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "task_board_result") else { return }
            applyTaskBoardResult(result)
        case .agentHubUpdate(let update):
            guard isPaired, inbound.fromHex == pairedDesktopPubkey else { return }
            if let seq = update.seq, let previous = agentHubSequence, seq <= previous { return }
            agentHubSequence = update.seq
            if !receivedLiveAgentHub || agentHub != update.snapshot {
                for agent in update.snapshot.agents {
                    if let old = agentHub.agent(id: agent.id), let session = old.primarySessionId,
                       old.profile.lastMessageClearID != agent.profile.lastMessageClearID {
                        forgetThreadHistory(sessionID: session)
                    }
                }
                agentHub = update.snapshot
                agentHistoryCache.save(update.snapshot, peer: inbound.fromHex)
            }
            receivedLiveAgentHub = true
            synchronizePets(from: inbound.fromHex)
        case .agentResult(let result):
            guard isPaired, inbound.fromHex == pairedDesktopPubkey else { return }
            latestAgentResult = result
        case .screenShareState(let status):
            guard isPaired, inbound.fromHex == pairedDesktopPubkey else { return }
            agentScreen.receive(status, state: self)
        case .screenFrame(let frame):
            guard isPaired, inbound.fromHex == pairedDesktopPubkey else { return }
            agentScreen.receive(frame, state: self)
        case .taskBoardUpdate(let update):
            guard acceptsActiveDesktopPayload(from: inbound.fromHex, type: "task_board_update") else { return }
            storeTaskBoardSnapshot(update.snapshot, cloud: false)
        case .ping:
            guard pairedDesktops.contains(where: { $0.pubkeyHex == inbound.fromHex }) else { return }
            Task { try? await self.client.send(.pong(PongPayload()), toHex: inbound.fromHex) }
        default:
            break
        }
    }

    func refreshFromDesktop(reason: String) async {
        await requestSnapshot(reason: reason)
    }

    func requestSnapshot(reason: String = "manual") async {
        guard isPaired else {
            logger.info("[MobileSync] snapshot request skipped reason=\(reason, privacy: .public): mobile is not paired")
            return
        }
        // Coalesce bursts (relay reconnect + path change + view refreshes all
        // asking at once). The trailing request carries the latest
        // activeSessionID, so nothing a caller needed is lost.
        if let last = lastSnapshotRequestAt {
            let elapsed = Date().timeIntervalSince(last)
            if elapsed < Self.snapshotRequestCoalesceInterval {
                guard trailingSnapshotRequestTask == nil else {
                    logger.debug("[MobileSync] snapshot request coalesced reason=\(reason, privacy: .public) elapsed=\(Int(elapsed * 1000), privacy: .public)ms (trailing request already scheduled)")
                    return
                }
                let delay = Self.snapshotRequestCoalesceInterval - elapsed
                logger.info("[MobileSync] snapshot request deferred reason=\(reason, privacy: .public) by \(Int(delay * 1000), privacy: .public)ms")
                trailingSnapshotRequestTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
                    guard let self, !Task.isCancelled else { return }
                    self.trailingSnapshotRequestTask = nil
                    self.lastSnapshotRequestAt = nil
                    await self.requestSnapshot(reason: "\(reason)+coalesced")
                }
                return
            }
        }
        lastSnapshotRequestAt = Date()
        let snapshotSession = hasActiveAgentRelayReplay ? nil : activeSessionID
        let payload = RequestSnapshotPayload(activeSessionID: snapshotSession, voiceCalls: voicePush.capabilities(for: activePairedDesktop))
        do {
            try await client.send(.requestSnapshot(payload), toHex: pairedDesktopPubkey)
            logger.info("[MobileSync] requested snapshot reason=\(reason, privacy: .public) activeSession=\(snapshotSession ?? "<nil>", privacy: .public) desktopKey=\(String(self.pairedDesktopPubkey.prefix(12)), privacy: .public)")
        } catch {
            logger.error("[MobileSync] snapshot request failed reason=\(reason, privacy: .public) desktopKey=\(String(self.pairedDesktopPubkey.prefix(12)), privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    func failPairing(_ message: String) {
        pairingStatus = .failed(message)
        MobileHaptics.connectionError()
    }

    func triggerConnectionFeedback(
        from previous: RelayClient.ConnectionState,
        to next: RelayClient.ConnectionState
    ) {
        guard previous != next else { return }
        guard isPaired, pairingStatus != .inProgress else { return }

        switch next {
        case .connected:
            if case .reconnecting = previous {
                MobileHaptics.connected()
            }
        case .reconnecting:
            if previous == .connected {
                MobileHaptics.connectionError()
            }
        case .disconnected:
            if previous == .connected {
                MobileHaptics.connectionError()
            }
        case .connecting:
            break
        }
    }

    func reportAPNsTokenIfPending() async {
        guard !pairedDesktops.isEmpty else {
            logger.info("[APNs] token report pending: mobile is not paired")
            return
        }
        guard let tokenHex = apnsTokenHex else {
            logger.info("[APNs] token report pending: no APNs token yet")
            return
        }
        guard let env = apnsEnvironment else {
            logger.info("[APNs] token report pending: no APNs environment yet")
            return
        }
        let payload = APNsTokenPayload(tokenHex: tokenHex, environment: env)
        for desktop in pairedDesktops {
            do {
                try await client.send(.apnsToken(payload), toHex: desktop.pubkeyHex)
                logger.info("[APNs] token reported to desktop tokenPrefix=\(String(tokenHex.prefix(12)), privacy: .public) environment=\(env, privacy: .public) desktopKey=\(String(desktop.pubkeyHex.prefix(12)), privacy: .public) mobileKey=\(String(self.identity.publicKeyHex.prefix(12)), privacy: .public)")
            } catch {
                logger.error("[APNs] token report failed desktopKey=\(String(desktop.pubkeyHex.prefix(12)), privacy: .public) mobileKey=\(String(self.identity.publicKeyHex.prefix(12)), privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func applySettingsUpdateLocally(_ update: MobileSettingsUpdatePayload) {
        guard let current = desktopSettings else { return }
        // Optimistically reflect a provider change, resolving its display name
        // from the synced options so the picker label updates immediately.
        let summarizationProvider = update.summarizationProvider ?? current.summarizationProvider
        let summarizationProviderDisplayName = update.summarizationProvider.flatMap { raw in
            current.availableSummarizationProviders?.first(where: { $0.id == raw })?.displayName
        } ?? current.summarizationProviderDisplayName
        desktopSettings = MobileSettingsSnapshot(
            selectedAgentProvider: update.selectedAgentProvider ?? current.selectedAgentProvider,
            selectedModel: update.selectedModel ?? current.selectedModel,
            selectedACPClientId: update.selectedACPClientId ?? current.selectedACPClientId,
            selectedEffort: update.selectedEffort ?? current.selectedEffort,
            permissionMode: update.permissionMode ?? current.permissionMode,
            summarizationProvider: summarizationProvider,
            summarizationProviderDisplayName: summarizationProviderDisplayName,
            openAISummarizationEndpoint: current.openAISummarizationEndpoint,
            openAISummarizationModel: update.openAISummarizationModel ?? current.openAISummarizationModel,
            notificationsEnabled: update.notificationsEnabled ?? current.notificationsEnabled,
            focusMode: update.focusMode ?? current.focusMode,
            autoArchiveEnabled: update.autoArchiveEnabled ?? current.autoArchiveEnabled,
            archiveRetentionDays: update.archiveRetentionDays ?? current.archiveRetentionDays,
            autoPreviewSettings: update.autoPreviewSettings ?? current.autoPreviewSettings,
            availableEfforts: current.availableEfforts,
            reasoningLevelsByModel: current.reasoningLevelsByModel,
            availableModels: current.availableModels,
            modelSections: current.modelSections,
            availableSummarizationProviders: current.availableSummarizationProviders,
            openAISummarizationModels: current.openAISummarizationModels
        )
    }
}
