import AppKit
import XCTest
import RxCodeCore
@testable import RxCode

extension CodingPlanTests {
    func designFixture() throws -> DesignMock {
        let url = try XCTUnwrap(Bundle(for: CodingPlanTests.self).url(forResource: "sample.rxdesign", withExtension: "json"))
        return try DesignMock.load(Data(contentsOf: url))
    }

    func savedDesignRoom(
        model: AgentModel? = nil,
        markdown: String = "Show a library.",
        designPlatform: DesignPlatform? = nil
    ) throws -> CodingPlanRoom {
        let id = UUID()
        let session = ChatSession(id: id.uuidString, projectId: project.id, title: "Design test", messages: [],
                                  threadLabel: ChatSession.codingPlanLabel)
        state.threadStore.upsert(session.summary)
        var plan = CodingPlan(id: id, goal: "Read a book", source: "", configuration: .init(planner: model ?? planner, reviewers: []))
        plan.designPlatform = designPlatform
        plan.finish(.draft, text: markdown)
        plan.finish(.reconcile, text: markdown)
        try state.threadStore.saveCodingPlan(plan)
        return try XCTUnwrap(state.codingPlanRoom(for: id.uuidString))
    }

    func fenced(_ json: String) -> String { DesignReply.fence + "\n" + json + "\n" + DesignReply.endFence }

    func makeWebPayload(
        title: String,
        entryRoute: String = "/",
        routes: [WebDesignRoute],
        files: [String: String],
        deletedFiles: [String] = [],
        reply: String? = nil
    ) -> WebDesignCandidatePayload {
        WebDesignCandidatePayload(
            title: title,
            entryRoute: entryRoute,
            routes: routes,
            files: files.sorted(by: { $0.key < $1.key }).map { .init(path: $0.key, content: $0.value) },
            deletedFiles: deletedFiles.isEmpty ? nil : deletedFiles,
            reply: reply
        )
    }

    func fencedWeb(_ payload: WebDesignCandidatePayload) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = String(decoding: try encoder.encode(payload), as: UTF8.self)
        return WebDesignCandidatePayload.fence + "\n" + json + "\n" + WebDesignCandidatePayload.endFence
    }

    func isolatedWebStoreRoot() -> URL {
        let root = repo.appending(path: "WebAppSupport-\(UUID().uuidString)", directoryHint: .isDirectory)
        state.threadStore = .inMemory(baseURL: root)
        return root
    }

    func testDesignFencesStreamLimitAndRetry() throws {
        let outline = DesignOutline(try designFixture())
        let valid = fenced(outline.json)
        XCTAssertEqual(try DesignReply.decode(DesignOutline.self, from: valid).startScreenID, "home")
        for bad in [outline.json, valid + "\n" + valid, fenced("{oops}"), "extra\n" + valid] {
            XCTAssertThrowsError(try DesignReply.decode(DesignOutline.self, from: bad))
        }
        XCTAssertNoThrow(try DesignReply.checkStreamingSize(fenced(String(repeating: "x", count: 8192))))
        XCTAssertThrowsError(try DesignReply.checkStreamingSize(DesignReply.fence + "\n" + String(repeating: "é", count: 4097)))
        let retry = CodingPlan.designRetryPrompt("Draw a library", error: DesignFormatError("Duplicate node favorites"))
        XCTAssertTrue(retry.contains("Draw a library") && retry.contains("Duplicate node favorites"))
    }

    func testDesignFollowUpSteersAndPublishesInTheSameRun() async throws {
        let room = try savedDesignRoom(designPlatform: .iOS)
        try state.startDesignFromScratch(room: room)
        let base = try XCTUnwrap(room.designVersions.last)
        let mock = try XCTUnwrap(base.mock)
        let writer = backend(.codex)
        await writer.setAcceptsSteering(true)
        let gate = await holdDesignOutline(mock, in: room, using: writer)
        defer { gate.finish(); state.stopDesign(room) }
        try await waitForDesignSteering(in: room)

        let screen = try XCTUnwrap(mock.screens.first)
        let note = DesignComment(planID: room.plan.id, versionID: base.id, screenID: screen.id,
                                 nodeID: screen.root.id, nodeLabel: "Screen", text: "Keep the header centered.")
        try state.addDesignComment(note, room: room)
        await answer(fenced(DesignReply.json(screen)), using: writer)
        state.reworkDesign(room: room, baseVersionID: base.id, commentIDs: [note.id], message: "Use a smaller title.", cwd: repo.path)
        await room.designSteerTask?.value
        let steered = await writer.steeredPrompts
        XCTAssertEqual(steered.count, 1)
        XCTAssertTrue(steered.first?.contains(note.text) == true)
        XCTAssertEqual(room.plan.designChat?.last?.text, "Use a smaller title.")
        XCTAssertTrue(room.designQueue.isEmpty)

        gate.finish()
        await room.designTask?.value
        XCTAssertEqual(room.designVersions.count, 2)
        XCTAssertEqual(room.designComments.first?.status, .sent)
        let prompts = await writer.receivedRequests.map(\.prompt)
        XCTAssertEqual(prompts.count, 2)
        XCTAssertTrue(prompts.last?.contains("Use a smaller title.") == true)
    }

    func testDesignDeclinedSteerQueuesAndSendsAfterPublication() async throws {
        let room = try savedDesignRoom(designPlatform: .iOS)
        try state.startDesignFromScratch(room: room)
        let base = try XCTUnwrap(room.designVersions.last)
        let mock = try XCTUnwrap(base.mock)
        let writer = backend(.codex)
        let gate = await holdDesignOutline(mock, in: room, using: writer)
        defer { gate.finish(); state.stopDesign(room) }
        try await waitForDesignSteering(in: room)
        await answer(fenced(DesignOutline(mock).json), using: writer)
        state.reworkDesign(room: room, baseVersionID: base.id, commentIDs: [], message: "Tighten the spacing.", cwd: repo.path)
        await room.designSteerTask?.value

        let declines = await writer.declinedSteerCount
        XCTAssertEqual(declines, 1)
        XCTAssertEqual(room.designQueue.map(\.message.text), ["Tighten the spacing."])
        XCTAssertEqual(state.threadStore.codingPlan(for: room.plan.id.uuidString)?.queuedDesignSubmissions?.first?.id, room.designQueue.first?.id)
        XCTAssertEqual(room.plan.designChat?.filter(\.isUser).map(\.text), ["Refine the design."])
        gate.finish()
        await room.designTask?.value
        await room.designTask?.value
        XCTAssertEqual(room.designVersions.count, 3)
        XCTAssertTrue(room.designQueue.isEmpty)
        XCTAssertEqual(room.plan.designChat?.filter(\.isUser).map(\.text), ["Refine the design.", "Tighten the spacing."])
    }

    func testNativeImageQueueReopensWithClaude() async throws {
        try await checkReopenedImage(platform: .iOS, model: host, type: .png)
    }

    func testWebImageQueueReopensWithCodex() async throws {
        try await checkReopenedImage(platform: .web, model: planner, type: .jpeg)
    }

    private func checkReopenedImage(platform: DesignPlatform, model: AgentModel, type: NSBitmapImageRep.FileType) async throws {
        let original = model.provider == .codex ? host : planner
        let room = try savedDesignRoom(model: original, designPlatform: platform)
        let web = platform == .web
        if web {
            let metadata = WebDesignVersionMetadata(
                title: "Home", entryRoute: "/", routes: [.init(name: "Home", path: "/")],
                sourceFolderPath: repo.path, snapshotPath: nil, fileFingerprints: [:], dependencyVersions: [:],
                routeElementIDs: ["/": ["hero-heading"]], elementLabels: ["hero-heading": "Title"]
            )
            _ = try state.threadStore.saveWebDesignVersion(metadata: metadata, planID: room.plan.id)
            state.loadDesigns(room)
        } else { try state.startDesignFromScratch(room: room) }
        let base = try XCTUnwrap(room.designVersions.last)
        let comment = DesignComment(planID: room.plan.id, versionID: base.id, screenID: web ? "/" : "screen-1",
                                    nodeID: web ? "hero-heading" : "screen-1-root", nodeLabel: "Title",
                                    text: "Preserve the title", source: web ? .web : .canvas)
        try state.addDesignComment(comment, room: room)
        let initial = backend(original.provider)
        let selected = backend(model.provider)
        state.reasoningLevelsByProvider[model.provider] = .levels(["high"])
        for _ in 0..<2 { await answer("Invalid first draft", using: initial) }
        for _ in 0..<4 { await answer("Invalid design", using: selected) }

        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let bytes = try XCTUnwrap(bitmap.representation(using: type, properties: [:]))
        let path = repo.appending(path: web ? "reference.jpg" : "reference.png")
        try bytes.write(to: path)
        let image = try DesignRequestSettings.load(path)
        defer { try? FileManager.default.removeItem(atPath: image.path) }
        try FileManager.default.removeItem(at: path)
        XCTAssertTrue(state.reworkDesign(room: room, commentIDs: [], message: "Earlier", cwd: repo.path))
        room.designFiles = [image]
        try state.setDesignModel(model, room: room)
        try state.setDesignEffort("high", room: room)
        XCTAssertTrue(state.reworkDesign(room: room, baseVersionID: base.id, commentIDs: [comment.id],
                                          message: "Use reference", cwd: repo.path))
        XCTAssertEqual(room.designQueue.count, 1)
        try state.setDesignModel(nil, room: room)
        await room.designTask?.value
        await room.designTask?.value
        let plan = try XCTUnwrap(state.threadStore.codingPlan(for: room.plan.id.uuidString))
        let reopened = CodingPlanRoom(plan)
        XCTAssertNotNil(reopened.designError)
        XCTAssertEqual(reopened.lastDesignReworkRequest?.baseVersionID, base.id)
        XCTAssertEqual(reopened.lastDesignReworkRequest?.commentIDs, [comment.id])
        XCTAssertEqual(reopened.lastDesignReworkRequest?.settings?.model, model)
        XCTAssertEqual(reopened.lastDesignReworkRequest?.settings?.files.first?.path, image.path)
        XCTAssertEqual(reopened.plan.designModel, original)
        state.retryDesign(room: reopened, cwd: repo.path)
        await reopened.designTask?.value
        let requests = await selected.receivedRequests
        XCTAssertEqual(requests.count, 4)
        for request in requests {
            XCTAssertEqual(request.model, model.id)
            XCTAssertEqual(request.effort, "high")
            XCTAssertTrue(request.prompt.contains("Preserve the title"))
            XCTAssertFalse(request.prompt.contains(image.path))
            let payload = try XCTUnwrap(request.images.first)
            XCTAssertEqual(payload.data, bytes)
            XCTAssertEqual(payload.mimeType, web ? "image/jpeg" : "image/png")
            XCTAssertEqual(payload.codexInput["url"]?.stringValue, "data:\(payload.mimeType);base64,\(bytes.base64EncodedString())")
            XCTAssertEqual((payload.claudeInput["source"] as? [String: String])?["data"], bytes.base64EncodedString())
        }
        let firstRequests = await initial.receivedRequests
        XCTAssertEqual(firstRequests.count, 2)
        XCTAssertTrue(firstRequests.allSatisfy { $0.images.isEmpty })
    }

    func testUnsupportedDesignFileLeavesSubmissionUnsent() throws {
        let file = repo.appending(path: "broken.png")
        try Data("not a PNG".utf8).write(to: file)
        XCTAssertThrowsError(try DesignRequestSettings.load(file))
        let oversized = repo.appending(path: "large.txt")
        try Data(repeating: 65, count: 4 * 1024 * 1024 + 1).write(to: oversized)
        XCTAssertThrowsError(try DesignRequestSettings.load(oversized))

        let room = try savedDesignRoom(designPlatform: .iOS)
        try state.startDesignFromScratch(room: room)
        let version = try XCTUnwrap(room.designVersions.last?.id)
        let image = Attachment(type: .image, name: "brief.png", path: file.path, fileSize: 9).dto
        room.designFiles = [image]
        try state.setDesignModel(reviewer, room: room)
        let before = room.plan.designChat?.count
        XCTAssertFalse(state.reworkDesign(room: room, baseVersionID: version, commentIDs: [], message: "Keep my draft", cwd: repo.path))
        XCTAssertTrue(room.designFileError?.contains("brief.png") == true)
        XCTAssertEqual(room.designFiles.first?.id, image.id)
        XCTAssertEqual(room.designVersions.last?.id, version)
        XCTAssertEqual(room.plan.designChat?.count, before)
        XCTAssertTrue(room.designQueue.isEmpty)
    }

    func testDesignQueuedFilesAndAgentSurviveRetry() async throws {
        let room = try savedDesignRoom(designPlatform: .iOS)
        try state.startDesignFromScratch(room: room)
        let base = try XCTUnwrap(room.designVersions.last)
        let mock = try XCTUnwrap(base.mock)
        let writer = backend(.codex)
        await writer.setAcceptsSteering(true)
        let gate = await holdDesignOutline(mock, in: room, using: writer)
        defer { gate.finish(); state.stopDesign(room) }
        try await waitForDesignSteering(in: room)
        let file = repo.appending(path: "brief.txt")
        try "Use olive green".write(to: file, atomically: true, encoding: .utf8)
        room.designFiles = [try DesignRequestSettings.load(file)]
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try DesignRequestSettings.load(file))
        let other = backend(.acp)
        state.recordACPThinkingLevels(.levels(["deep"]), clientId: "test", model: "review")
        try state.setDesignModel(reviewer, room: room)
        try state.setDesignEffort("deep", room: room)
        for _ in 0..<4 { await answer("Invalid", using: other) }
        XCTAssertTrue(state.reworkDesign(room: room, baseVersionID: base.id, commentIDs: [], message: "Update", cwd: repo.path))
        XCTAssertTrue(room.designFiles.isEmpty)
        XCTAssertEqual(room.designQueue.first?.message.settings?.baseID, base.id)
        try state.setDesignModel(nil, room: room)
        gate.finish()
        await room.designTask?.value
        await room.designTask?.value
        state.retryDesign(room: room, cwd: repo.path)
        await room.designTask?.value
        let requests = await other.receivedRequests
        XCTAssertEqual(requests.count, 4)
        XCTAssertTrue(requests.allSatisfy { $0.model == "review" && $0.effort == "deep" && $0.prompt.contains("Use olive green") })
        XCTAssertEqual(room.plan.designModel, planner)
    }

    func testDesignInterruptSendsTheSelectedQueuedMessage() async throws {
        let room = try savedDesignRoom(designPlatform: .iOS)
        try state.startDesignFromScratch(room: room)
        let base = try XCTUnwrap(room.designVersions.last)
        let mock = try XCTUnwrap(base.mock)
        let writer = backend(.codex)
        let gate = await holdDesignOutline(mock, in: room, using: writer)
        defer { gate.finish(); state.stopDesign(room) }
        try await waitForDesignSteering(in: room)

        state.reworkDesign(room: room, commentIDs: [], message: "Change the label.", cwd: repo.path)
        state.reworkDesign(room: room, commentIDs: [], message: "Send this first.", cwd: repo.path)
        await room.designSteerTask?.value
        let second = try XCTUnwrap(room.designQueue.last?.id)
        let oldTask = try XCTUnwrap(room.designTask)
        await answer(fenced(DesignOutline(mock).json), using: writer)
        await answer(fenced(DesignOutline(mock).json), using: writer)
        state.interruptAndSendDesign(second, room: room)
        gate.finish()
        await oldTask.value
        XCTAssertNotEqual(room.designRunID, nil)
        XCTAssertEqual(room.designVersions.map(\.id), [base.id])
        XCTAssertEqual(room.plan.designChat?.filter(\.isUser).last?.text, "Send this first.")
        XCTAssertEqual(room.designQueue.map(\.message.text), ["Change the label."])
        await room.designTask?.value
        await room.designTask?.value
        XCTAssertEqual(room.plan.designChat?.filter(\.isUser).map(\.text), ["Refine the design.", "Send this first.", "Change the label."])
    }

    private func holdDesignOutline(_ mock: DesignMock, in room: CodingPlanRoom,
                                   using writer: MockAgentBackend) async -> AsyncStream<Void>.Continuation {
        let (stream, gate) = AsyncStream<Void>.makeStream()
        await writer.enqueueScript([
            .assistantText(fenced(DesignOutline(mock).json)),
            .result(sessionId: "design", sideEffect: { for await _ in stream { break } })
        ], forCwd: repo.path)
        state.reworkDesign(room: room, commentIDs: [], message: "Refine the design.", cwd: repo.path)
        return gate
    }

    private func waitForDesignSteering(in room: CodingPlanRoom) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while room.designSteeringStreamID == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(room.designSteeringStreamID)
    }

    func testDesignGenerationRetryFailureAndSelectiveRework() async throws {
        let room = try savedDesignRoom(designPlatform: .iOS), mock = try designFixture()
        let backend = backend(.codex)
        XCTAssertNil(room.plan.designEffort)
        state.reasoningLevelsByProvider[.codex] = .levels(["high"])
        try state.setDesignEffort("high", room: room)
        await answer(fenced(DesignOutline(mock).json), using: backend)
        for s in mock.screens { await answer(fenced(DesignReply.json(s)), using: backend) }
        state.generateDesign(room: room, cwd: repo.path)
        await room.designTask?.value
        let first = try XCTUnwrap(room.designVersions.first, room.designError ?? "")
        try state.approveDesign(first.id, room: room)
        for _ in 0..<2 { await answer("Invalid", using: backend) }
        state.generateDesign(room: room, cwd: repo.path)
        await room.designTask?.value
        XCTAssertEqual(room.designVersions.map(\.id), [first.id])
        XCTAssertEqual(room.plan.approvedDesignVersionID, first.id)
        XCTAssertTrue(room.designError?.contains("one fenced") == true)
        let requests = await backend.receivedRequests
        XCTAssertTrue(requests.allSatisfy { $0.effort == "high" })
        XCTAssertTrue(requests.last?.prompt.contains("Return exactly one fenced") == true)
        let c = DesignComment(planID: room.plan.id, versionID: first.id, screenID: "home", nodeID: "favorites", nodeLabel: "", text: "Rename the toggle")
        try state.addDesignComment(c, room: room)
        let designerBackend = self.backend(.acp)
        let revision = room.revision
        try state.setDesignModel(reviewer, room: room)
        XCTAssertNil(room.plan.designEffort)
        state.recordACPThinkingLevels(.levels(["deep"]), clientId: "test", model: "review")
        XCTAssertThrowsError(try state.setDesignEffort("high", room: room))
        try state.setDesignEffort("deep", room: room)
        XCTAssertEqual(room.revision, revision)
        let stored = try XCTUnwrap(state.threadStore.codingPlan(for: room.plan.id.uuidString))
        XCTAssertEqual(stored.designModel, reviewer)
        XCTAssertEqual(stored.designEffort, "deep")
        XCTAssertEqual(stored.configuration.host, planner)
        var home = mock.screens[0]
        home.root.children[0].props["label"] = "Favorite books"
        await answer(fenced(DesignOutline(mock).json), using: designerBackend)
        await answer(fenced(DesignReply.json(home)), using: designerBackend)
        state.reworkDesign(room: room, commentIDs: [c.id], cwd: repo.path)
        await room.designTask?.value
        let last = try XCTUnwrap(room.designVersions.last, room.designError ?? "")
        XCTAssertEqual(last.number, 2)
        XCTAssertEqual(last.mock?.screens, [home] + mock.screens.dropFirst())
        XCTAssertEqual(room.designComments.first?.status, .sent)
        XCTAssertEqual(room.designComments.first?.versionID, first.id)
        XCTAssertNil(room.plan.approvedDesignVersionID)
        let after = await backend.receivedRequests
        XCTAssertEqual(after.count, requests.count)
        let refinementRequests = await designerBackend.receivedRequests
        XCTAssertEqual(refinementRequests.map(\.model), ["review", "review"])
        XCTAssertEqual(refinementRequests.map(\.effort), ["deep", "deep"])
        try state.setDesignModel(nil, room: room)
        XCTAssertEqual(state.threadStore.codingPlan(for: room.plan.id.uuidString)?.designModel, planner)
        XCTAssertEqual(room.plan.designEffort, "high")
        try state.setDesignEffort(nil, room: room)
        XCTAssertNil(state.threadStore.codingPlan(for: room.plan.id.uuidString)?.designEffort)
    }

    func testDesignApprovalHandoffAndLegacyPlan() async throws {
        let room = try savedDesignRoom(), mock = try designFixture()
        let version = try XCTUnwrap(room.plan.versions.last)
        let data = try JSONEncoder().encode(room.plan)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("approvedDesignVersionID"))
        XCTAssertNil(try JSONDecoder().decode(CodingPlan.self, from: data).approvedDesignVersionID)
        XCTAssertEqual(CodingPlan.implementationPrompt(for: version, design: nil), "Implement this approved plan and verify the result.\n\n" + version.markdown)
        let design = try state.threadStore.saveDesignVersion(mock, planID: room.plan.id)
        try state.approveDesign(design.id, room: room)
        let prompt = CodingPlan.implementationPrompt(for: version, design: design)
        XCTAssertTrue(prompt.contains(design.json) && prompt.contains("Library (home)"))
        let speaker = backend(.codex)
        window.currentSessionId = room.plan.id.uuidString
        let nextID = UUID().uuidString
        await speaker.enqueueScript([.systemInit(sessionId: nextID), .assistantText("Implemented"), .result(sessionId: nextID)], forCwd: repo.path)
        let started = await state.implementCodingPlan(room, versionID: version.id, model: planner, in: window)
        XCTAssertNotNil(started)
        if let key = window.currentSessionId { await state.sessionStates[key]?.streamTask?.value }
        let requests = await speaker.receivedRequests
        XCTAssertTrue(requests.last?.prompt.contains(design.json) == true)
        let key = try XCTUnwrap(window.currentSessionId)
        XCTAssertEqual(state.sessionStates[key]?.messages.first(where: { $0.role == .user })?.content,
                       "Implement plan v2 with approved design v1.")
        let child = try XCTUnwrap(state.threadStore.codingPlan(for: key))
        XCTAssertEqual(child.approvedDesignVersionID, design.id)
        state.threadStore.delete(id: room.plan.id.uuidString)
        XCTAssertNotNil(try state.threadStore.designVersion(id: design.id))
        state.threadStore.delete(id: key)
        XCTAssertNil(try state.threadStore.designVersion(id: design.id))
    }

    func testClaudeTranscriptRestoresThePinnedDesignHandoffAfterReopening() async throws {
        let room = try savedDesignRoom(), store = state.threadStore
        let saved = try store.saveDesignVersion(designFixture(), planID: room.plan.id)
        var plan = room.plan
        let version = try XCTUnwrap(plan.versions.last)
        plan.approvedVersionID = version.id
        plan.approvedDesignVersionID = saved.id
        let child = ChatSession(id: UUID().uuidString, projectId: project.id, title: "Implement", messages: [],
                                origin: .cliBacked, parentThreadId: plan.id.uuidString, threadLabel: ChatSession.implementationLabel)
        try store.saveCodingPlan(plan, implementation: child.summary)
        _ = try store.saveDesignVersion(designFixture(), planID: room.plan.id)

        let meta = SessionMetaStore()
        let cli = CLISessionStore(metaStore: meta, projectsRoot: repo.appending(path: "claude-projects"))
        let directory = await cli.directory(forCwd: repo.path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let prompt = CodingPlan.implementationPrompt(for: version, design: saved)
        let row: [String: Any] = ["type": "user", "uuid": UUID().uuidString, "sessionId": child.id,
                                  "cwd": repo.path, "timestamp": "2026-01-02T12:30:00.000Z",
                                  "message": ["role": "user", "content": prompt]]
        let file = directory.appending(path: child.id + ".jsonl")
        try JSONSerialization.data(withJSONObject: row).write(to: file)
        let persistence = PersistenceService(metaStore: meta, cliStore: cli, baseURL: repo,
                                             threadReader: ThreadStoreReader(container: store.container))
        let reloaded = await persistence.loadFullSession(summary: child.summary, cwd: repo.path)
        XCTAssertEqual(reloaded?.messages.first?.content, "Implement plan v2 with approved design v1.")
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("rxdesign"))
    }

    func testMissingApprovedDesignStopsBeforeOpeningAChat() async throws {
        let room = try savedDesignRoom()
        room.plan.approvedDesignVersionID = UUID()
        window.currentSessionId = room.plan.id.uuidString
        let version = try XCTUnwrap(room.plan.versions.last)
        let stream = await state.implementCodingPlan(room, versionID: version.id, model: planner, in: window)
        XCTAssertNil(stream)
        XCTAssertEqual(room.plan.lastError, "The approved design is missing. Reopen Design Studio to approve a version.")
        XCTAssertEqual(window.currentSessionId, room.plan.id.uuidString)
    }

    func testDesignRecordsAcrossFreshStore() throws {
        let room = try savedDesignRoom()
        let base = repo.appending(path: "Store")
        let first = ThreadStore.make(baseURL: base)
        let s = ChatSession(id: room.plan.id.uuidString, projectId: project.id, title: "Test", messages: [])
        first.upsert(s.summary)
        try first.saveCodingPlan(room.plan)
        let v = try first.saveDesignVersion(designFixture(), planID: room.plan.id)
        try first.saveDesignComment(.init(planID: room.plan.id, versionID: v.id, screenID: "home", nodeID: "favorites", nodeLabel: "", text: "Use blue", source: .tree))
        let second = ThreadStore.make(baseURL: base)
        XCTAssertEqual(try second.designVersions(planID: room.plan.id).map(\.id), [v.id])
        XCTAssertEqual(try second.designComments(planID: room.plan.id).first?.source, .tree)
        XCTAssertEqual(try second.designComments(planID: room.plan.id).first?.text, "Use blue")
    }

    // MARK: - Platform Selection, Legacy Decoding & macOS Flow

    func testPlatformSelectionGateManualEditAndSynchronousRunReservation() async throws {
        let room = try savedDesignRoom(markdown: "Intro.\n\n" + PlanVisualBlock.Kind.designStudio.fenced("Create a design."))
        // Post-debate drafting waits when no platform is saved.
        state.draftDesignIfRequested(room: room, cwd: repo.path)
        XCTAssertTrue(room.awaitingDesignPlatform)
        XCTAssertNil(room.designRunID)
        XCTAssertNil(room.plan.designPlatform)

        // Manual plan edit keeps waiting until platform is chosen.
        let lastVersionID = try XCTUnwrap(room.plan.versions.last?.id)
        try state.reviseCodingPlan(
            room,
            base: lastVersionID,
            text: "Updated.\n\n" + PlanVisualBlock.Kind.designStudio.fenced("Updated design."),
            askHost: false,
            cwd: repo.path
        )
        XCTAssertTrue(room.awaitingDesignPlatform)
        XCTAssertNil(room.designRunID)

        // First confirmation synchronously saves platform, reserves designRunID, opens studio, and blocks a racing second call.
        let mock = try designFixture()
        let speaker = backend(.codex)
        await answer(fenced(DesignOutline(mock).json), using: speaker)
        for s in mock.screens { await answer(fenced(DesignReply.json(s)), using: speaker) }

        var openCount = 0
        let firstAccepted = try state.confirmDesignPlatform(.iOS, mode: .draftWithAgent, room: room, cwd: repo.path) {
            openCount += 1
        }
        let reservedRun = room.designRunID
        let secondAccepted = try state.confirmDesignPlatform(.web, mode: .startFromScratch, room: room, cwd: repo.path) {
            openCount += 1
        }
        XCTAssertTrue(firstAccepted)
        XCTAssertFalse(secondAccepted, "A racing confirmation while a run is reserved must be rejected.")
        XCTAssertEqual(openCount, 1)
        XCTAssertNotNil(reservedRun)
        XCTAssertEqual(room.designRunID, reservedRun)
        XCTAssertEqual(room.plan.designPlatform, .iOS)
        XCTAssertEqual(state.threadStore.codingPlan(for: room.plan.id.uuidString)?.designPlatform, .iOS)

        await room.designTask?.value
        XCTAssertEqual(room.designVersions.count, 1)
        XCTAssertEqual(room.designVersions.first?.platform, .iOS)
    }

    func testLegacyNativeRecordsDecodeWithoutPlatformAndMacOSUsesNativePipeline() throws {
        let legacyRoom = try savedDesignRoom()
        let mock = try designFixture()
        let encoded = try JSONEncoder().encode(mock)
        let version = DesignVersion(
            id: UUID(),
            planID: legacyRoom.plan.id,
            number: 1,
            createdAt: .now,
            platform: .iOS,
            mock: mock,
            data: encoded,
            web: nil
        )
        let legacyRecord = DesignVersionRecord(version)
        legacyRecord.platformRaw = nil
        legacyRecord.webMetadataData = nil
        let decoded = try legacyRecord.version()
        XCTAssertEqual(decoded.platform, .iOS, "Legacy native records without platformRaw default to iOS.")
        XCTAssertEqual(decoded.mock, mock)
        XCTAssertNil(decoded.web)

        let macRoom = try savedDesignRoom()
        var opened = false
        let accepted = try state.confirmDesignPlatform(.macOS, mode: .startFromScratch, room: macRoom, cwd: repo.path) {
            opened = true
        }
        XCTAssertTrue(accepted)
        XCTAssertTrue(opened)
        XCTAssertEqual(macRoom.plan.designPlatform, .macOS)
        XCTAssertEqual(macRoom.resolvedDesignPlatform, .macOS)
        XCTAssertEqual(macRoom.designVersions.count, 1)
        XCTAssertEqual(macRoom.designVersions.first?.platform, .macOS)
        XCTAssertEqual(macRoom.designVersions.first?.mock?.screens.count, 1)
    }

    func testLiveDesignHostDrawsAndReworksThreeScreens() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let name = env["RXCODE_TEST_DESIGN_PROVIDER"], let provider = AgentProvider(rawValue: name) else {
            throw XCTSkip("Set RXCODE_TEST_DESIGN_PROVIDER and RXCODE_TEST_DESIGN_MODEL to exercise an authenticated planning host.")
        }
        executionTimeAllowance = 1200
        let modelID = try XCTUnwrap(env["RXCODE_TEST_DESIGN_MODEL"])
        await state.codex.setPermissionServer(state.permission)
        await state.claude.setPermissionServer(state.permission)
        await state.acp.setPermissionServer(state.permission)
        if provider == .acp {
            let path = try XCTUnwrap(env["RXCODE_TEST_DESIGN_ACP"])
            state.acpClients = [.init(id: "live", displayName: "Live ACP", launch: .binary(path: path, args: ["acp"], env: [:]), models: [])]
        }
        let model = AgentModel(provider: provider, id: modelID, displayName: modelID)
        let room = try savedDesignRoom(model: model, markdown: """
            Make a reading library with exactly three screens. Library has a favorites toggle, a button opening Book, and a button presenting Settings as a sheet.
            Book contains a chapter list. Settings contains a search field and Done. Keep the design small.
            """, designPlatform: .iOS)
        state.generateDesign(room: room, cwd: repo.path)
        await room.designTask?.value
        let first = try XCTUnwrap(room.designVersions.first, room.designError ?? "Generation did not publish")
        let firstMock = try XCTUnwrap(first.mock)
        XCTAssertEqual(firstMock.screens.count, 3)
        let screen = try XCTUnwrap(firstMock.screen(firstMock.startScreenID))
        let comment = DesignComment(planID: room.plan.id, versionID: first.id, screenID: screen.id, nodeID: screen.root.id,
                                    nodeLabel: screen.root.label, text: "Show the title Reading Shelf on this screen. Keep all three screens and their actions.")
        try state.addDesignComment(comment, room: room)
        state.reworkDesign(room: room, commentIDs: [comment.id], cwd: repo.path)
        await room.designTask?.value
        let second = try XCTUnwrap(room.designVersions.last, room.designError ?? "Rework did not publish")
        XCTAssertEqual(second.number, 2, room.designError ?? "")
        XCTAssertTrue(second.json.contains("Reading Shelf"))
        XCTAssertNotNil(second.mock?.screen(containing: comment.nodeID))
        try state.approveDesign(second.id, room: room)
        XCTAssertEqual(room.plan.approvedDesignVersionID, second.id)
    }
}
