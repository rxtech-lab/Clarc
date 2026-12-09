import AppKit
import RxCodeChatKit
import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCode

extension CodingPlanTests {
    private var board: String {
        PlanVisualBlock.Kind.storyboard.fenced("1. Browse\n2. Select\n3. Pay\n4. Receipt")
    }

    /// Saves a picture per call, so a test can tell redrawn scenes apart.
    private func picture(_ symbol: String = "cart") throws -> URL {
        let url = repo.appending(path: UUID().uuidString + ".tiff")
        let image = try XCTUnwrap(NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.tiffRepresentation)
        try image.write(to: url)
        return url
    }

    private func storyboardRoom() throws -> (room: CodingPlanRoom, version: CodingPlan.Version, scenes: [PlanStoryboardScene]) {
        let room = try savedDesignRoom(markdown: "Check out.\n\n\(board)\n\nThen ship.")
        let version = try XCTUnwrap(room.plan.versions.last)
        let scenes = try ["Browse", "Select", "Pay", "Receipt"].map { PlanStoryboardScene(prompt: $0, image: try picture()) }
        try state.saveStoryboard(scenes, versionID: version.id, room: room, rendered: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: CodingPlanImages.directory(for: room.plan.id)) }
        return (room, try XCTUnwrap(room.plan.versions.last), scenes)
    }

    func testAgentChoosesVisualsWithPlanBlocks() throws {
        var plan = CodingPlan(id: UUID(), goal: "Checkout", source: "", configuration: .init(planner: planner, reviewers: []))
        XCTAssertTrue(plan.prompt(for: .draft).contains("~~~storyboard") && plan.prompt(for: .draft).contains("~~~design-studio"))
        plan.finish(.draft, text: "Check out.")
        XCTAssertNil(plan.versions.last?.pendingStoryboardPrompts)
        plan.finish(.reconcile, text: "Check out.\n\n\(board)")
        XCTAssertEqual(plan.versions.last?.pendingStoryboardPrompts, ["Browse", "Select", "Pay", "Receipt"])
        // The user can clear the scenes. The unchanged block must not bring them back.
        plan.versions[1].pendingStoryboardPrompts = nil
        plan.finish(.revise("Shorter"), text: "Buy.\n\n\(board)")
        XCTAssertNil(plan.versions.last?.pendingStoryboardPrompts)
        plan.edit(markdown: "Buy.\n\n" + PlanVisualBlock.Kind.storyboard.fenced("Focus on the receipt"))
        XCTAssertEqual(plan.versions.last?.pendingStoryboardPrompts, [])
    }

    func testSuggestedVisualKeepsItsOwnFence() throws {
        for fence in ["~~~", "```"] {
            let block = "\(fence)storyboard\n1. Browse\n2. Select\n3. Pay\n4. Receipt\n\(fence)"
            let review = CodingPlanReview("> Show it.\n```suggestion\nCheck out.\n---\nCheck out.\n\n\(block)\n```\nDone.")
            let result = review.applying(to: "Check out.\n\nShip.")
            XCTAssertEqual(result.markdown, "Check out.\n\n\(block)\n\nShip.")
            XCTAssertEqual(PlanVisualBlock.find(in: result.markdown).first?.scenes.count, 4)
            XCTAssertTrue(review.commentary.hasSuffix("Done."))
        }
    }

    func testPassagesKeepEditPositionsAroundVisuals() throws {
        let markdown = "First passage.\n\n\(board)\n\nSecond passage."
        let source = markdown as NSString
        func edit(_ text: String) -> CodingPlanReview.Edit { .init(original: "old", replacement: text, offset: source.range(of: text).location) }
        let edits = [edit("First"), edit("2. Select"), edit("Second")]
        let passages = PlanDocumentSegment.split(markdown).compactMap { segment -> PlanPassage? in
            guard case .text(let range) = segment else { return nil }
            return PlanPassage(range: range, markdown: markdown, edits: edits)
        }
        XCTAssertEqual(passages.map(\.editIndices), [[0], [2]])
        let last = try XCTUnwrap(passages.last)
        XCTAssertEqual((last.markdown as NSString).substring(with: try XCTUnwrap(last.edits[0].range)), "Second")
    }

    func testHandoffAndExportReplaceBlocksWithFinishedVisuals() throws {
        let (_, version, scenes) = try storyboardRoom()
        let prompt = CodingPlan.implementationPrompt(for: version)
        XCTAssertFalse(prompt.contains("~~~"))
        XCTAssertTrue(prompt.contains("Then ship.") && prompt.contains("4. [image] Receipt"))
        XCTAssertFalse(version.portableMarkdown.contains("~~~"))
        XCTAssertTrue(scenes.allSatisfy { version.portableMarkdown.contains("(\($0.image.absoluteString))") })
    }

    func testSceneCommentsAndChatRedrawOnlyTheAffectedScenes() async throws {
        let (room, version, scenes) = try storyboardRoom()
        let speaker = backend(.codex)
        await answer(#"{"reply":"Moved payment to a phone.","scenes":[{"scene":3,"prompt":"Pay with a phone"}]}"#, using: speaker)
        room.storyboardRefinements = [.init(id: scenes[2].id, medium: .image, note: "Show a phone"),
                                      .init(id: scenes[3].id, medium: .video)]
        var drawn: [String] = []
        let result = try picture("iphone")
        state.refineStoryboard(room: room, versionID: version.id, message: "Keep it bright", cwd: repo.path) { medium, prompt in
            drawn.append("\(medium.rawValue) \(prompt)")
            return result
        }
        await room.storyboardTask?.value
        XCTAssertNil(room.storyboardError)
        XCTAssertEqual(drawn, ["image Pay with a phone", "video Receipt"])
        let saved = try XCTUnwrap(state.threadStore.codingPlan(for: room.plan.id.uuidString))
        let updated = try XCTUnwrap(saved.versions.last?.storyboard)
        XCTAssertEqual(updated.map(\.id), scenes.map(\.id))
        XCTAssertEqual(updated.map(\.prompt), ["Browse", "Select", "Pay with a phone", "Receipt"])
        XCTAssertEqual(Array(updated.prefix(2)), Array(scenes.prefix(2)))
        XCTAssertNotEqual(updated[2].image, scenes[2].image)
        XCTAssertEqual(updated[3].medium, .video)
        XCTAssertTrue(room.storyboardRefinements.isEmpty)
        XCTAssertEqual(saved.storyboardChat?.map(\.text), ["Keep it bright", "Moved payment to a phone."])
        XCTAssertEqual(saved.storyboardChat?.first?.items.map(\.title), ["Scene 3", "Scene 4"])
        let sent = await speaker.receivedRequests
        XCTAssertTrue(sent.last?.prompt.contains("Scene 3: Show a phone") == true)
    }

    func testFailedRefinementKeepsTheScenesAndQueuedComments() async throws {
        let (room, version, scenes) = try storyboardRoom()
        await answer("I changed it", using: backend(.codex))
        room.storyboardRefinements = [.init(id: scenes[0].id, medium: .image, note: "Darker")]
        state.refineStoryboard(room: room, versionID: version.id, message: "", cwd: repo.path) { _, _ in
            XCTFail("Nothing should be drawn"); throw CancellationError()
        }
        await room.storyboardTask?.value
        XCTAssertNotNil(room.storyboardError)
        XCTAssertNil(room.storyboardProgress)
        XCTAssertEqual(room.storyboardRefinements.count, 1)
        XCTAssertEqual(room.plan.versions.last?.storyboard, scenes)
    }

    func testStoryboardStartsFromScratchThroughTheChat() async throws {
        let (room, version, _) = try storyboardRoom()
        try state.startStoryboardFromScratch(room: room, versionID: version.id)
        XCTAssertNil(room.plan.versions.last?.storyboard)
        XCTAssertNil(room.plan.versions.last?.pendingStoryboardPrompts)
        await answer("""
            ```json
            {"reply":"Drew a picnic.","scenes":[{"scene":2,"prompt":"Walk"},{"scene":1,"prompt":"Pack"},{"scene":3,"prompt":"Eat"},{"scene":4,"prompt":"Nap"}]}
            ```
            """, using: backend(.codex))
        let sheet = try picture("leaf")
        state.refineStoryboard(room: room, versionID: version.id, message: "Tell a picnic story", cwd: repo.path) { _, prompt in
            XCTAssertTrue(prompt.contains("Top left: Pack"))
            return sheet
        }
        await room.storyboardTask?.value
        XCTAssertNil(room.storyboardError)
        XCTAssertEqual(room.plan.versions.last?.storyboard?.map(\.prompt), ["Pack", "Walk", "Eat", "Nap"])
        XCTAssertNil(room.plan.versions.last?.pendingStoryboardPrompts)
        XCTAssertEqual(room.plan.storyboardChat?.last?.text, "Drew a picnic.")
    }

    func testAgentDraftsTheMockUIWhenTheDebateFinishes() async throws {
        let room = try savedDesignRoom(), mock = try designFixture()
        let speaker = backend(.codex)
        let text = "Show a library.\n\n" + PlanVisualBlock.Kind.designStudio.fenced("Draw the library, a book and settings.")
        await answer(text, using: speaker)
        let base = try XCTUnwrap(room.plan.versions.last?.id)
        try state.reviseCodingPlan(room, base: base, text: "Add a mock UI", askHost: true, cwd: repo.path)
        await room.task?.value
        // Without a saved platform choice, post-debate drafting waits for one-time platform selection.
        XCTAssertTrue(room.awaitingDesignPlatform)
        XCTAssertFalse(room.isDraftingDesign)
        XCTAssertNil(room.designRunID)
        XCTAssertTrue(room.canContinuePlan)

        // Confirming the platform starts drafting immediately and publishes v1.
        await answer(fenced(DesignOutline(mock).json), using: speaker)
        for screen in mock.screens { await answer(fenced(DesignReply.json(screen)), using: speaker) }
        var openedStudio = false
        let started = try state.confirmDesignPlatform(.iOS, mode: .draftWithAgent, room: room, cwd: repo.path) {
            openedStudio = true
        }
        XCTAssertTrue(started)
        XCTAssertTrue(openedStudio)
        XCTAssertFalse(room.awaitingDesignPlatform)
        XCTAssertNotNil(room.designRunID)
        await room.designTask?.value
        XCTAssertEqual(room.designVersions.compactMap(\.mock), [mock], room.designError ?? "")
        XCTAssertFalse(room.isDraftingDesign)
        XCTAssertNil(room.plan.designChat)
        state.draftDesignIfRequested(room: room, cwd: repo.path)
        XCTAssertNil(room.designRunID, "An existing mock UI is refined, never redrafted.")
    }

    func testMessageReplacesAnUnfinishedDesignDraft() async throws {
        let room = try savedDesignRoom(markdown: PlanVisualBlock.Kind.designStudio.fenced("Draw it."), designPlatform: .iOS)
        let speaker = backend(.codex)
        await speaker.enqueueScript([], forCwd: repo.path)
        state.draftDesignIfRequested(room: room, cwd: repo.path)
        XCTAssertTrue(room.isDraftingDesign)
        await answer("It uses local storage.", using: speaker)
        try state.sendCodingPlanMessage("Where is it stored?", to: room, cwd: repo.path)
        XCTAssertNotNil(room.runID)
        XCTAssertFalse(room.isDraftingDesign)
        room.skipsDesignDraft = true
        room.stop()
    }

    func testMockUIRefinesFromChatAndStartsFromScratch() async throws {
        let room = try savedDesignRoom(), mock = try designFixture()
        state.loadDesigns(room)
        room.didPublishDesign(try state.threadStore.saveDesignVersion(mock, planID: room.plan.id))
        let speaker = backend(.codex)
        var outline = DesignOutline(mock)
        outline.redrawScreenIDs = ["home"]
        outline.reply = "Renamed the favorites switch."
        var home = mock.screens[0]
        home.root.children[0].props["label"] = "Favorite books"
        await answer(fenced(outline.json), using: speaker)
        await answer(fenced(DesignReply.json(home)), using: speaker)
        state.reworkDesign(room: room, commentIDs: [], message: "Rename favorites", cwd: repo.path)
        await room.designTask?.value
        XCTAssertEqual(room.designVersions.last?.mock?.screens, [home] + mock.screens.dropFirst(), room.designError ?? "")
        XCTAssertEqual(room.plan.designChat?.map(\.text), ["Rename favorites", "Renamed the favorites switch.\n\nPublished v2."])
        let sent = await speaker.receivedRequests
        XCTAssertTrue(sent.first?.prompt.contains("Request: Rename favorites") == true)

        try state.startDesignFromScratch(room: room)
        XCTAssertEqual(room.designVersions.map(\.number), [1, 2, 3])
        XCTAssertEqual(room.designVersions.last?.mock?.screens.count, 1)
        XCTAssertNil(room.plan.designChat)
        let comment = DesignComment(planID: room.plan.id, versionID: room.designVersions[2].id, screenID: "screen-1",
                                    nodeID: "screen-1-root", nodeLabel: "", text: "Add a title")
        try state.addDesignComment(comment, room: room)
        try state.deleteDesignComment(comment.id, room: room)
        XCTAssertTrue(room.designComments.isEmpty)
    }
}
