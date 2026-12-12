import XCTest
import RxCodeCore
import RxCodeSync
import RxCodeChatKit
import SwiftUI
@testable import RxCode

extension CodingPlanTests {
    func testDebateExplanationSurvivesReplayAndSyncOutsideThePlan() async throws {
        let model = AgentModel(provider: .flowcy, id: "test", displayName: "Test host")
        let writer = backend(.codex)
        let moderator = backend(.flowcy)
        await answer("Save a local copy before importing settings.", using: writer)
        let input: JSONValue = [
            "title": "How settings recovery works",
            "summary": "Keep the last working settings until the import succeeds.",
            "spec": ["root": "tabs", "elements": [
                "tabs": ["type": "Tabs", "props": ["tabs": ["Flow", "Trade-offs", "Checks"]],
                         "children": ["flow", "choice", "checks"]],
                "flow": ["type": "Steps", "props": ["items": [
                    ["title": "Save a copy", "detail": "Keep the current settings on this Mac."],
                    ["title": "Validate the import", "detail": "Check the file before applying changes."],
                    ["title": "Restore on failure", "detail": "Reopen the last working settings."]
                ]]],
                "choice": ["type": "Disclosure", "props": ["title": "Why keep one backup?"], "children": ["why"]],
                "why": ["type": "Text", "props": ["text": "One backup limits disk use but only undoes the latest import."]],
                "checks": ["type": "List", "props": ["items": ["Import a valid file.", "Try a damaged file and verify recovery."]]]
            ]]
        ]
        let plan = """
        ## Recover settings after a failed import

        Save a local copy before importing settings. If an import fails, restore the previous settings automatically.

        ### Import

        1. Copy the current settings to a temporary file.
        2. Validate the new file before replacing the settings.
        3. Restore the copy if the replacement fails.

        ### Verification

        Import a valid file and reopen the app. Then try a damaged file and confirm the previous settings are still available.
        """
        let event: JSONValue = ["id": "view", "name": "show_ui", "arguments": input]
        let call = try XCTUnwrap(FlowcyToolCall(event: event, terminalEnabled: false, questionEnabled: true, presentationEnabled: true))
        XCTAssertEqual(call.callPart["toolName"], "show_ui")
        XCTAssertEqual(call.displayName, JSONUITool.ideName)
        let permission = state.permission
        await moderator.enqueueScript([
            .init(delay: 0, event: .toolCallStarted(id: "view", name: call.displayName), sideEffect: {
                let requests = await moderator.receivedRequests
                let turn = try XCTUnwrap(requests.last)
                XCTAssertTrue(turn.prompt.contains("Prefer show_ui"))
                XCTAssertTrue(turn.inProcessTools?.tools.contains { $0.name == JSONUITool.ideName } == true)
                let result = try await call.execute(request: turn, sessionID: "test", permission: permission)
                XCTAssertFalse(result.isError)
            }),
            .assistantText("On air: Keep a backup so a failed import is reversible.\n" + plan),
            .result(sessionId: "host")
        ], forCwd: repo.path)
        let id = try await state.startCodingPlan(goal: "Make settings imports recoverable.", source: "",
            configuration: .init(planner: planner, hostOverride: model, reviewers: []), project: project,
            worktreePath: nil, worktreeBranch: nil, in: window)
        let active = try XCTUnwrap(state.codingPlanRoom(for: id))
        await active.task?.value
        XCTAssertNil(active.plan.lastError)
        let requests = await writer.receivedRequests
        XCTAssertTrue(requests.first?.prompt.contains("Prefer ide__show_ui") == true)
        state.codingPlanRooms.removeAll()
        let room = try XCTUnwrap(state.codingPlanRoom(for: id))
        let version = try XCTUnwrap(room.plan.versions.last)
        XCTAssertEqual(version.portableMarkdown, plan)
        XCTAssertFalse(CodingPlan.implementationPrompt(for: version).contains("How settings recovery works"))
        let message = try XCTUnwrap(room.plan.contributions.last)
        XCTAssertEqual(message.versionID, version.id)
        XCTAssertEqual(message.toolCalls?.count, 1)
        XCTAssertEqual(message.toolCalls?.first?.input, input.objectValue)
        let workspace = CodingPlanWorkspace(room: room, returnToChat: nil)
        let page = workspace.documentPage(for: version, followsLive: false)
        XCTAssertEqual(page.explanations.map(\.id), message.toolCalls?.map(\.id))
        XCTAssertEqual(page.markdown, plan)
        XCTAssertEqual(page.edits.count, version.edits.count)
        let draft = workspace.documentPage(for: room.plan.versions.first, followsLive: false)
        XCTAssertTrue(draft.explanations.isEmpty)
        let data = try await state.performMobileDebate(.read(sessionID: id, knownRevision: nil))
        let snapshot = try JSONDecoder().decode(DebateSnapshot.self, from: data)
        XCTAssertEqual(snapshot.messages?.last?.tools, message.toolCalls)

        if let path = ProcessInfo.processInfo.environment["RXCODE_DEBATE_REVIEW_PNG"] {
            let host = NSHostingController(rootView: CodingPlanWorkspace(room: room, returnToChat: nil)
                .environment(state).environment(window).environment(ChatBridge())
                .frame(width: 1160, height: 760))
            let panel = NSWindow(contentViewController: host)
            panel.isReleasedWhenClosed = false
            panel.orderBack(nil)
            defer { panel.close() }
            try await Task.sleep(for: .milliseconds(600))
            let view = host.view
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: path))
        }
    }

    func testPlanExplanationTracksLiveDraftAndReviewerVersions() throws {
        let plan = CodingPlan(id: UUID(), goal: "Import settings", source: "",
                              configuration: .init(planner: planner, reviewers: [.init(model: reviewer, prompt: "Check recovery")]))
        let room = CodingPlanRoom(plan)
        let workspace = CodingPlanWorkspace(room: room, returnToChat: nil)
        let spec: JSONValue = ["root": "flow", "elements": ["flow": ["type": "Text", "props": ["text": "Save a copy"]]]]
        let card = ToolCall(id: "draft", name: "ide__show_ui", input: ["spec": spec])
        let ignored = [
            ToolCall(id: "read", name: "Read"),
            ToolCall(id: "bad", name: "show_ui", input: ["spec": ["root": "missing", "elements": [:]]]),
            ToolCall(id: "failed", name: "show_ui", input: ["spec": spec], isError: true),
            ToolCall(id: "dialog", name: "show_ui", input: ["spec": spec, "presentation": "dialog"])
        ]
        room.runID = UUID()
        room.liveTurn = PlanningTurn(toolCalls: ignored)
        XCTAssertEqual(workspace.documentPage(for: nil, followsLive: true).id, .waiting)
        room.liveTurn.toolCalls.append(card)
        XCTAssertEqual(workspace.documentPage(for: nil, followsLive: true).explanations.map(\.id), ["draft"])
        room.plan.finish(.draft, text: "Save a copy.", toolCalls: room.liveTurn.toolCalls)
        let draft = try XCTUnwrap(room.plan.versions.last)
        room.plan.finish(.moderate, text: "Check failure cases.")
        let review = ToolCall(id: "review", name: "show_ui", input: ["spec": spec])
        room.liveTurn = PlanningTurn(text: "Checking…", toolCalls: [review])
        XCTAssertEqual(workspace.documentPage(for: draft, followsLive: true).explanations.map(\.id), ["draft"])
        room.liveTurn.text = "```suggestion\nSave a copy.\n---\nRestore the copy on failure.\n```"
        XCTAssertEqual(workspace.documentPage(for: draft, followsLive: true).explanations.map(\.id), ["review"])
        XCTAssertEqual(workspace.documentPage(for: draft, followsLive: false).explanations.map(\.id), ["draft"])
        room.plan.finish(.review(0), text: room.liveTurn.text, toolCalls: [review])
        let proposal = workspace.documentPage(for: room.plan.versions.last, followsLive: false)
        XCTAssertEqual(proposal.explanations.map(\.id), ["review"])
        XCTAssertEqual(proposal.markdown, "Restore the copy on failure.")
        XCTAssertEqual(proposal.edits.count, 1)
    }

    func testDebateExplanationRejectsInvalidAndStaleCalls() async throws {
        let room = CodingPlanRoom(CodingPlan(id: UUID(), goal: "Import settings", source: "",
                                            configuration: .init(planner: planner, reviewers: [])))
        let run = UUID()
        room.runID = run
        let tools = CodingPlanQuestions(appState: state, room: room, runID: run)
        let advertised = await tools.ideAvailableTools(forSession: "draft")
        XCTAssertEqual(Set(advertised.map(\.name)), ["ide__ask_user", "ide__create_plan_storyboard", "ide__show_ui"])
        let invalid: JSONValue = ["spec": ["root": "missing", "elements": [:]]]
        do {
            _ = try await tools.ideHandleToolCall(name: JSONUITool.ideName, arguments: invalid, sessionKey: "draft")
            XCTFail("Invalid spec accepted")
        } catch IDEToolError.invalidArguments { }
        tools.close()
        do {
            _ = try await tools.ideHandleToolCall(name: JSONUITool.ideName, arguments: invalid, sessionKey: "draft")
            XCTFail("Closed turn accepted a tool call")
        } catch is CancellationError { }
        XCTAssertTrue(room.liveTurn.toolCalls.isEmpty)
    }

    private func callPlanTool(_ name: String, _ args: [String: JSONValue]) async throws -> JSONValue {
        let result = try await state.ideHandleToolCall(name: name, arguments: .object(args), sessionKey: "plan-reader-test")
        let body = try XCTUnwrap(result["content"]?[0]?["text"]?.stringValue)
        return try JSONDecoder().decode(JSONValue.self, from: Data(body.utf8))
    }

    func testPlanToolsDiscoverPersistedHistoryAndRetrieveUnabridgedContent() async throws {
        var plan = CodingPlan(id: UUID(), goal: "Extension kit", source: "", configuration: .init(planner: planner, reviewers: []))
        let source = ChatSession(id: plan.id.uuidString, projectId: project.id, title: "Extension kit",
                                 messages: [.init(role: .user, content: plan.goal)])
        state.threadStore.upsert(source.summary)
        await persistence.stubFullSession(source)
        let draft = "# Draft\n\n" + String(repeating: "- Feature A\n", count: 300)
        plan.finish(.draft, text: draft)
        plan.finish(.reconcile, text: "# Final\n\n- Feature B")
        try state.threadStore.saveCodingPlan(plan)
        XCTAssertNil(state.codingPlanRooms[plan.id])

        let discovered = try await callPlanTool("ide__list_coding_plans", ["project_id": .string(project.id.uuidString)])
        let summary = try XCTUnwrap(discovered["plans"]?[0])
        XCTAssertEqual(summary["plan_id"]?.stringValue, plan.id.uuidString)
        XCTAssertEqual(summary["planning_status"]?.stringValue, "ready")
        XCTAssertEqual(summary["implementation_status"]?.stringValue, "unimplemented")
        XCTAssertEqual(summary["version_count"]?.numberValue, 2)
        XCTAssertEqual(summary["current_version_id"]?.stringValue, plan.versions[1].id.uuidString)
        XCTAssertNil(state.codingPlanRooms[plan.id], "Discovery must not open the debate room.")

        let page = try await callPlanTool("ide__list_coding_plan_versions", ["plan_id": .string(plan.id.uuidString), "limit": .number(1)])
        XCTAssertEqual(page["versions"]?[0]?["title"]?.stringValue, "Host plan")
        XCTAssertEqual(page["versions"]?[0]?["is_current"]?.boolValue, true)
        XCTAssertEqual(page["next_offset"]?.numberValue, 1)
        let second = try await callPlanTool("ide__list_coding_plan_versions", ["plan_id": .string(plan.id.uuidString), "offset": .number(1)])
        XCTAssertEqual(second["versions"]?[0]?["version_id"]?.stringValue, plan.versions[0].id.uuidString)
        let result = try await callPlanTool("ide__get_coding_plan_version", [
            "plan_id": .string(plan.id.uuidString), "version_id": .string(plan.versions[0].id.uuidString)])
        XCTAssertEqual(result["version"]?["markdown"]?.stringValue, draft)

        let room = try XCTUnwrap(state.codingPlanRoom(for: source.id))
        room.plan.lastError = "Review was interrupted"
        let hydrated = try await callPlanTool("ide__list_coding_plans", ["thread_id": .string(source.id)])
        XCTAssertEqual(hydrated["plans"]?[0]?["planning_status"]?.stringValue, "interrupted")
        let wrongProject = try await callPlanTool("ide__list_coding_plans", ["project_id": .string(UUID().uuidString), "thread_id": .string(source.id)])
        XCTAssertEqual(wrongProject["total"]?.numberValue, 0)
    }

    func testPlanToolsDeduplicateHandoffAndRequireImplementationEvidence() async throws {
        var plan = CodingPlan(id: UUID(), goal: "Save snapshots", source: "", configuration: .init(planner: planner, reviewers: []))
        let source = ChatSession(id: plan.id.uuidString, projectId: project.id, title: plan.goal, messages: [])
        state.threadStore.upsert(source.summary)
        plan.finish(.draft, text: "Initial design")
        plan.finish(.reconcile, text: "Final design")
        plan.approvedVersionID = plan.versions[0].id
        let childID = UUID().uuidString.lowercased()
        let child = ChatSession(id: childID, projectId: project.id, title: "Implement snapshots", messages: [])
        try state.threadStore.saveCodingPlan(plan, implementation: child.summary)

        let plans = try await state.codingPlanActivities(projectID: project.id)
        let summary = try XCTUnwrap(plans.first)
        XCTAssertEqual(plans.count, 1)
        XCTAssertEqual(summary.threadID, source.id)
        XCTAssertEqual(summary.implementationThreadID, childID)
        XCTAssertEqual(summary.currentVersionID, plan.versions.last?.id)
        XCTAssertEqual(summary.approvedVersionID, plan.versions.first?.id)
        XCTAssertEqual(summary.featureExcerpt, "Initial design")
        XCTAssertEqual(summary.planningStatus, "approved")
        XCTAssertEqual(summary.implementationStatus, "unknown")
        let alias = try await callPlanTool("ide__list_coding_plans", ["thread_id": .string(childID)])
        XCTAssertEqual(alias["plans"]?[0]?["plan_id"]?.stringValue, plan.id.uuidString)

        var task = ProjectTask(projectId: project.id, title: "Implement snapshots", status: .inProgress, sessionKey: childID)
        state.taskBoards[project.id] = TaskBoard(tasks: [task])
        let inProgress = try await state.codingPlanActivities(threadID: source.id)
        XCTAssertEqual(inProgress.first?.implementationStatus, "in_progress")
        task.status = .done
        state.taskBoards[project.id] = TaskBoard(tasks: [task])
        let implemented = try await state.codingPlanActivities(threadID: source.id)
        XCTAssertEqual(implemented.first?.implementationStatus, "implemented")

        state.taskBoards[project.id] = TaskBoard()
        var check = ChatSession(id: UUID().uuidString, projectId: project.id, title: "Check", messages: []).summary
        check.parentThreadId = childID
        check.threadLabel = TaskCompletionCheckLabel.unverified
        state.threadStore.upsert(check)
        let unverified = try await state.codingPlanActivities(threadID: source.id)
        XCTAssertEqual(unverified.first?.implementationStatus, "unknown")
        check.threadLabel = TaskCompletionCheckLabel.verified
        state.threadStore.upsert(check)
        let verified = try await state.codingPlanActivities(threadID: source.id)
        XCTAssertEqual(verified.first?.implementationStatus, "implemented")

        state.threadStore.delete(id: source.id)
        let recovered = try await callPlanTool("ide__list_coding_plan_versions", ["plan_id": .string(plan.id.uuidString)])
        XCTAssertEqual(recovered["total"]?.numberValue, 2)
        XCTAssertEqual(recovered["plan"]?["thread_id"]?.stringValue, childID)
    }

    func testPlanToolsAdvertiseReadOnlyAccessAcrossProviders() throws {
        let names = ["ide__list_coding_plans", "ide__list_coding_plan_versions", "ide__get_coding_plan_version"]
        for provider in [AgentProvider.codex, .claudeCode, .acp, .localAgent] {
            let tools = IDEToolRegistry.tools(for: provider.staticCapabilities, provider: provider)
            for name in names {
                let tool = try XCTUnwrap(tools.first { $0.name == name })
                let hints = try XCTUnwrap(IDEMCPServer.toolDescriptor(tool)["annotations"] as? [String: Bool])
                XCTAssertEqual(hints["readOnlyHint"], true)
                XCTAssertEqual(hints["destructiveHint"], false)
            }
        }
    }

    func testPlanFeatureExcerptUsesScopeAndSkipsCodeExamples() {
        let markdown = """
        # Plugin support
        The host has finished its discussion.
        ## Objective and scope
        Load signed extensions and their contributed views.
        ```swift
        implementationDetail()
        ```
        - Register custom themes.
        ## Verification
        Build the project.
        """
        XCTAssertEqual(AppState.codingPlanExcerpt(markdown, goal: "Plugins"),
                       "Load signed extensions and their contributed views.\n- Register custom themes.")
        XCTAssertEqual(AppState.codingPlanExcerpt(nil, goal: "Plugins"), "Plugins")
    }

    func testPlanToolEmptyResultsAndInvalidSelection() async throws {
        let empty = try await callPlanTool("ide__list_coding_plans", [:])
        XCTAssertEqual(empty["plans"]?.arrayValue, [])
        let plan = CodingPlan(id: UUID(), goal: "Empty debate", source: "", configuration: .init(planner: planner, reviewers: []))
        state.threadStore.upsert(ChatSession(id: plan.id.uuidString, projectId: project.id, title: plan.goal, messages: []).summary)
        try state.threadStore.saveCodingPlan(plan)
        let versions = try await callPlanTool("ide__list_coding_plan_versions", ["plan_id": .string(plan.id.uuidString)])
        XCTAssertEqual(versions["versions"]?.arrayValue, [])
        let corruptID = UUID().uuidString
        state.threadStore.upsert(ChatSession(id: corruptID, projectId: project.id, title: "Damaged", messages: []).summary)
        let corrupt = try XCTUnwrap(state.threadStore.fetch(id: corruptID))
        corrupt.codingPlanData = Data([0])
        try state.threadStore.context.save()
        let recovered = try await callPlanTool("ide__list_coding_plans", [:])
        XCTAssertEqual(recovered["total"]?.numberValue, 1)
        do {
            _ = try await callPlanTool("ide__list_coding_plan_versions", ["plan_id": .string(corruptID)])
            XCTFail("Targeted reads must report corrupt history.")
        } catch IDEToolError.handlerFailed { }

        let invalid: [(String, [String: JSONValue])] = [
            ("ide__list_coding_plan_versions", ["plan_id": .string(UUID().uuidString)]),
            ("ide__get_coding_plan_version", ["plan_id": .string(plan.id.uuidString), "version_id": .string(UUID().uuidString)]),
            ("ide__list_coding_plans", ["project_id": .string("typo")]),
            ("ide__list_coding_plans", ["limit": .number(51)]),
        ]
        for (name, arguments) in invalid {
            do {
                _ = try await callPlanTool(name, arguments)
                XCTFail("Expected invalid arguments for \(name)")
            } catch IDEToolError.invalidArguments { }
        }
    }
}
