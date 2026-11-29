import RxAuthSwift
import Foundation
import RxCodeCore
import RxCodeSync

enum MobileTaskRefreshFailure: Equatable {
    case connectionInterrupted
    case failed(String)

    init?(_ error: Error) {
        guard !MobileCloudState.isCancellation(error) else { return nil }
        switch error {
        case let urlError as URLError where [.networkConnectionLost, .notConnectedToInternet, .timedOut,
                                             .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(urlError.code):
            self = .connectionInterrupted
        case RelayError.notConnected, RelayError.pingTimeout, AutopilotRemoteError.timedOut:
            self = .connectionInterrupted
        default:
            self = .failed(error.localizedDescription)
        }
    }
}

extension MobileAppState {
    // MARK: - Task board round trip

    /// Task mutations can dispatch an agent run on the desktop before it
    /// replies, so they share the autopilot ceiling rather than the snappy
    /// config timeout.
    static let taskBoardTimeout: Duration = .seconds(30)

    func cardAssigneeMembers(projectID: UUID) -> [CardAssignee] {
        var members = taskBoard(for: projectID).cloudSync?.members ?? []
        let current: CardAssignee?
        if usesCloudTasks, let user = taskCloud?.auth.user {
            current = CardAssignee(userId: user.id, name: user.name, email: user.email, image: user.image)
        } else if let account = autopilotAccount, account.isSignedIn, let id = account.userID {
            current = CardAssignee(userId: id, name: account.name, email: account.email, image: account.avatarURL)
        } else { current = nil }
        if let current, !members.contains(where: { $0.id == current.id }) { members.append(current) }
        return members.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    func defaultCardAssigneeID(projectID: UUID) -> String? {
        if usesCloudTasks { return taskCloud?.accountID }
        return taskBoard(for: projectID).cloudSync?.currentUserId
            ?? (autopilotAccount?.isSignedIn == true ? autopilotAccount?.userID : nil)
    }

    /// The signed-in person on this phone, recorded as a new delay's author.
    func cardActor(projectID: UUID) -> CardAssignee? {
        guard let id = defaultCardAssigneeID(projectID: projectID) else { return nil }
        return cardAssigneeMembers(projectID: projectID).first { $0.id == id } ?? CardAssignee(userId: id)
    }

    func canEditCard(_ task: ProjectTask) -> Bool {
        let board = taskBoard(for: task.projectId)
        return board.canEditCard(assigneeIds: (board.tasks.first { $0.id == task.id } ?? task).assigneeIds,
                                 userID: usesCloudTasks ? taskCloud?.accountID : board.cloudSync?.currentUserId)
    }

    func canEditCard(_ story: ProjectStory) -> Bool {
        let board = taskBoard(for: story.projectId)
        return board.canEditCard(assigneeIds: (board.story(id: story.id) ?? story).assigneeIds,
                                 userID: usesCloudTasks ? taskCloud?.accountID : board.cloudSync?.currentUserId)
    }

    /// Sends one task-board operation to the active desktop and awaits its
    /// reply. The returned board is applied before this returns, so callers
    /// only need to handle errors.
    @discardableResult
    func taskBoardCall(_ payload: TaskBoardRequestPayload) async throws -> TaskBoardResultPayload {
        let board = taskBoard(for: payload.projectID)
        let taskID = payload.taskID ?? payload.task?.id
        let storyID = payload.storyID ?? payload.story?.id
        if payload.operation != .fetch && payload.operation != .fetchRuns {
            if let task = board.tasks.first(where: { $0.id == taskID }), !canEditCard(task) {
                throw AutopilotRemoteError.server("Only project owners and card assignees can change this card.")
            }
            if let story = board.stories.first(where: { $0.id == storyID }), !canEditCard(story) {
                throw AutopilotRemoteError.server("Only project owners and card assignees can change this card.")
            }
        }
        if usesCloudTasks { return try await cloudTaskBoardCall(payload) }
        return try await desktopTaskBoardCall(payload)
    }

    /// Sends a task-board operation to the active Mac, even while a cloud
    /// board is on screen (running a cloud task on a paired Mac).
    @discardableResult
    func desktopTaskBoardCall(_ payload: TaskBoardRequestPayload) async throws -> TaskBoardResultPayload {
        guard isPaired else { throw AutopilotRemoteError.notPaired }
        let desktop = pairedDesktopPubkey
        let result: TaskBoardResultPayload = try await withCheckedThrowingContinuation { continuation in
            pendingTaskBoardRequests[payload.clientRequestID] = continuation
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.client.send(.taskBoardRequest(payload), toHex: desktop)
                    self.scheduleTimeout(Self.taskBoardTimeout) { state in
                        if let pending = state.pendingTaskBoardRequests.removeValue(forKey: payload.clientRequestID) {
                            pending.resume(throwing: AutopilotRemoteError.timedOut)
                        }
                    }
                } catch {
                    if let pending = self.pendingTaskBoardRequests.removeValue(forKey: payload.clientRequestID) {
                        pending.resume(throwing: error)
                    }
                }
            }
        }
        guard result.ok else {
            throw AutopilotRemoteError.server(result.errorMessage ?? String(localized: "The Mac could not complete the request."))
        }
        return result
    }

    func applyTaskBoardResult(_ result: TaskBoardResultPayload) {
        if let snapshot = result.snapshot {
            storeTaskBoardSnapshot(snapshot, cloud: false)
        }
        if let continuation = pendingTaskBoardRequests.removeValue(forKey: result.clientRequestID) {
            continuation.resume(returning: result)
        }
    }

    // MARK: - Move debounce

    /// How long after the last card move settles before held-back board
    /// snapshots are applied.
    static let taskBoardSettleDelay: Duration = .milliseconds(400)

    /// Applies a board snapshot, or holds it back while card moves in its
    /// project are settling. Only the newest held snapshot is kept.
    func storeTaskBoardSnapshot(_ incoming: MobileTaskBoardSnapshot, cloud: Bool) {
        let snapshot: MobileTaskBoardSnapshot
        if cloud {
            // A cloud reload must retain review state received from the paired Mac.
            var merged = incoming
            let desktopSnapshots = taskBoardsByProject.merging(deferredTaskBoardSnapshots) { _, latest in latest }
            for desktop in desktopSnapshots.values { merged = merged.mergingDesktopFeedback(from: desktop) }
            snapshot = applyingDecryptedTaskActivity(to: merged)
        } else {
            snapshot = incoming
            // A desktop push must update visible cloud cards as well as the Mac mirror.
            for (id, board) in cloudTaskBoards {
                cloudTaskBoards[id] = board.mergingDesktopFeedback(from: incoming)
            }
            for (id, board) in deferredCloudTaskBoardSnapshots {
                deferredCloudTaskBoardSnapshots[id] = board.mergingDesktopFeedback(from: incoming)
            }
        }
        let projectID = snapshot.projectID
        if !cloud { refreshTaskRunLinks(from: snapshot) }
        let isSettling = taskMovesInFlight[projectID, default: 0] > 0 || taskBoardSettleTasks[projectID] != nil
        switch (isSettling, cloud) {
        case (true, true): deferredCloudTaskBoardSnapshots[projectID] = snapshot
        case (true, false): deferredTaskBoardSnapshots[projectID] = snapshot
        case (false, true): cloudTaskBoards[projectID] = snapshot
        case (false, false): taskBoardsByProject[projectID] = snapshot
        }
        scheduleTaskCacheSave()
    }

    private func beginTaskMove(in projectID: UUID) {
        taskBoardSettleTasks.removeValue(forKey: projectID)?.cancel()
        taskMovesInFlight[projectID, default: 0] += 1
    }

    /// Once the project's last move has replied, waits briefly for a further
    /// drop before applying the newest held snapshot.
    private func endTaskMove(in projectID: UUID) {
        let remaining = taskMovesInFlight[projectID, default: 1] - 1
        taskMovesInFlight[projectID] = remaining > 0 ? remaining : nil
        guard remaining <= 0 else { return }
        taskBoardSettleTasks[projectID] = Task { [weak self] in
            try? await Task.sleep(for: Self.taskBoardSettleDelay)
            guard !Task.isCancelled, let self else { return }
            self.taskBoardSettleTasks[projectID] = nil
            if let snapshot = self.deferredTaskBoardSnapshots.removeValue(forKey: projectID) {
                self.taskBoardsByProject[projectID] = snapshot
            }
            if let snapshot = self.deferredCloudTaskBoardSnapshots.removeValue(forKey: projectID) {
                self.cloudTaskBoards[projectID] = snapshot
            }
            self.scheduleTaskCacheSave()
        }
    }

    // MARK: - Reads

    /// Whether task-board requests can reach the desktop: paired, connected,
    /// and past the first snapshot (which delivers the project list).
    var isTaskSyncReady: Bool {
        if usesCloudTasks { return taskCloud?.isSignedIn == true }
        return isDesktopTaskSyncReady
    }

    var isDesktopTaskSyncReady: Bool {
        guard isPaired, hasReceivedInitialSnapshot, !desktopTaskUnavailable, !isResumingFromBackground else { return false }
        if case .connected = connectionState { return true }
        return false
    }

    /// Changes whenever task boards should be (re)fetched automatically:
    /// sync becoming ready (launch, reconnect, desktop switch) or the project
    /// list changing. Views key their load `.task` on it, since a Tasks view
    /// can appear — as the first tab does at launch — before sync is ready.
    var taskSyncReloadKey: String {
        // Cloud loading discovers the projects itself. Including those results
        // would cancel the initial load as soon as it publishes its project list.
        if usesCloudTasks { return "cloud|\(isTaskSyncReady)|\(taskCloud?.accountID ?? "")|\(isDesktopTaskSyncReady)|\(pairedDesktopPubkey)" }
        return "\(usesCloudTasks)|\(isTaskSyncReady)|\(pairedDesktopPubkey)|" + taskProjects.map(\.id.uuidString).joined(separator: ",")
    }

    func taskBoard(for projectID: UUID) -> TaskBoard {
        taskSnapshots[projectID]?.board ?? TaskBoard()
    }

    /// The chat thread a task was dispatched into, if it still exists.
    func taskSessionID(_ task: ProjectTask) -> String? {
        taskSnapshots[task.projectId]?.sessionID(for: task.id)
    }

    /// Connected chats remain available after a task leaves its run column.
    /// Cloud cards use the Mac's IDs recorded when this phone dispatched them.
    func taskLinkedSessions(_ task: ProjectTask) -> [MobileTaskLinkedSession] {
        if let links = taskSnapshots[task.projectId]?.taskLinkedSessions[task.id.uuidString] {
            return links
        }
        if let key = taskRunLinkKey(for: task), let link = taskRunLinks[key],
           link.desktopID == activePairedDesktop?.id {
            return taskBoardsByProject[link.projectID]?.taskLinkedSessions[link.taskID.uuidString] ?? []
        }
        if usesCloudTasks, let remoteID = taskBoard(for: task.projectId).cloudSync?.taskRemoteId(task.id) {
            for snapshot in taskBoardsByProject.values {
                if let id = snapshot.taskCloudIDs.first(where: { $0.value == remoteID })?.key {
                    return snapshot.taskLinkedSessions[id] ?? []
                }
            }
        }
        // Older desktops still provide the primary chat mapping.
        guard let id = taskSessionID(task) else { return [] }
        return [MobileTaskLinkedSession(id: id, title: String(localized: "Task Chat"), kind: .run)]
    }

    /// Cloud history is read from encrypted storage and does not require the Mac online.
    func refreshTaskConnections(_ task: ProjectTask) async throws {
        if usesCloudTasks {
            try await refreshEncryptedTaskActivity(projectID: task.projectId)
        } else {
            try await loadTaskBoard(projectID: task.projectId)
        }
    }

    /// True while the task's linked thread is mid-turn.
    func isTaskAgentRunning(_ task: ProjectTask) -> Bool {
        guard let sessionID = taskSessionID(task) else { return false }
        return sessionListIndex.streamingSessionIDs.contains(sessionID)
    }

    func isTaskClassifying(_ task: ProjectTask) -> Bool {
        taskSnapshots[task.projectId]?.classifyingTaskIDs.contains(task.id) ?? false
    }

    /// A blank task parented to `story` (or the board root), prefilled like
    /// the desktop's drafts: first column, the story's version and milestone,
    /// and the desktop's default agent.
    func newTaskDraft(projectID: UUID, story: ProjectStory?) -> ProjectTask {
        var agent = taskSnapshots[projectID]?.defaultAgent ?? TaskAgentConfig()
        if !usesCloudTasks, let selection = MobileModelPreferences.selection(in: desktopSettings),
           selection.provider != .flowcy {
            agent.provider = selection.provider
            agent.model = selection.model
            agent.effort = selection.effort
        }
        return ProjectTask(
            projectId: projectID,
            storyId: story?.id,
            title: "",
            status: taskBoard(for: projectID).firstColumn.id,
            version: story?.version,
            milestone: story?.milestone,
            agent: agent
        )
    }

    // MARK: - Operations

    func loadTaskBoard(projectID: UUID) async throws {
        loadingTaskBoardProjects.insert(projectID)
        defer { loadingTaskBoardProjects.remove(projectID) }
        try await taskBoardCall(TaskBoardRequestPayload(projectID: projectID, operation: .fetch))
    }

    /// Refreshes projects independently. An actionable failure takes precedence over a dropped connection.
    func loadAllTaskBoards() async -> MobileTaskRefreshFailure? {
        if usesCloudTasks {
            do { try await refreshCloudTaskProjects() }
            catch { return MobileTaskRefreshFailure(error) }
        }
        guard !Task.isCancelled else { return nil }
        let projectIDs = taskProjects.map(\.id)
        return await withTaskGroup(of: MobileTaskRefreshFailure?.self) { group in
            for projectID in projectIDs {
                group.addTask { @MainActor in
                    do {
                        try await self.loadTaskBoard(projectID: projectID)
                        return nil
                    } catch {
                        return MobileTaskRefreshFailure(error)
                    }
                }
            }
            var interruption: MobileTaskRefreshFailure?
            for await case let failure? in group {
                if case .failed = failure { return failure }
                interruption = failure
            }
            return interruption
        }
    }

    func saveTask(_ task: ProjectTask) async throws {
        try await taskBoardCall(TaskBoardRequestPayload(projectID: task.projectId, operation: .upsertTask, task: task))
    }

    func deleteTask(_ task: ProjectTask) async throws {
        try await taskBoardCall(TaskBoardRequestPayload(projectID: task.projectId, operation: .deleteTask, taskID: task.id))
    }

    /// Moves a task to `status`, at `sortIndex` when dropped between two
    /// cards (else the end of the column). The move is shown immediately and
    /// rolled back to the desktop's board if the desktop rejects it.
    ///
    /// Several cards can be in flight at once (a multi-touch drag), so board
    /// snapshots are held back until every move has replied; see
    /// `storeTaskBoardSnapshot`.
    func moveTask(_ task: ProjectTask, to status: TaskStatus, sortIndex: Double? = nil, runAgent: TaskAgentConfig? = nil) async throws {
        guard canEditCard(task) else { throw AutopilotRemoteError.server("Only project owners and card assignees can change this card.") }
        let projectID = task.projectId
        beginTaskMove(in: projectID)
        defer { endTaskMove(in: projectID) }
        var requestSortIndex = sortIndex
        if var snapshot = taskSnapshots[projectID],
           let index = snapshot.board.tasks.firstIndex(where: { $0.id == task.id }) {
            let resolvedIndex = sortIndex ?? snapshot.board.appendSortIndex(for: status)
            // Entering a chat column with no Mac picked: drop the previous
            // run's lock so the first Mac to claim the task runs it.
            let board = snapshot.board
            if usesCloudTasks,
               board.column(for: status).triggersChat,
               !board.column(for: board.resolvedStatus(of: snapshot.board.tasks[index])).triggersChat {
                snapshot.board.tasks[index].assignedDeviceId = nil
            }
            snapshot.board.tasks[index].status = status
            snapshot.board.tasks[index].sortIndex = resolvedIndex
            if usesCloudTasks {
                cloudTaskBoards[projectID] = snapshot
                // The cloud path computes the index from this already-moved
                // board, so pin the one shown.
                requestSortIndex = resolvedIndex
            } else {
                taskBoardsByProject[projectID] = snapshot
            }
        }
        do {
            try await taskBoardCall(TaskBoardRequestPayload(
                projectID: projectID,
                operation: .moveTask,
                taskID: task.id,
                status: status,
                sortIndex: requestSortIndex,
                runAgent: runAgent
            ))
        } catch {
            try? await loadTaskBoard(projectID: task.projectId)
            throw error
        }
    }

    /// Moves the task `taskID` so it sits just before `target` in `target`'s
    /// column, or at the end of `status` when there is no target — the drop
    /// half of drag and drop on the board.
    func dropTask(_ taskID: UUID, projectID: UUID, before target: ProjectTask?, in status: TaskStatus) async throws {
        let board = taskBoard(for: projectID)
        guard let task = board.tasks.first(where: { $0.id == taskID }), task.id != target?.id else { return }
        guard !board.isStatusLocked(task) || board.resolvedStatus(of: task) == status else {
            throw AutopilotRemoteError.server(String(localized: "The agent is working on this task; it moves on when the turn finishes."))
        }
        if usesCloudTasks, task.assignedDeviceId != nil, board.resolvedStatus(of: task) != status,
           let deviceName = taskRunDeviceName(for: task) {
            throw AutopilotRemoteError.server(String(localized: "This task is running on \(deviceName). It moves on when that run finishes."))
        }
        try await moveTask(task, to: status, sortIndex: dropSortIndex(taskID, projectID: projectID, before: target, in: status))
    }

    /// The sort index that places `taskID` just before `target` in `status`,
    /// or `nil` to append it to the column.
    func dropSortIndex(_ taskID: UUID, projectID: UUID, before target: ProjectTask?, in status: TaskStatus) -> Double? {
        let column = taskBoard(for: projectID).tasks(in: status).filter { $0.id != taskID }
        guard let target, let position = column.firstIndex(where: { $0.id == target.id }) else { return nil }
        let after = position > 0 ? column[position - 1] : nil
        return TaskBoard.sortIndex(between: after, and: target, in: column)
    }

    @discardableResult
    func quickAddTask(text: String, projectID: UUID, storyID: UUID?) async throws -> UUID? {
        try await taskBoardCall(TaskBoardRequestPayload(
            projectID: projectID,
            operation: .quickAddTask,
            storyID: storyID,
            text: text
        )).taskID
    }

    func sendTaskFollowUp(_ task: ProjectTask, text: String) async throws {
        if usesCloudTasks {
            try await sendEncryptedCloudTaskFollowUp(task, text: text)
            return
        }
        try await taskBoardCall(TaskBoardRequestPayload(
            projectID: task.projectId,
            operation: .followUp,
            taskID: task.id,
            text: text
        ))
    }

    /// The task's runs (prompt → final agent answer), read from its thread on
    /// the desktop. `nil` when the task has no thread.
    func fetchTaskRuns(_ task: ProjectTask) async throws -> [TaskRunTurn]? {
        if usesCloudTasks {
            try await refreshEncryptedTaskActivity(projectID: task.projectId)
            return cloudTaskActivity(for: task)?.runs
        }
        return try await taskBoardCall(TaskBoardRequestPayload(
            projectID: task.projectId,
            operation: .fetchRuns,
            taskID: task.id
        )).runs
    }

    func saveStory(_ story: ProjectStory) async throws {
        try await taskBoardCall(TaskBoardRequestPayload(projectID: story.projectId, operation: .upsertStory, story: story))
    }

    func deleteStory(_ story: ProjectStory) async throws {
        try await taskBoardCall(TaskBoardRequestPayload(projectID: story.projectId, operation: .deleteStory, storyID: story.id))
    }

    func saveMetadata(_ edit: TaskMetadataEdit, projectID: UUID) async throws {
        try await taskBoardCall(TaskBoardRequestPayload(projectID: projectID, operation: .editMetadata, metadataEdit: edit))
    }

    func saveView(_ view: TaskSavedView, projectID: UUID) async throws {
        try await taskBoardCall(TaskBoardRequestPayload(projectID: projectID, operation: .upsertView, view: view))
    }

}
