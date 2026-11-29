import RxCodeCore
import RxCodeSync
import XCTest

final class MobileAgentConversationUITests: XCTestCase {
    @MainActor
    func testWorkingAgentReceivesFollowupAndHistorySurvivesRelaunch() throws {
        continueAfterFailure = false
        let agent = AgentProfile(name: "History Agent")
        let thread = UUID().uuidString
        let question = ChatMessage(role: .user, content: "Check the calendar")
        let reply = ChatMessage(role: .assistant, blocks: [
            .text("I am checking the dates."),
            .toolCall(ToolCall(id: "lookup", name: "InternalCalendarLookup", input: [:]))
        ])
        let session = SessionSummary(id: thread, projectId: agent.id, title: agent.name, updatedAt: .now,
                                     isPinned: false, isArchived: false, isStreaming: true,
                                     queuedMessages: [.init(id: UUID(), text: "Legacy queued message")])
        let hub = AgentHubSnapshot(agents: [.init(profile: agent, modelLabel: "Codex", primarySessionId: thread, isStreaming: true)])
        let server = MockRelayServer(fixtures: .init(projects: [], sessions: [session], branchBriefings: [],
                                                     briefingPlans: [], briefingDocuments: [], threadSummaries: [],
                                                     messagesBySession: [thread: [question, reply]], agentHub: hub))
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex, "-flowcy.assistant.selection", agent.id.uuidString]
        app.launch()
        let tab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(app.staticTexts[question.content].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue((app.buttons["assistant-picker"].value as? String)?.contains("Working") == true)
        XCTAssertFalse(app.buttons["stop-button"].exists)
        XCTAssertFalse(app.staticTexts["InternalCalendarLookup"].exists)
        XCTAssertFalse(app.staticTexts["Legacy queued message"].exists)

        let input = app.textFields["chat-input"]
        input.tap()
        input.typeText("And check Friday")
        app.buttons["send-button"].tap()
        let delivered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            server.receivedUserMessages.contains { $0.sessionID == thread && $0.text == "And check Friday" }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [delivered], timeout: 5), .completed)

        // On the next launch the Mac has no transcript to return. The agent
        // and the conversation must remain available from local storage.
        app.terminate()
        server.setMessages([], for: thread)
        app.launch()
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(app.staticTexts[question.content].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Retry"].exists)
    }
}
