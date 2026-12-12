import RxCodeCore
import RxCodeSync
import UIKit
import XCTest

extension MobileAgentConversationUITests {
    @MainActor
    func testLongPressShowsCompleteTapbackAndSeparateReactionPicker() throws {
        continueAfterFailure = false
        let agent = AgentProfile(name: "Tapback Agent")
        let thread = UUID().uuidString
        let text = "The call option is available. Let me know when you are ready."
        let session = SessionSummary(id: thread, projectId: agent.id, title: agent.name, updatedAt: .now,
                                     isPinned: false, isArchived: false, isStreaming: false)
        let hub = AgentHubSnapshot(agents: [.init(profile: agent, modelLabel: "Codex", primarySessionId: thread)])
        var own = ChatMessage(role: .user, content: "Ready")
        own.attachmentPaths = [.init(name: "photo.png", path: "/tmp/photo.png", type: "image")]
        let messages = [own, ChatMessage(role: .assistant, content: "[Tapback] Loved “Ready”"),
                        ChatMessage(role: .assistant, content: text),
                        ChatMessage(role: .user, content: "[Tapback] Loved “\(text)”")]
        let server = MockRelayServer(fixtures: .init(projects: [], sessions: [session], branchBriefings: [],
                                                     briefingPlans: [], briefingDocuments: [], threadSummaries: [],
                                                     messagesBySession: [thread: messages], agentHub: hub))
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex, "-flowcy.assistant.selection", agent.id.uuidString]
        app.launchArguments += ["-uitest-cached-photo", own.id.uuidString]
        let size = CGSize(width: 100, height: 72)
        let png = UIGraphicsImageRenderer(size: size).pngData { renderer in
            UIColor.systemBlue.setFill()
            renderer.fill(CGRect(origin: .zero, size: size))
        }
        app.launchEnvironment["UITEST_PHOTO_PNG"] = png.base64EncodedString()
        app.launch()
        let tab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        let bubble = app.descendants(matching: .any)["agent-bubble-incoming"].firstMatch
        XCTAssertTrue(bubble.waitForExistence(timeout: 10))
        let love = app.buttons["Love"]
        bubble.tap()
        XCTAssertFalse(love.exists)
        bubble.press(forDuration: 0.8)
        XCTAssertTrue(love.waitForExistence(timeout: 5))
        XCTAssertTrue(love.isSelected)
        XCTAssertLessThan(love.frame.maxY, app.buttons["Reply"].frame.minY)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Tapback picker and focused message"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["Like"].tap()
        let delivered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            server.receivedUserMessages.contains { $0.sessionID == thread && $0.text == "[Tapback] Liked “\(text)”" }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [delivered], timeout: 5), .completed)
        XCTAssertFalse(love.exists)
        let picker = app.buttons["assistant-picker"]
        XCTAssertLessThan(picker.frame.midX, app.frame.midX)
        let outgoing = app.descendants(matching: .any)["agent-bubble-outgoing"].firstMatch
        XCTAssertTrue(outgoing.waitForExistence(timeout: 5))
        XCTAssertEqual(outgoing.value as? String, "Agent: Love")
        outgoing.tap()
        XCTAssertFalse(love.exists)
        outgoing.press(forDuration: 0.8)
        XCTAssertTrue(love.waitForExistence(timeout: 5))
        XCTAssertFalse(love.isSelected)
        love.tap()
        let ownDelivered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            server.receivedUserMessages.contains {
                $0.sessionID == thread && $0.text == "[Own message tapback \(own.id.uuidString)] Loved “Ready”"
            }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ownDelivered], timeout: 5), .completed)
        let photo = app.descendants(matching: .any)["agent-bubble-image"].firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 5))
        photo.tap()
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        XCTAssertFalse(love.exists)
        let fullPhoto = app.images["photo.png"]
        XCTAssertTrue(fullPhoto.exists)
        XCTAssertTrue(app.staticTexts["photo.png"].exists)
        let fit = min(app.frame.width / size.width, app.frame.height / size.height)
        let initialHeight = fullPhoto.frame.height
        XCTAssertEqual(fullPhoto.frame.width, size.width * fit, accuracy: 2)
        XCTAssertEqual(initialHeight, size.height * fit, accuracy: 2)
        let center = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.doubleTap()
        XCTAssertGreaterThan(fullPhoto.frame.height, initialHeight * 1.5)
        center.doubleTap()
        XCTAssertEqual(fullPhoto.frame.height, initialHeight, accuracy: 2)
        app.pinch(withScale: 2, velocity: 1)
        let enlargedHeight = fullPhoto.frame.height
        XCTAssertGreaterThan(enlargedHeight, initialHeight)
        app.pinch(withScale: 0.5, velocity: -1)
        XCTAssertLessThan(fullPhoto.frame.height, enlargedHeight)
        done.tap()
        photo.press(forDuration: 0.8)
        XCTAssertTrue(love.waitForExistence(timeout: 5))
        love.tap()
        let photoDelivered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            server.receivedUserMessages.contains {
                $0.sessionID == thread && $0.text == "[Own message tapback \(own.id.uuidString)] Loved “Photo 1 in message \(own.id.uuidString)”"
            }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [photoDelivered], timeout: 5), .completed)
    }

    @MainActor
    func testMessageStaysInTheConversationUntilTheMacConfirmsIt() throws {
        continueAfterFailure = false
        let agent = AgentProfile(name: "Outbox Agent")
        let thread = UUID().uuidString
        let reply = ChatMessage(role: .assistant, content: "What should I check?")
        let session = SessionSummary(id: thread, projectId: agent.id, title: agent.name, updatedAt: .now,
                                     isPinned: false, isArchived: false, isStreaming: false)
        let hub = AgentHubSnapshot(agents: [.init(profile: agent, modelLabel: "Codex", primarySessionId: thread)],
                                   recognizesRepeatedMessages: true)
        let server = MockRelayServer(fixtures: .init(projects: [], sessions: [session], branchBriefings: [],
                                                     briefingPlans: [], briefingDocuments: [], threadSummaries: [],
                                                     messagesBySession: [thread: [reply]], agentHub: hub))
        server.setConfirmsAgentMessages(false)
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex, "-flowcy.assistant.selection", agent.id.uuidString]
        app.launch()
        let tab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(app.staticTexts[reply.content].firstMatch.waitForExistence(timeout: 10))

        let input = app.textViews["chat-input"]
        input.tap()
        input.typeText("Check Friday")
        app.buttons["send-button"].tap()
        let bubble = app.staticTexts["Check Friday"].firstMatch
        let progress = app.descendants(matching: .any)["agent-pending-message-progress"].firstMatch
        XCTAssertTrue(bubble.waitForExistence(timeout: 5))
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Sending…"].exists)
        XCTAssertFalse(app.staticTexts["Delivered"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Message being sent"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        // Longer than one attempt: it is still sending, not failed or gone.
        XCTAssertFalse(app.staticTexts["Delivered"].waitForExistence(timeout: 12))
        XCTAssertTrue(bubble.exists)
        XCTAssertTrue(progress.exists)

        server.setConfirmsAgentMessages(true)
        XCTAssertTrue(app.staticTexts["Delivered"].waitForExistence(timeout: 20))
        XCTAssertTrue(progress.waitForNonExistence(timeout: 5))
        XCTAssertTrue(bubble.exists)
        XCTAssertEqual(server.receivedUserMessages.map(\.text), ["Check Friday"])
    }

    @MainActor
    func testWorkingAgentReceivesFollowupAndHistorySurvivesRelaunch() throws {
        continueAfterFailure = false
        let agent = AgentProfile(name: "History Agent")
        let thread = UUID().uuidString
        var question = ChatMessage(role: .user, content: "Check the calendar")
        question.agentHasRead = false
        var reply = ChatMessage(role: .assistant, blocks: [
            .text("I am checking the dates."),
            .toolCall(ToolCall(id: "lookup", name: "InternalCalendarLookup", input: [:]))
        ], isStreaming: true)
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
        XCTAssertEqual(app.buttons["agent-actions-menu"].value as? String, agent.name)
        XCTAssertFalse(app.staticTexts["Working…"].exists)
        let typing = app.descendants(matching: .any)["agent-typing-indicator"].firstMatch
        XCTAssertFalse(app.buttons["stop-button"].exists)
        XCTAssertFalse(app.staticTexts["InternalCalendarLookup"].exists)
        XCTAssertFalse(app.staticTexts["Legacy queued message"].exists)

        XCTAssertTrue(app.staticTexts["Delivered"].waitForExistence(timeout: 5))
        XCTAssertFalse(typing.exists)
        let bubble = app.descendants(matching: .any)["agent-bubble-outgoing"].firstMatch
        let deliveredSize = bubble.frame.size
        let readAt = Date()
        question.markAgentRead(at: readAt)
        server.sendMessageUpdate(question, in: thread)
        XCTAssertTrue(app.staticTexts["Read \(readAt.formatted(date: .omitted, time: .shortened))"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Delivered"].exists)
        XCTAssertFalse(typing.exists)
        XCTAssertEqual(bubble.frame.size, deliveredSize)

        reply.appendToolCall(ToolCall(id: "send-text", name: AgentMessagingTool.Kind.text.rawValue))
        server.sendMessageUpdate(reply, in: thread)
        XCTAssertTrue(typing.waitForExistence(timeout: 5))

        let input = app.textViews["chat-input"]
        input.tap()
        input.typeText("And check Friday")
        let typingVisible = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND hittable == true"), object: typing
        )
        XCTAssertEqual(XCTWaiter.wait(for: [typingVisible], timeout: 5), .completed)
        app.buttons["send-button"].tap()
        let delivered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            server.receivedUserMessages.contains { $0.sessionID == thread && $0.text == "And check Friday" }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [delivered], timeout: 5), .completed)

        let sent = try XCTUnwrap(server.receivedUserMessages.last)
        var followup = ChatMessage(id: sent.clientMessageID, role: .user, content: sent.text)
        followup.agentHasRead = false
        server.sendMessageUpdate(followup, in: thread, kind: .messageAppended)
        XCTAssertTrue(app.staticTexts["Delivered"].waitForExistence(timeout: 5))
        followup.markAgentRead(at: readAt)
        server.sendMessageUpdate(followup, in: thread)
        XCTAssertTrue(app.staticTexts["Delivered"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts.matching(identifier: "Read \(readAt.formatted(date: .omitted, time: .shortened))").count, 1)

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
