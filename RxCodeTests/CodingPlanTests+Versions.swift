import AppKit
import CoreGraphics
import RxCodeChatKit
import SwiftUI
import XCTest
import RxCodeCore
@testable import RxCode

extension CodingPlanTests {
    func testStandaloneStoryBoardMessageInvokesToolAndLinksReplyEvenIfHostOnlyWritesText() async throws {
        var plan = CodingPlan(id: UUID(), goal: "Show checkout", source: "",
                              configuration: .init(planner: planner, hostOverride: host, reviewers: []))
        plan.finish(.draft, text: "Select a product.")
        plan.finish(.reconcile, text: "Select a product and check out.")
        let session = ChatSession(id: plan.id.uuidString, projectId: project.id, title: plan.goal, threadLabel: "Plan")
        state.threadStore.upsert(session.summary)
        try state.threadStore.saveCodingPlan(plan)
        let room = try XCTUnwrap(state.codingPlanRoom(for: session.id))
        let moderator = backend(.claudeCode)
        await answer("Illustrate checkout.", using: moderator)
        // Fail the media planning step before it can reach any configured image provider.
        await answer("Invalid scene array", using: moderator)
        try state.sendCodingPlanMessage(" Story Board! ", to: room, cwd: repo.path)
        await room.task?.value
        let saved = try XCTUnwrap(state.threadStore.codingPlan(for: session.id))
        let version = try XCTUnwrap(saved.versions.last)
        XCTAssertEqual(version.id, plan.versions.last?.id)
        XCTAssertEqual(saved.contributions.last?.storyboardVersionID, version.id)
        XCTAssertEqual(version.pendingStoryboardPrompts, [])
        XCTAssertNotNil(room.storyboardError)
        XCTAssertNil(saved.lastError)
    }

    func testFlowcyStoryboardPresentationIsScopedToDebateTurns() async throws {
        let input: JSONValue = .object(["scenes": .array(["One", "Two", "Three", "Four"].map(JSONValue.string))])
        let event: JSONValue = .object(["id": .string("board"), "name": .string("show_ui"), "arguments": input])
        XCTAssertNil(FlowcyToolCall(event: event, terminalEnabled: false, questionEnabled: false))
        let call = try XCTUnwrap(FlowcyToolCall(event: event, terminalEnabled: false, questionEnabled: true, presentationEnabled: true))
        let turn = BackendSendRequest(streamId: UUID(), prompt: "Story board", cwd: repo.path, sessionId: nil,
                                      model: nil, permissionMode: .plan, isEphemeral: true, clientSessionKey: "debate",
                                      inProcessTools: .init(tools: [IDEToolRegistry.createPlanStoryboard]) { name, arguments in
            XCTAssertEqual(name, IDEToolRegistry.createPlanStoryboard.name)
            XCTAssertEqual(arguments, input)
            return .string("Queued")
        })
        let result = try await call.execute(request: turn, sessionID: "debate", permission: state.permission)
        XCTAssertEqual(result.content, "Queued")
    }

    func testAgentCreatesAndRendersStoryboardOnExistingPlan() async throws {
        var plan = CodingPlan(id: UUID(), goal: "Illustrate checkout", source: "",
                              configuration: .init(planner: planner, reviewers: []))
        plan.finish(.draft, text: "Choose an item and check out.")
        let session = ChatSession(id: plan.id.uuidString, projectId: project.id, title: plan.goal, threadLabel: "Plan")
        state.threadStore.upsert(session.summary)
        try state.threadStore.saveCodingPlan(plan)
        let room = try XCTUnwrap(state.codingPlanRoom(for: session.id))
        let run = UUID()
        room.runID = run
        let tools = CodingPlanQuestions(appState: state, room: room, runID: run)
        let name = IDEToolRegistry.createPlanStoryboard.name
        let advertised = await tools.ideAvailableTools(forSession: session.id)
        XCTAssertTrue(advertised.contains { $0.name == name })
        do {
            _ = try await tools.ideHandleToolCall(name: name, arguments: .object(["scenes": .array([])]), sessionKey: session.id)
            XCTFail("An empty storyboard should be rejected")
        } catch IDEToolError.invalidArguments { }
        let prompts = ["Browse", "Select", "Pay", "Receipt"]
        let arguments = JSONValue.object(["scenes": .array(prompts.map(JSONValue.string))])
        _ = try await tools.ideHandleToolCall(name: name, arguments: arguments, sessionKey: session.id)
        room.plan.finish(.reply, text: "The storyboard follows checkout.", storyboardPrompts: tools.storyboardPrompts)
        let version = try XCTUnwrap(room.plan.versions.last)
        XCTAssertEqual(version.id, plan.versions.last?.id)
        XCTAssertEqual(version.pendingStoryboardPrompts, prompts)

        let sheet = repo.appending(path: "sheet.tiff")
        let data = try XCTUnwrap(NSImage(systemSymbolName: "cart", accessibilityDescription: nil)?.tiffRepresentation)
        try data.write(to: sheet)
        defer { try? FileManager.default.removeItem(at: CodingPlanImages.directory(for: plan.id)) }
        var calls = 0
        try await state.generateStoryboard(room: room, version: version, cwd: repo.path) { prompt in
            calls += 1
            XCTAssertTrue(prompt.contains("Top left: Browse"))
            XCTAssertTrue(prompt.contains("Bottom right: Receipt"))
            return sheet
        }
        let saved = try XCTUnwrap(state.threadStore.codingPlan(for: session.id)?.versions.last)
        XCTAssertEqual(calls, 1)
        XCTAssertNil(saved.pendingStoryboardPrompts)
        let scenes = try XCTUnwrap(saved.storyboard)
        XCTAssertEqual(scenes.map(\.prompt), prompts)
        XCTAssertEqual(Set(scenes.map(\.image)).count, 4)
        XCTAssertTrue(scenes.allSatisfy { NSImage(contentsOf: $0.image) != nil })
        room.runID = nil
        try await checkStoryboardSheet(room: room, sceneID: scenes[0].id)
        room.plan.finish(.reconcile, text: "Check out and see the receipt.")
        XCTAssertEqual(room.plan.versions.last?.storyboard?.map(\.id), scenes.map(\.id))
        tools.close()
        do {
            _ = try await tools.ideHandleToolCall(name: name, arguments: arguments, sessionKey: session.id)
            XCTFail("A closed turn should reject a storyboard")
        } catch is CancellationError { }
    }

    private func checkStoryboardSheet(room: CodingPlanRoom, sceneID: UUID) async throws {
        let bridge = ChatBridge()
        let view = CodingPlanWorkspace(room: room, returnToChat: nil)
            .environment(state!).environment(window!).environment(bridge)
            .frame(width: 1000, height: 720)
        let panel = NSWindow(contentViewController: NSHostingController(rootView: view))
        panel.orderBack(nil)
        defer {
            if let sheet = panel.attachedSheet { panel.endSheet(sheet) }
            panel.orderOut(nil)
        }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &role)
        func find(_ identifier: String, sheet: Bool = false) async throws -> AnyObject {
            let deadline = ContinuousClock.now + .seconds(5)
            repeat {
                let target = sheet ? panel.attachedSheet : panel
                var nodes: [AnyObject] = target.map { [$0] } ?? []
                if let content = target?.contentView { nodes.append(content) }
                var visited = Set<ObjectIdentifier>()
                while let node = nodes.popLast() {
                    guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
                    if node.accessibilityIdentifier?() == identifier { return node }
                    nodes.append(contentsOf: (node.accessibilityChildren?() ?? []).map { $0 as AnyObject })
                    // Native transcript rows host their own SwiftUI accessibility trees.
                    if let view = node as? NSView { nodes.append(contentsOf: view.subviews) }
                }
                try await Task.sleep(for: .milliseconds(50))
            } while ContinuousClock.now < deadline
            throw PlanningTurnError(message: "Missing storyboard control \(identifier)")
        }
        let scene = "coding-plan-storyboard-scene-\(sceneID)"
        _ = try await find(scene)
        let open = try await find("coding-plan-open-storyboard")
        XCTAssertEqual(open.accessibilityPerformPress?(), true)
        _ = try await find(scene, sheet: true)
    }

    func testStoryboardSplitsOddSizedSheetInReadingOrder() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 7, height: 9, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let panels = try CodingPlanImages.panels(of: XCTUnwrap(context.makeImage()))
        XCTAssertEqual(panels.map(\.width), [3, 4, 3, 4])
        XCTAssertEqual(panels.map(\.height), [4, 4, 5, 5])
    }

    func testStoryboardMediaPersistsOnItsPlanVersion() throws {
        var plan = CodingPlan(id: UUID(), goal: "Show the checkout", source: "",
                              configuration: .init(planner: planner, reviewers: []))
        plan.finish(.draft, text: "Select and buy an item.")
        plan.finish(.reconcile, text: "Review the cart before checkout.")
        let source = ChatSession(id: plan.id.uuidString, projectId: project.id, title: plan.goal, threadLabel: "Plan")
        state.threadStore.upsert(source.summary)
        try state.threadStore.saveCodingPlan(plan)
        let room = try XCTUnwrap(state.codingPlanRoom(for: source.id))
        let version = try XCTUnwrap(room.plan.versions.last)
        let still = repo.appending(path: "cart.jpg")
        let clip = repo.appending(path: "checkout.mp4")
        var scenes = (1...4).map { PlanStoryboardScene(prompt: "Scene \($0)", image: still) }
        scenes[2].medium = .video
        scenes[2].video = clip
        try state.saveStoryboard(scenes, versionID: version.id, room: room)

        let saved = try XCTUnwrap(state.threadStore.codingPlan(for: source.id))
        XCTAssertNil(saved.versions.first?.storyboard)
        let restored = try XCTUnwrap(saved.versions.last)
        XCTAssertEqual(restored.storyboard?.map(\.id), scenes.map(\.id))
        XCTAssertEqual(restored.storyboard?.map(\.selectedFile), [still, still, clip, still])
        XCTAssertEqual(restored.storyboard?[2].image, still)
        XCTAssertTrue(CodingPlan.implementationPrompt(for: restored).contains("3. [video] Scene 3 (\(clip.path))"))
    }

    func testDebateStreamsOncePerRoleAndHandsOnlyTheChosenVersionToFreshThread() async throws {
        let writer = backend(.codex), moderator = backend(.claudeCode), critic = backend(.acp)
        let implementer = backend(.flowcy)
        let first = "## Storage\n\nUse a file. Reopen the project."
        await writer.enqueueScript([
            .init(delay: 0, event: .textDelta(first)), .assistantText(first), .result(sessionId: "writer-native")
        ], forCwd: repo.path)
        await answer("Check interrupted writes.", using: moderator)
        await answer("Handle interruptions.\n```suggestion\nUse a file.\n---\nWrite atomically.\n```", using: critic)
        await answer("The revised draft also needs a reload check.", using: critic)
        await answer("## Implementation\n\nWrite atomically and test reopening.", using: moderator)

        let config = CodingPlan.Configuration(planner: planner, hostOverride: host, reviewers: [
            .init(model: reviewer, prompt: "Audit persistence"), .init(model: reviewer, prompt: "Audit reloads")
        ])
        try await state.startCodingPlan(goal: "Persist settings", source: "Original chat marker",
                                        sourceSessionID: "original-chat", configuration: config,
                                        project: project, worktreePath: repo.path, worktreeBranch: "feature", in: window)
        let sourceID = try XCTUnwrap(window.currentSessionId)
        var room = try XCTUnwrap(state.codingPlanRoom(for: sourceID))
        await room.task?.value
        let card = try XCTUnwrap(state.linkedTask(forSessionId: sourceID, projectId: project.id))
        XCTAssertEqual(card.details, "Persist settings")
        XCTAssertEqual(card.sessionKey, sourceID)
        XCTAssertEqual(card.sourceSessionKey, "original-chat")
        XCTAssertTrue(card.agent.planMode)
        XCTAssertEqual(card.agent.planHost, host)
        XCTAssertEqual(card.agent.planReviewers, config.reviewers)
        XCTAssertEqual(card.status, .pendingReview)
        XCTAssertNil(room.plan.lastError)
        XCTAssertNil(room.plan.nextStep)
        XCTAssertEqual(room.plan.contributions.map(\.role), ["Planner", "Host", "Reviewer 1", "Reviewer 2", "Host"])
        XCTAssertEqual(room.plan.versions.map(\.title), ["Planner draft", "Reviewer 1 proposal", "Host plan"])
        XCTAssertEqual(room.plan.versions.first?.markdown, first)
        XCTAssertEqual(room.plan.versions[1].markdown, "## Storage\n\nWrite atomically. Reopen the project.")
        let reviews = await critic.receivedRequests
        XCTAssertEqual(reviews.map(\.model), ["review", "review"])
        XCTAssertEqual(reviews.first?.acpSpec?.id, "test")
        XCTAssertTrue(reviews[0].prompt.contains("Audit persistence"))
        XCTAssertTrue(reviews[1].prompt.contains("Audit reloads"))
        XCTAssertTrue(reviews[1].prompt.contains("Write atomically. Reopen"))
        XCTAssertTrue(reviews[0].prompt.contains("Check interrupted writes."))
        XCTAssertTrue(reviews.allSatisfy { $0.isEphemeral && $0.sessionId == nil && $0.planMode && $0.permissionMode == .plan })
        XCTAssertNotEqual(reviews[0].clientSessionKey, reviews[1].clientSessionKey)

        state.codingPlanRooms.removeAll()
        room = try XCTUnwrap(state.codingPlanRoom(for: sourceID))
        let hostVersion = try XCTUnwrap(room.plan.versions.last)
        try state.reviseCodingPlan(room, base: hostVersion.id, text: "Manually edited plan", askHost: false, cwd: repo.path)
        let edited = try XCTUnwrap(room.plan.versions.last)
        XCTAssertThrowsError(try state.reviseCodingPlan(room, base: hostVersion.id, text: "Stale edit", askHost: false, cwd: repo.path))
        await answer("Newer host-only revision", using: moderator)
        try state.reviseCodingPlan(room, base: edited.id, text: "Another approach", askHost: true, cwd: repo.path)
        await room.task?.value
        XCTAssertEqual(room.plan.versions.last?.markdown, "Newer host-only revision")
        let resultID = UUID().uuidString
        await implementer.enqueueScript([.systemInit(sessionId: resultID), .assistantText("Implemented"), .result(sessionId: resultID)], forCwd: repo.path)
        let implementationModel = AgentModel(provider: .flowcy, id: "implementation", displayName: "Implementation model")
        let stream = await state.implementCodingPlan(room, versionID: edited.id, model: implementationModel, in: window)
        let finished = await state.awaitStreamCompletion(streamId: try XCTUnwrap(stream), timeout: 10, acceptsPartial: false)
        XCTAssertNotNil(finished)
        let requests = await implementer.receivedRequests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.prompt, CodingPlan.implementationPrompt(for: edited))
        XCTAssertNil(request.sessionId)
        XCTAssertTrue(request.history.isEmpty)
        XCTAssertFalse(request.planMode)
        XCTAssertFalse(request.isEphemeral)
        XCTAssertEqual(request.model, implementationModel.id)
        XCTAssertEqual(request.cwd, repo.path)
        XCTAssertEqual(state.threadStore.implementationThreads(for: room.plan.id).map(\.id), [resultID])
        XCTAssertEqual(window.currentSessionId, resultID)
        XCTAssertEqual(state.messages(in: window).filter { $0.role == .user }.map(\.content), [request.prompt])
        XCTAssertEqual(state.threadStore.codingPlan(for: sourceID)?.approvedVersionID, edited.id)
        state.codingPlanRooms.removeAll()
        let archive = try XCTUnwrap(state.codingPlanRoom(for: resultID))
        XCTAssertEqual(archive.plan.approvedVersionID, edited.id)
        XCTAssertEqual(archive.plan.versions.count, 5)
        XCTAssertThrowsError(try state.sendCodingPlanMessage("Change the approved plan", to: archive, cwd: repo.path))
        XCTAssertThrowsError(try state.addCodingPlanReviewer(.init(model: reviewer, prompt: "Another review"), to: archive, cwd: repo.path))
    }

    func testRepeatedImplementationKeepsEachVersionModelAndThinkingLevel() async throws {
        state.selectedEffort = "medium"
        let codex = backend(.codex), claude = backend(.claudeCode)
        var plan = CodingPlan(id: UUID(), goal: "Backup settings", source: "", configuration: .init(planner: planner, reviewers: []))
        plan.finish(.draft, text: "Keep one backup.")
        plan.finish(.reconcile, text: "Keep two backups.")
        let source = ChatSession(id: plan.id.uuidString, projectId: project.id, title: plan.goal, threadLabel: "Plan")
        state.threadStore.upsert(source.summary)
        try state.threadStore.saveCodingPlan(plan)
        state.allSessionSummaries = [source.summary]
        window.currentSessionId = source.id
        let room = try XCTUnwrap(state.codingPlanRoom(for: source.id))

        func run(_ version: CodingPlan.Version, from room: CodingPlanRoom, model: AgentModel,
                 effort: String, using backend: MockAgentBackend) async throws -> String {
            let id = UUID().uuidString
            await backend.enqueueScript([.systemInit(sessionId: id), .assistantText("Implemented."), .result(sessionId: id)], forCwd: repo.path)
            let stream = await state.implementCodingPlan(room, versionID: version.id, model: model, effort: effort, in: window)
            let completed = await state.awaitStreamCompletion(streamId: try XCTUnwrap(stream), timeout: 10, acceptsPartial: false)
            XCTAssertNotNil(completed)
            let request = await backend.receivedRequests.last
            let prompt = CodingPlan.implementationPrompt(for: version)
            // Providers with inline project instructions prefix the exact user request.
            XCTAssertTrue(request?.prompt == prompt || request?.prompt.hasSuffix("\n\nUser request:\n" + prompt) == true)
            XCTAssertEqual(request?.model, model.id)
            XCTAssertEqual(request?.history.isEmpty, true)
            XCTAssertEqual(window.currentSessionId, id)
            return id
        }

        let first = try await run(plan.versions[0], from: room, model: planner, effort: "high", using: codex)
        let firstRequest = await codex.receivedRequests.last
        XCTAssertEqual(firstRequest?.effort, "high")
        let check = ChatSession(id: "verified", projectId: project.id, title: "Verified", parentThreadId: first,
                                threadLabel: TaskCompletionCheckLabel.verified)
        state.threadStore.upsert(check.summary)
        window.currentSessionId = source.id
        let second = try await run(plan.versions[1], from: room, model: host, effort: "max", using: claude)
        let secondRequest = await claude.receivedRequests.last
        XCTAssertEqual(secondRequest?.effort, "max")
        XCTAssertEqual(state.threadStore.fetch(id: first)?.effort, "high")
        XCTAssertEqual(state.threadStore.fetch(id: second)?.effort, "max")
        XCTAssertEqual(state.threadStore.implementationThreads(for: plan.id).map(\.id), [second, first])
        XCTAssertEqual(state.codingPlanRoom(for: first)?.plan.approvedVersionID, plan.versions[0].id)
        XCTAssertEqual(state.codingPlanRoom(for: second)?.plan.approvedVersionID, plan.versions[1].id)
        let summary = try await state.codingPlanActivities(threadID: source.id).first
        XCTAssertEqual(summary?.implementationStatus, "unknown")
        XCTAssertEqual(summary?.linkedImplementationIDs, [second, first])
        let earlier = try await state.codingPlanActivities(threadID: first).first
        XCTAssertEqual(earlier?.implementationStatus, "implemented")
        XCTAssertEqual(earlier?.approvedVersionID, plan.versions[0].id)

        let implementation = try XCTUnwrap(state.codingPlanRoom(for: second))
        let third = try await run(plan.versions[0], from: implementation, model: planner, effort: "max", using: codex)
        let thirdRequest = await codex.receivedRequests.last
        XCTAssertEqual(thirdRequest?.effort, "medium")
        let afterRetry = try await state.codingPlanActivities(threadID: source.id).first
        XCTAssertEqual(afterRetry?.implementationStatus, "implemented")
        XCTAssertNil(state.threadStore.fetch(id: third)?.effort)
        let groups = HistoryListView.planGroups(in: state.threadStore.implementationThreads(for: plan.id).map {
            HistoryListView.DisplaySession(summary: $0, isBackgroundStreaming: false, projectName: nil)
        } + [.init(summary: source.summary, isBackgroundStreaming: false, projectName: nil)])
        XCTAssertEqual(groups.map(\.id), [source.id])
        XCTAssertEqual(Set(groups.first?.runs.map(\.id) ?? []), [first, second, third])
    }

    func testEarlierDebatesRecoverTheirExactMessageVersionLinks() throws {
        var plan = CodingPlan(id: UUID(), goal: "Persist preferences", source: "", configuration:
            .init(planner: planner, reviewers: [.init(model: reviewer, prompt: "Review writes")]))
        plan.finish(.draft, text: "Save settings.")
        plan.finish(.moderate, text: "Host answer")
        plan.finish(.review(0), text: "```suggestion\nSave settings.\n---\nSave atomically.\n```")
        plan.finish(.reconcile, text: "Host answer")
        plan.edit(markdown: "My version")
        let expected = plan.versions.map(\.id)
        for index in plan.contributions.indices { plan.contributions[index].versionID = nil }
        var decoded = try JSONDecoder().decode(CodingPlan.self, from: JSONEncoder().encode(plan))
        decoded.restoreVersionLinks()
        XCTAssertEqual(decoded.contributions.map(\.versionID), [expected[0], nil, expected[1], expected[2], expected[3]])
    }

    func testReloadKeepsQuotedPlanTextInItsOwnChatBubble() {
        var plan = CodingPlan(id: UUID(), goal: "Edit", source: "", configuration: .init(planner: planner, reviewers: []))
        plan.finish(.draft, text: "Draft")
        plan.finish(.reconcile, text: "Final")
        plan.contributions.append(.init(role: "You", model: nil, text: "Edited the implementation plan."))
        plan.finish(.reply, text: "Save two copies.")
        plan.edit(markdown: "Manual edit")
        plan.contributions.append(.init(role: "You", model: nil, text: "How should we store it?"))
        plan.finish(.reply, text: "Save two copies.")
        plan.finish(.revise("Add backups"), text: "Save two copies.")
        let links = plan.contributions.map(\.versionID)
        plan.restoreVersionLinks()
        XCTAssertEqual(plan.contributions.map(\.versionID), links)
    }

    func testSuggestionsRequireCompletedUniqueNonoverlappingQuotes() {
        let review = CodingPlanReview("""
        Findings
        ```suggestion
        one
        ---
        ONE
        ```
        ```suggestion
        repeat
        ---
        duplicate
        ```
        ```suggestion
        on
        ---
        overlapping
        ```
        ```suggestion
        two
        ---
        unfinished
        """)
        let result = review.applying(to: "one two repeat repeat")
        XCTAssertEqual(result.markdown, "ONE two repeat repeat")
        XCTAssertEqual(result.edits.count, 1)
        XCTAssertEqual(review.commentary, "Findings")
    }

    func testReviewExplanationsRenderAsSeparateMarkdownQuotesAfterReload() throws {
        let review = """
        <!-- Keep the **published revision**. -->
        ```suggestion
        Remove expired versions.
        ---
        Keep published versions.
        ```
        <!--
        Test the `101st` save.
        Check the recipient URL.
        -->
        ```suggestion
        Check the link.
        ---
        Check the link after pruning.
        ```
        > Verify the résumé metadata.
        """
        var plan = CodingPlan(id: UUID(), goal: "Review history", source: "", configuration:
            .init(planner: planner, reviewers: [.init(model: reviewer, prompt: "Check retention")]))
        plan.finish(.draft, text: "Remove expired versions. Check the link.")
        plan.finish(.review(0), text: review)
        let saved = try JSONDecoder().decode(CodingPlan.self, from: JSONEncoder().encode(plan))
        let message = try XCTUnwrap(saved.contributions.last)
        let version = try XCTUnwrap(saved.versions.last)
        let first = "> Keep the **published revision**."
        let second = "> Test the `101st` save.\n> Check the recipient URL."
        let expected = [first, second, "> Verify the résumé metadata."].joined(separator: "\n\n")
        let commentary = CodingPlanReview(message.text).commentary
        XCTAssertEqual(CodingPlanReview.feedbackMarkdown(commentary, streaming: true), expected)
        XCTAssertEqual(CodingPlanReview.feedbackMarkdown(commentary), expected)
        XCTAssertEqual(version.edits.compactMap(\.comment).map { CodingPlanReview.feedbackMarkdown($0) }, [first, second])
        XCTAssertEqual(version.markdown, "Keep published versions. Check the link after pruning.")
    }

    func testStreamingReviewDelimitersAndLiteralCode() {
        for prefix in ["<", "<!", "<!-", "<!--", "<!-- "] {
            XCTAssertEqual(CodingPlanReview.feedbackMarkdown(prefix, streaming: true), "")
        }
        for suffix in ["", " ", " -", " --", " -->"] {
            XCTAssertEqual(CodingPlanReview.feedbackMarkdown("<!-- Keep **history**" + suffix, streaming: true),
                           "> Keep **history**")
        }
        let code = "Use `<!-- inline -->` here.\n\n```html\n<!-- literal -->\n```"
        let review = code + "\n\n<!-- First --> <!-- Second -->"
        XCTAssertEqual(CodingPlanReview.feedbackMarkdown(review), code + "\n\n> First\n\n> Second")

        let suggested = CodingPlanReview("> First\n```suggestion\n<!-- old -->\n---\n<!-- new -->\n```\n> Second")
        XCTAssertEqual(suggested.commentary, "> First\n\n> Second")
        XCTAssertEqual(suggested.applying(to: "<!-- old -->").markdown, "<!-- new -->")
    }

    func testInlineReviewCommentsSurviveReloadAndStayWithTheirPassage() throws {
        let id = UUID()
        let session = ChatSession(id: id.uuidString, projectId: project.id, title: "Review", messages: [])
        state.threadStore.upsert(session.summary)
        var plan = CodingPlan(id: id, goal: "Review", source: "", configuration:
            .init(planner: planner, reviewers: [.init(model: reviewer, prompt: "Review")]))
        plan.finish(.draft, text: "👩‍💻 Keep one and two. Remove this.")
        plan.finish(.review(0), text: """
        This is redundant.
        ```suggestion
         Remove this.
        ---
        ```
        Use the same term here.
        ```suggestion
        two
        ---
        one
        ```
        """)
        let room = CodingPlanRoom(plan)
        let proposal = try XCTUnwrap(plan.versions.last)
        XCTAssertEqual(proposal.markdown, "👩‍💻 Keep one and one.")
        XCTAssertEqual(proposal.edits.map(\.comment), ["Use the same term here.", "This is redundant."])
        let source = proposal.markdown as NSString
        XCTAssertEqual(proposal.edits[0].range, source.range(of: "one", options: .backwards))
        XCTAssertEqual(proposal.edits[1].range, NSRange(location: source.length, length: 0))
        try state.addCodingPlanComment(" Keep this wording. ", to: 0, in: proposal.id, room: room)
        let stored = try XCTUnwrap(state.threadStore.codingPlan(for: id.uuidString)?.versions.last)
        XCTAssertEqual(stored.edits[0].userComments, ["Keep this wording."])
        XCTAssertNil(stored.edits[1].userComments)
        XCTAssertEqual(stored.markdown, proposal.markdown)
        XCTAssertThrowsError(try state.addCodingPlanComment(" ", to: 0, in: proposal.id, room: room))
        XCTAssertThrowsError(try state.addCodingPlanComment("Stale", to: 3, in: proposal.id, room: room))

        // Strip the new optional fields to exercise existing debates on disk.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(plan)) as? [String: Any])
        var versions = try XCTUnwrap(json["versions"] as? [[String: Any]])
        versions[1]["edits"] = proposal.edits.map { ["original": $0.original, "replacement": $0.replacement] }
        json["versions"] = versions
        var legacy = try JSONDecoder().decode(CodingPlan.self, from: JSONSerialization.data(withJSONObject: json))
        legacy.restoreVersionLinks()
        XCTAssertEqual(legacy.versions.last?.edits, proposal.edits)
        versions[1].removeValue(forKey: "edits")
        json["versions"] = versions
        var untracked = try JSONDecoder().decode(CodingPlan.self, from: JSONSerialization.data(withJSONObject: json))
        untracked.restoreVersionLinks()
        XCTAssertEqual(untracked.versions.last?.edits, proposal.edits)
    }

    func testManualAndHostRevisionsRoundTripExactMarkdownWithComments() throws {
        var plan = CodingPlan(id: UUID(), goal: "Edit", source: "", configuration: .init(planner: planner, reviewers: []))
        let original = "# Plan\n\nKeep 📝 then remove this paragraph.\n\n- Finish now."
        let revised = "# Plan\n\nKeep 📝 then **save twice**.\n\n- Finish later.\n"
        plan.finish(.draft, text: original)
        plan.edit(markdown: revised, comment: "Exercise recovery.")
        plan.finish(.revise("Check the reload."), text: revised + "\nReload.")
        for (index, note) in [(1, "Exercise recovery."), (2, "Check the reload.")] {
            let version = plan.versions[index]
            let restored = NSMutableString(string: version.markdown)
            XCTAssertFalse(version.edits.isEmpty)
            for edit in version.edits.reversed() {
                let range = try XCTUnwrap(edit.range)
                XCTAssertEqual(restored.substring(with: range), edit.replacement)
                XCTAssertEqual(edit.userComments, [note])
                restored.replaceCharacters(in: range, with: edit.original)
            }
            XCTAssertEqual(restored as String, plan.versions[index - 1].markdown)
        }
        XCTAssertEqual(CodingPlan.implementationPrompt(for: plan.versions[1]), "Implement this approved plan and verify the result.\n\n" + revised)
    }
}
