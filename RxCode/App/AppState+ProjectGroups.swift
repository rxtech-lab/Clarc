import RxAuthSwift
import Foundation
import RxCodeCore

extension AppState {
    var localGroupMembers: [GroupMember] {
        agentProfiles.map { GroupMember(id: $0.id.uuidString, name: $0.displayName, cloud: false) }
    }

    func authorizedCloudGroups() async -> [ProjectGroup] {
        guard let account = rxUser?.id, let groups = try? await groupAPI.projectGroups(), rxUser?.id == account else { return [] }
        return groups
    }

    private var groupAPI: CloudAgentClient {
        let auth = rxAuth
        let account = rxUser?.id
        return CloudAgentClient { refresh in
            guard let account, await MainActor.run(body: { auth.user?.id == account }) else { return nil }
            let token = await auth.accessToken(forceRefresh: refresh)
            return await MainActor.run { auth.user?.id == account ? token : nil }
        }
    }

    func performGroupCommand(_ command: GroupCommand) async throws {
        let store = threadStore.groupLedger
        if command.action == .create {
            let group = try ProjectGroup(command)
            guard projects.contains(where: { $0.id == group.projectID }),
                  group.members.allSatisfy({ member in member.cloud || localGroupMembers.contains { $0.id == member.id } })
            else { throw GroupFailure("The project or a selected agent is no longer available.") }
        }
        if command.cloud {
            let account = rxUser?.id
            let result = try await groupAPI.projectCommand(command, hostKey: try await store.hostKey())
            guard account == rxUser?.id, threadStore.groupLedger === store else { throw CancellationError() }
            mergeCloudGroup(result.group)
        } else {
            let groups = try await store.update(command, localIDs: Set(localGroupMembers.map(\.id)))
            guard threadStore.groupLedger === store else { throw CancellationError() }
            acceptLocalGroups(groups)
        }
    }

    private func mergeCloudGroup(_ group: ProjectGroup) {
        if let i = cloudGroups.firstIndex(where: { $0.id == group.id }) {
            if cloudGroups[i].revision < group.revision { cloudGroups[i] = group }
        } else { cloudGroups.append(group) }
    }

    private func acceptLocalGroups(_ groups: [ProjectGroup]) {
        for group in groups {
            if let i = localGroups.firstIndex(where: { $0.id == group.id }) {
                guard localGroups[i].revision < group.revision else { continue }
                localGroups[i] = group
            } else { localGroups.append(group) }
            scheduleAgentHubBroadcast()
        }
    }

    func startGroupMonitor() {
        groupMonitor?.cancel()
        localGroups = []
        cloudGroups = []
        groupContacts = []
        let store = threadStore.groupLedger
        groupMonitor = Task { [weak self] in
            await withTaskGroup(of: Void.self) { tasks in
                tasks.addTask { @MainActor [weak self] in
                    while !Task.isCancelled, let self, self.threadStore.groupLedger === store {
                        do {
                            let outcomes = self.agentJobs.filter { $0.projectGroupID != nil }.reduce(into: [UUID: GroupLedger.Outcome]()) {
                                $0[$1.id] = self.groupOutcome($1)
                            }
                            let groups = try await store.update(localIDs: Set(self.localGroupMembers.map(\.id)), outcomes: outcomes, reconcile: true)
                            guard !Task.isCancelled, self.threadStore.groupLedger === store else { return }
                            self.acceptLocalGroups(groups)
                            for group in self.localGroups {
                                guard let task = group.assignments.first(where: { $0.phase == .running }),
                                      task.dispatched != true else { continue }
                                try await self.prepareGroupJob(task, group: group, cloud: nil)
                            }
                        } catch { self.groupServiceError = error.localizedDescription }
                        try? await Task.sleep(for: .seconds(1))
                    }
                }
                tasks.addTask { @MainActor [weak self] in
                    while !Task.isCancelled, let self, self.threadStore.groupLedger === store {
                        self.cloudGroups = []
                        self.groupContacts = []
                        guard let account = self.rxUser?.id else {
                            try? await Task.sleep(for: .seconds(2))
                            continue
                        }
                        let api = self.groupAPI
                        var refresh = Date.distantPast
                        for await groups in api.groupSnapshots() {
                            guard self.rxUser?.id == account, self.threadStore.groupLedger === store, !Task.isCancelled else { break }
                            self.cloudGroups.removeAll { old in !groups.contains { $0.id == old.id } }
                            for group in groups { self.mergeCloudGroup(group) }
                            for group in groups {
                                do { try await self.processCloudGroup(group, api: api) }
                                catch { self.groupServiceError = error.localizedDescription }
                            }
                            if refresh < Date.now, let contacts = try? await api.contacts().contacts {
                                guard self.rxUser?.id == account, !Task.isCancelled else { break }
                                self.groupContacts = contacts.filter { $0.status == "active" }.map {
                                    GroupMember(id: $0.id, name: $0.name, cloud: true)
                                }
                                self.scheduleAgentHubBroadcast()
                                refresh = Date.now.addingTimeInterval(60)
                            }
                        }
                    }
                }
            }
        }
    }

    private func groupOutcome(_ job: AgentJob) -> GroupLedger.Outcome {
        if job.projectGroupID != nil, job.deliveries.first?.state == .saved, !groupDispatches.contains(job.id),
           localGroups.contains(where: { $0.assignments.contains { $0.attemptID == job.id && $0.dispatched == true } }) {
            return .init(phase: .unconfirmedStart)
        }
        if job.unconfirmedDelivery != nil || job.status == .interrupted { return .init(phase: .unconfirmedStart) }
        if job.status.isActive { return .init(phase: job.pendingApproval == nil ? .running : .awaitingApproval) }
        return .init(phase: job.status == .succeeded ? .complete : .failed,
                     text: job.errorMessage ?? job.closingReport?.text ?? job.resultSummary, handoff: job.groupHandoff)
    }

    private func processCloudGroup(_ group: ProjectGroup, api: CloudAgentClient) async throws {
        guard let task = group.assignments.first(where: { $0.phase.occupiesSlot })
                ?? group.assignments.first(where: { $0.phase == .waitingForHost }),
              group.members.first(where: { $0.id == task.recipientID })?.cloud == false else { return }
        if task.phase == .waitingForHost {
            try await prepareGroupJob(task, group: group, cloud: api)
        } else {
            let store = threadStore.groupLedger
            let receipt = try await store.receipt(groupID: group.id, attempt: task.attemptID)
            let job = agentJob(id: task.attemptID)
            guard receipt != nil || job?.projectGroupID == group.id else { return }
            let outcome: GroupLedger.Outcome
            if let saved = receipt?.result {
                outcome = saved
            } else if let job, job.projectGroupID == group.id,
                      job.deliveries.first?.state != .saved || groupDispatches.contains(job.id) {
                outcome = groupOutcome(job)
            } else {
                outcome = .init(phase: .unconfirmedStart)
            }
            guard outcome.phase != task.phase, !Task.isCancelled, store === threadStore.groupLedger else { return }
            var command = GroupCommand(.send, groupID: group.id, text: outcome.text ?? "", recipientID: task.recipientID, cloud: true)
            command.attemptID = task.attemptID
            command.handoff = outcome.handoff
            _ = try await api.projectCommand(command, hostKey: store.hostKey(), workerAction: "outcome", phase: outcome.phase)
        }
    }

    private func prepareGroupJob(_ task: GroupAssignment, group: ProjectGroup, cloud: CloudAgentClient?) async throws {
        var command = GroupCommand(.send, groupID: group.id, recipientID: task.recipientID, cloud: true)
        command.attemptID = task.attemptID
        let store = threadStore.groupLedger
        guard let id = UUID(uuidString: task.recipientID), let agent = agentProfile(id: id),
              projects.contains(where: { $0.id == group.projectID }) else {
            if let cloud { _ = try await cloud.projectCommand(command, hostKey: store.hostKey(), workerAction: "unavailable") }
            return
        }
        if let receipt = try await store.receipt(groupID: group.id, attempt: task.attemptID),
           receipt.dispatched || receipt.result != nil { return }
        if agentJob(id: task.attemptID) == nil {
            let prompt = agent.instructions + "\n" + group.prompt(for: task)
            var job = AgentJob(id: task.attemptID, agentId: id, kind: .subagent, title: group.title, prompt: prompt,
                               agent: resolvedAgentConfig(agent), parentNotified: true)
            job.projectGroupID = group.id
            job.workerProjectId = group.projectID
            job.originMessageId = task.messageID
            job.record(.init(id: job.id, kind: .assignment, text: prompt))
            recordAgentJob(job)
        }
        try await commitAgentHub()
        guard !Task.isCancelled, store === threadStore.groupLedger,
              let job = agentJob(id: task.attemptID), job.projectGroupID == group.id, job.agentId == id,
              job.deliveries.first?.state == .saved, agentProfile(id: id) != nil else { return }
        // The receipt fences replays even after the job itself has been pruned.
        let saved = try await store.prepare(groupID: group.id, task: task)
        guard !saved.dispatched, saved.result == nil else { return }
        if let cloud {
            let result = try await cloud.projectCommand(command, hostKey: store.hostKey(), workerAction: "claim")
            guard result.granted, !Task.isCancelled, store === threadStore.groupLedger else { return }
            mergeCloudGroup(result.group)
            let prompt = agent.instructions + "\n" + result.group.prompt(for: task)
            updateAgentJob(job.id) { job in job.prompt = prompt; job.deliveries[0].text = prompt }
        }
        if cloud == nil {
            guard try await store.markDispatched(groupID: group.id, attempt: task.attemptID) else { return }
        }
        guard try await store.updateReceipt(groupID: group.id, attempt: job.id, start: true),
              store === threadStore.groupLedger, !Task.isCancelled, agentProfile(id: id) != nil,
              groupDispatches.insert(job.id).inserted else { return }
        startDispatch(job.id, jobID: job.id)
    }
}

/// This turn's bridge exposes only the group tool. Never expose Agent Hub memory or other IDE sessions.
@MainActor
final class GroupTurnTools: IDEToolHandling {
    nonisolated static let name = "ide__group_handoff"
    static let tool = IDETool(name: name, description: "Assign one follow-up to an active group member by permanent ID.",
                              visibility: .alwaysIDEOnly, inputSchema: .object([
        "type": .string("object"),
        "properties": .object(["recipientID": .object(["type": .string("string")]),
                               "text": .object(["type": .string("string")])]),
        "required": .array([.string("recipientID"), .string("text")]),
        "additionalProperties": .bool(false)
    ]))
    private weak var state: AppState?
    private let attempt: UUID
    private var accepted: [String: JSONValue]?

    init(state: AppState, attempt: UUID) {
        self.state = state
        self.attempt = attempt
    }

    func ideAvailableTools(forSession sessionKey: String) async -> [IDETool] { [Self.tool] }

    func ideHandleToolCall(name: String, arguments: JSONValue, sessionKey: String) async throws -> JSONValue {
        guard name == Self.name, let state, let job = state.agentJob(id: attempt),
              job.status.isActive, let groupID = job.projectGroupID,
              let group = (state.localGroups + state.cloudGroups).first(where: { $0.id == groupID }),
              let active = group.assignments.first(where: { $0.attemptID == attempt && $0.phase.occupiesSlot }),
              group.member(active.recipientID) != nil, let args = arguments.objectValue,
              let recipient = args["recipientID"]?.stringValue, group.member(recipient) != nil,
              !group.ancestors(active.id).contains(recipient), group.ancestors(active.id).count < 6,
              let body = args["text"]?.stringValue, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              body.utf16.count <= 64000 else { throw IDEToolError.invalidArguments("Check the recipient, chain and task.") }
        guard accepted == nil || accepted == args else { throw IDEToolError.invalidArguments("A follow-up is already pending.") }
        accepted = args
        return .object(["content": .array([.object(["type": .string("text"), "text": .string("Handoff accepted")])])])
    }

    var inProcess: BackendSendRequest.InProcessTools {
        .init(tools: [Self.tool]) { [self] name, args in
            try await ideHandleToolCall(name: name, arguments: args, sessionKey: attempt.uuidString)
        }
    }

    /// Match the successful tool result to the provider's invocation, including after a transcript reload.
    nonisolated static func completed(_ call: ToolCall) -> GroupHandoff? {
        let names = [name, "mcp__rxcode-ide__" + name, "mcp__rxcode_ide__" + name]
        guard !call.isError, !call.id.isEmpty, names.contains(call.actionNameIdentifier),
              call.result?.contains("Handoff accepted") == true else { return nil }
        let args = call.input["arguments"]?.objectValue ?? call.input["params"]?["arguments"]?.objectValue ?? call.input
        guard let target = args["recipientID"]?.stringValue, let body = args["text"]?.stringValue else { return nil }
        return GroupHandoff(callID: call.id, recipientID: target, text: body)
    }
}
