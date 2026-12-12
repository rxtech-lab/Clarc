import Foundation
import RxAgentManagement
import RxCodeChatKit
import RxCodeCore
import RxCodeSync

extension AppState {
    func sendAgentHub(to peer: String) async {
        guard agentHubLoaded, !mobileSyncObservers.isEmpty, MobileSyncService.shared.isPairedPeer(peer) else { return }
        let agents = agentProfiles.map { profile in
            let conversation = agentConversationSummary(profile)
            let look = PetController.shared.looks.looks.first { $0.id == profile.petLookId }
            return AgentHubAgent(profile: profile, modelLabel: resolvedAgentConfig(profile).model ?? "Workspace Default",
                primarySessionId: conversation?.id, lastActivityAt: conversation?.updatedAt,
                isStreaming: conversation.flatMap { sessionStates[$0.id]?.isStreaming } ?? false,
                avatarPNG: PetController.shared.looks.thumbnail(for: profile.petLookId),
                petSpritePNG: PetController.shared.looks.mobileSprite(for: profile.petLookId),
                petActivity: profile.petLookId == nil ? nil : agentActivitySnapshot(profile.id),
                petModelID: look?.live2DFolder == nil ? nil : look?.id,
                petReaction: look.flatMap { PetController.shared.reaction(for: profile, look: $0) },
                petCustomPoses: look?.customPoses,
                isUsingComputer: agentComputerUseActivity[profile.id] != nil,
                capacities: AgentCapacity.localDefaults.filter {
                    switch $0 {
                    case .remoteDesktop: agentRemoteAccess.allowsViewing
                    case .messages: !profile.phoneMessages.isEmpty
                    default: true
                    }
                }.map(\.rawValue))
        }
        let relayAccountID = agentRelayClient(for: peer) == nil ? nil : agentRelayAccountID
        publishAgentRelayRecovery(to: peer, sessions: agents.compactMap(\.primarySessionId), accountID: relayAccountID)
        var hub = AgentHubSnapshot(workspaceID: activeWorkspace.id, agents: agents, memory: agentMemoryNotes,
            jobs: agentJobs.filter { $0.projectGroupID == nil }.map { $0.syncCopy(presentation: $0.isAssignment ? assignmentPresentation($0) : nil) },
            schedules: scheduledTasks.filter { $0.agentId != nil && $0.assignmentId == nil }, remoteAccess: agentRemoteAccess,
            canCaptureScreen: ComputerControl.hasScreenRecordingAccess, canControlInput: ComputerControl.hasAccessibilityAccess(),
            hooks: agentHookCatalog, recognizesRepeatedMessages: true,
            supportsAgentRelay: relayAccountID != nil,
            agentRelayAccountTag: relayAccountID.map(AgentRelayAccount.tag(for:)))
        hub.projectGroups = localGroups
        hub.groupContacts = groupContacts
        MobileSyncService.shared.agentHubSyncSeq &+= 1
        await MobileSyncService.shared.send(.agentHubUpdate(.init(snapshot: hub, seq: MobileSyncService.shared.agentHubSyncSeq)), toHex: peer)
    }

    func scheduleAgentHubBroadcast() {
        guard agentHubBroadcastTask == nil, !mobileSyncObservers.isEmpty else { return }
        agentHubBroadcastTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            agentHubBroadcastTask = nil
            for device in MobileSyncService.shared.pairedDevices { await sendAgentHub(to: device.pubkeyHex) }
        }
    }

    func handleAgentPayload(_ payload: RxCodeSync.Payload, from peer: String) async {
        guard !mobileSyncObservers.isEmpty, MobileSyncService.shared.isPairedPeer(peer) else { return }
        switch payload {
        case .screenShareRequest(let request): await screenShareService.handle(request, from: peer)
        case .screenFrameAck(let ack): screenShareService.acknowledge(ack, from: peer)
        case .remoteInput(let event): screenShareService.input(event, from: peer)
        case .agentRequest(let request):
            if request.operation == .refresh { await sendAgentHub(to: peer); return }
            let result: AgentResultPayload
            do {
                if request.operation == .avatarStudio {
                    result = try await handleAvatarStudio(request, from: peer)
                } else {
                    result = try await performPhoneAgentRequest(request)
                }
            } catch {
                result = .init(clientRequestID: request.clientRequestID, ok: false, error: error.localizedDescription, agentID: request.agentID)
            }
            guard MobileSyncService.shared.isPairedPeer(peer) else { return }
            if request.operation == .startThreadWithAttachments, let sessionID = result.sessionID {
                await sendMobileSnapshot(toHex: peer, activeSessionID: sessionID)
            }
            await MobileSyncService.shared.send(.agentResult(result), toHex: peer)
            let skipsHubBroadcast: Set<AgentRequestPayload.Operation> = [
                .avatarStudio,
                .groupDirectory,
                .fetchChatImage,
                .fetchPetModel,
                .deleteMessage,
                .attachmentService,
                .memoryListScopes,
                .memoryListCollections,
                .memoryListDocuments,
                .memoryReadGraph,
                .memoryApplyGraph,
            ]
            if !skipsHubBroadcast.contains(request.operation) { await sendAgentHub(to: peer) }
        default: break
        }
    }

    /// Applies one agent change or message from a paired phone.
    func performPhoneAgentRequest(_ request: AgentRequestPayload) async throws -> AgentResultPayload {
        switch request.operation {
        case .groupDirectory:
            var result = AgentResultPayload(clientRequestID: request.clientRequestID, ok: true)
            result.members = localGroupMembers
            result.groups = localGroups
            if request.text != "local" {
                result.members = localGroupMembers + groupContacts
                result.groups = localGroups + (await authorizedCloudGroups())
            }
            return result
        case .projectGroup:
            guard let command = request.groupCommand else { throw GroupFailure("Update RxCode to use groups.") }
            try await performGroupCommand(command)
            return .init(clientRequestID: request.clientRequestID, ok: true)
        case .createAgent:
            guard let profile = request.agent, agentProfile(id: profile.id) == nil else {
                throw AgentHubError.sendFailed(String(localized: "The phone sent an invalid agent."))
            }
            guard !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentHubError.sendFailed(String(localized: "Give the agent a name."))
            }
            var agent = profile
            // A phone's copy can't carry the Mac's conversation links.
            agent.primarySessionId = nil
            agent.phoneMessages = []
            agent.lastMessageClearID = nil
            agent.createdAt = .now
            let saved = upsertAgent(agent)
            return .init(clientRequestID: request.clientRequestID, ok: true, agentID: saved.id)
        case .updateAgent:
            guard let profile = request.agent, agentProfile(id: profile.id) != nil else { throw AgentHubError.unknownAgent }
            guard !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentHubError.sendFailed(String(localized: "Give the agent a name."))
            }
            var edited = profile
            // The helper model is chosen on the Mac; an older phone doesn't send it.
            edited.helperAgent = agentProfile(id: profile.id)?.helperAgent
            if edited.fallbackModels == nil { edited.fallbackModels = agentProfile(id: profile.id)?.fallbackModels }
            let saved = upsertAgent(edited)
            return .init(clientRequestID: request.clientRequestID, ok: true, agentID: saved.id)
        case .clearMessages:
            guard let id = request.agentID else { throw AgentHubError.unknownAgent }
            try await clearAgentMessages(id, requestID: request.clientRequestID, previousClearID: request.previousMessageClearID)
            return .init(clientRequestID: request.clientRequestID, ok: true, agentID: id)
        case .deleteMessage:
            guard let deletion = request.messageDeletion, let sessionID = request.messageSessionID else {
                throw AgentHubError.sendFailed(String(localized: "This message is unavailable."))
            }
            let resolvedID = try await deleteAgentConversationMessage(deletion, in: sessionID)
            return .init(clientRequestID: request.clientRequestID, ok: true, sessionID: resolvedID)
        case .deleteAgent:
            guard let id = request.agentID, agentProfile(id: id) != nil else { throw AgentHubError.unknownAgent }
            await deleteAgent(id: id)
            return .init(clientRequestID: request.clientRequestID, ok: true, agentID: id)
        case .sendMessage:
            guard let id = request.agentID, agentProfile(id: id) != nil else { throw AgentHubError.unknownAgent }
            let projectIDs = resolveMobileProjectMentions(request.referencedProjectIDs, cloudIDs: request.referencedCloudProjectIDs)
            let session = try await sendMessageToAgent(id, text: request.text ?? "", messageID: request.clientRequestID, referencedProjectIDs: projectIDs)
            var result = AgentResultPayload(clientRequestID: request.clientRequestID, ok: true, agentID: id, sessionID: session)
            result.messageID = request.clientRequestID
            return result
        case .attachmentService:
            guard let action = request.attachmentService else { throw AgentAttachmentTransfer.TransferError.invalid }
            var result = AgentResultPayload(clientRequestID: request.clientRequestID, ok: true)
            switch action {
            case .register(let size):
                guard let token = await rxAuth.accessToken() else {
                    throw AgentHubError.sendFailed("Sign in to Flowcy on the paired Mac to send attachments.")
                }
                result.registration = try await AgentAttachmentTransfer.register(size: size, token: token)
            case .downloadURL(let ticket):
                result.downloadURL = try await AgentAttachmentTransfer.downloadURL(ticket: ticket)
            case .discard(let ticket):
                await AgentAttachmentTransfer.discard(ticket: ticket)
            }
            return result
        case .fetchPetModel:
            guard let agentID = request.agentID, let agent = agentProfile(id: agentID),
                  let lookID = agent.petLookId, lookID == request.text,
                  let folder = PetController.shared.looks.looks.first(where: { $0.id == lookID })?.live2DFolder,
                  let token = await rxAuth.accessToken() else { throw AgentAttachmentTransfer.TransferError.invalid }
            let data = try await Task.detached(priority: .utility) {
                try PetLookStore.mobileModel(at: folder, limit: AgentAttachmentTransfer.maximumSize)
            }.value
            let ref = try await AgentAttachmentTransfer.upload(data, filename: "avatar.plist", token: token) { _, _ in }
            return .init(clientRequestID: request.clientRequestID, ok: true, agentID: agentID, attachment: ref)
        case .fetchChatImage:
            guard let image = request.chatImage else { throw AgentAttachmentTransfer.TransferError.invalid }
            let ref = try await uploadChatImage(image)
            return .init(clientRequestID: request.clientRequestID, ok: true, attachment: ref)
        case .startThreadWithAttachments:
            guard let session = request.newSession, session.clientRequestID == request.clientRequestID,
                  let refs = request.attachments, !refs.isEmpty else { throw AgentAttachmentTransfer.TransferError.invalid }
            defer { Task { for ref in refs { await AgentAttachmentTransfer.discard(ref) } } }
            let attachments = try await Self.downloadAgentAttachments(refs)
            let sessionID = try await startMobileSession(session, attachments: attachments)
            return .init(clientRequestID: request.clientRequestID, ok: true, sessionID: sessionID)
        case .sendAttachment:
            guard let id = request.agentID, agentProfile(id: id) != nil else { throw AgentHubError.unknownAgent }
            let refs = request.attachments ?? request.attachment.map { [$0] } ?? []
            guard !refs.isEmpty else { throw AgentAttachmentTransfer.TransferError.invalid }
            defer { Task { for ref in refs { await AgentAttachmentTransfer.discard(ref) } } }
            let projectIDs = resolveMobileProjectMentions(request.referencedProjectIDs, cloudIDs: request.referencedCloudProjectIDs)
            let session = try await receiveAgentMessage(id, text: request.text ?? "", messageID: request.clientRequestID, referencedProjectIDs: projectIDs) {
                try await Self.downloadAgentAttachments(refs)
            }
            var result = AgentResultPayload(clientRequestID: request.clientRequestID, ok: true, agentID: id, sessionID: session)
            result.messageID = request.clientRequestID
            return result
        case .setHookEnabled:
            guard let id = request.agentID, agentProfile(id: id) != nil else { throw AgentHubError.unknownAgent }
            guard let name = request.hookName, let enabled = request.enabled else {
                throw AgentHubError.sendFailed(String(localized: "The phone sent an invalid request."))
            }
            try setAgent(id, follows: name, enabled)
            return .init(clientRequestID: request.clientRequestID, ok: true, agentID: id)
        case .cancelJob:
            guard let id = request.jobID, let job = agentJob(id: id) else { throw AgentHubError.unknownJob }
            await cancelAgentJob(id, reason: String(localized: "Cancelled from your phone."))
            return .init(clientRequestID: request.clientRequestID, ok: true, agentID: job.agentId)
        case .retryJobDelivery:
            guard let id = request.jobID, let job = agentJob(id: id), job.unconfirmedDelivery != nil else { throw AgentHubError.unknownJob }
            retryUnconfirmedDelivery(jobID: id)
            return .init(clientRequestID: request.clientRequestID, ok: true, agentID: job.agentId)
        case .openConversation:
            guard let id = request.agentID, let agent = agentProfile(id: id) else { throw AgentHubError.unknownAgent }
            return .init(clientRequestID: request.clientRequestID, ok: true, agentID: id,
                         sessionID: agentConversationSummary(agent)?.id)
        case .memoryListScopes:
            guard let id = request.agentID, agentProfile(id: id) != nil else { throw AgentHubError.unknownAgent }
            let known = try await agentMemoryDatabase.knownScopes()
            let key = MemoryDatabaseScope.profile(id, project: id).agent
            let knownProjectIDs = Set(known.filter { $0.agent == key && $0.project != id }.map(\.project))
            let workspaceProjectIDs = Set(projects.map(\.id))
            let allProjectIDs = knownProjectIDs.union(workspaceProjectIDs).subtracting([id])
            var options = [AgentResultPayload.MemoryScopeOption(id: id, name: String(localized: "Agent Memory"))]
            options += allProjectIDs.map { projectID in
                AgentResultPayload.MemoryScopeOption(
                    id: projectID,
                    name: sessionProject(id: projectID)?.name ?? projectID.uuidString
                )
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            var result = AgentResultPayload(clientRequestID: request.clientRequestID, ok: true, agentID: id)
            result.memoryScopes = options
            return result
        case .memoryListCollections:
            guard let id = request.agentID, agentProfile(id: id) != nil else { throw AgentHubError.unknownAgent }
            let scope = MemoryDatabaseScope.profile(id, project: request.memoryProjectID ?? id)
            let activeStore = try await agentMemoryDatabase.status(scope).active.title
            let collections = try await agentMemoryDatabase.collections(scope).sorted { $0.name < $1.name }
            var result = AgentResultPayload(clientRequestID: request.clientRequestID, ok: true, agentID: id)
            result.memoryCatalog = .init(activeStore: activeStore, collections: collections)
            return result
        case .memoryListDocuments:
            guard let id = request.agentID, agentProfile(id: id) != nil else { throw AgentHubError.unknownAgent }
            guard let collection = request.memoryCollection, !collection.isEmpty else {
                throw AgentHubError.sendFailed(String(localized: "Choose a collection to inspect."))
            }
            let scope = MemoryDatabaseScope.profile(id, project: request.memoryProjectID ?? id)
            let page = try await agentMemoryDatabase.search(
                .init(collection: collection, limit: 30, pageToken: request.memoryPageToken),
                scope: scope
            )
            var result = AgentResultPayload(clientRequestID: request.clientRequestID, ok: true, agentID: id)
            result.memoryPage = page
            return result
        case .memoryReadGraph:
            guard let id = request.agentID, agentProfile(id: id) != nil else { throw AgentHubError.unknownAgent }
            let scope = MemoryDatabaseScope.profile(id, project: request.memoryProjectID ?? id)
            let graph = try await AgentGraphMemoryStore.shared.read(scope: scope, in: activeWorkspace.storageURL)
            var result = AgentResultPayload(clientRequestID: request.clientRequestID, ok: true, agentID: id)
            result.memoryGraph = graph
            return result
        case .memoryApplyGraph:
            guard let id = request.agentID, agentProfile(id: id) != nil else { throw AgentHubError.unknownAgent }
            guard let change = request.graphChange else {
                throw AgentHubError.sendFailed(String(localized: "The phone sent an invalid graph update."))
            }
            let scope = MemoryDatabaseScope.profile(id, project: request.memoryProjectID ?? id)
            let graph = try await AgentGraphMemoryStore.shared.apply(change, scope: scope, in: activeWorkspace.storageURL)
            var result = AgentResultPayload(clientRequestID: request.clientRequestID, ok: true, agentID: id)
            result.memoryGraph = graph
            return result
        default:
            throw AgentHubError.sendFailed(String(localized: "Unsupported phone action."))
        }
    }

    private static func downloadAgentAttachments(_ refs: [AgentAttachmentReference]) async throws -> [Attachment] {
        let folder = AttachmentFactory.attachmentsDirectory.appendingPathComponent(UUID().uuidString)
        var attachments: [Attachment] = []
        do {
            for (index, ref) in refs.enumerated() {
                let data = try await AgentAttachmentTransfer.download(ref)
                let attachment = try await Task.detached(priority: .userInitiated) {
                    let directory = folder.appendingPathComponent(String(index))
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let file = directory.appendingPathComponent(ref.filename)
                    try data.write(to: file, options: .atomic)
                    guard let item = AttachmentFactory.fromFileURL(file) else { throw AgentAttachmentTransfer.TransferError.invalid }
                    return item
                }.value
                attachments.append(attachment)
            }
        } catch {
            await Task.detached { try? FileManager.default.removeItem(at: folder) }.value
            throw error
        }
        return attachments
    }

    private func uploadChatImage(_ request: AgentRequestPayload.ChatImage) async throws -> AgentAttachmentReference {
        let session = resolveCurrentSessionId(request.sessionID)
        guard let message = await fullMobileMessages(for: session)?.first(where: { $0.id == request.messageID }),
              message.localChatImagePaths.contains(request.path)
                || AgentConversationProjection.visibleMessage(message).attachmentPaths.contains(where: { $0.isImage && $0.path == request.path }),
              let summary = allSessionSummaries.first(where: { $0.id == session }),
              let project = sessionProject(id: summary.projectId) else { throw AgentAttachmentTransfer.TransferError.invalid }
        let root = URL(fileURLWithPath: summary.worktreePath ?? project.path, isDirectory: true)
        let url = URL(fileURLWithPath: request.path, relativeTo: root).standardizedFileURL.resolvingSymlinksInPath()
        let roots = [root, URL(fileURLWithPath: project.path), AttachmentFactory.attachmentsDirectory, AgentSentFileStore.directory]
        let attached = message.attachmentPaths.contains { $0.isImage && $0.path == url.path }
        guard attached || Self.isPath(url.path, underAnyProject: roots.map { $0.resolvingSymlinksInPath().path }) else {
            throw AgentHubError.sendFailed("Save the image in the conversation’s project to share it.")
        }
        if agentContext(forSession: session)?.role == .conversation {
            let data = try await Task.detached(priority: .utility) {
                try Self.readPersonalAgentPhoto(url.path, base: root, roots: Array(roots.prefix(2)),
                                               attachedPaths: attached ? [url.path] : [])
            }.value
            return AgentAttachmentReference(photo: try await uploadPersonalAgentPhoto(data))
        }
        let prepared = try await Task.detached(priority: .utility) {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw AgentAttachmentTransfer.TransferError.invalid
            }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            return try AgentAttachmentTransfer.prepareUpload(data, filename: url.lastPathComponent, requiresImage: true)
        }.value
        guard let token = await rxAuth.accessToken() else { throw AgentHubError.sendFailed("Sign in to Flowcy on the Mac to share images.") }
        return try await AgentAttachmentTransfer.upload(prepared.data, filename: prepared.filename, token: token) { _, _ in }
    }

}
