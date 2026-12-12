import RxCodeCore
import RxCodeSync
import XCTest

final class MobileVoiceInputUITests: XCTestCase {
    @MainActor
    func testUnpairedAgentTabHidesVoiceCall() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy"]
        app.launch()
        let agent = app.buttons["Agent"].firstMatch
        XCTAssertTrue(agent.waitForExistence(timeout: 20))
        agent.tap()
        let group = app.buttons["flowcy-cloud-group-cloud-group-studio"]
        XCTAssertTrue(group.waitForExistence(timeout: 10))
        group.tap()
        let call = app.navigationBars.buttons["mobile-voice-call"].firstMatch
        XCTAssertTrue(app.textViews["flowcy-agent-composer"].waitForExistence(timeout: 10))
        XCTAssertFalse(call.exists)
    }

    @MainActor
    func testFlowcyVoiceRecordReviewAndEdit() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-voice-input"]
        app.launch()
        XCTAssertTrue(app.buttons["Agent"].firstMatch.waitForExistence(timeout: 20))
        app.buttons["Agent"].firstMatch.tap()
        let group = app.buttons["flowcy-cloud-group-cloud-group-studio"]
        XCTAssertTrue(group.waitForExistence(timeout: 10))
        group.tap()
        let composer = app.textViews["flowcy-agent-composer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        // iMessage layout: Mic and Send share the trailing slot.
        XCTAssertFalse(app.buttons["flowcy-agent-send"].exists)
        app.buttons["voice-input-button"].tap()
        XCTAssertTrue(app.buttons["voice-input-stop"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["voice-input-cancel"].exists)
        XCTAssertFalse(composer.exists)
        XCTAssertTrue(app.otherElements["voice-input-recording-bar"].exists)
        let recording = XCTAttachment(screenshot: app.screenshot())
        recording.name = "iMessage-style voice recording"
        recording.lifetime = .keepAlways
        add(recording)
        app.buttons["voice-input-settings"].tap()
        XCTAssertTrue(app.navigationBars["Recognition Language"].waitForExistence(timeout: 5))
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("en-US")
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'English'")).firstMatch.tap()
        XCTAssertTrue(app.buttons["voice-input-stop"].waitForExistence(timeout: 5))
        app.buttons["voice-input-stop"].tap()
        let transcript = app.buttons["voice-input-transcript"]
        XCTAssertTrue(transcript.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["voice-input-send"].exists)
        XCTAssertTrue(transcript.label.contains("Dictated test message"))
        let review = XCTAttachment(screenshot: app.screenshot())
        review.name = "Voice review with transcript"
        review.lifetime = .keepAlways
        add(review)
        transcript.tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "Dictated test message")
        XCTAssertTrue(app.buttons["flowcy-agent-send"].exists)
    }

    @MainActor
    func testConnectedChatVoiceReviewSends() throws {
        let session = try UITestRunner.launch(.phone, on: self, additionalLaunchArguments: ["-uitest-voice-input", "-uitest-voice-calls"])
        let robot = session.robot
        robot.tap(robot.projectsTab, "Projects tab")
        robot.tap(robot.anyProjectRow, "Project")
        robot.tap(robot.anyThreadRow, "Thread")
        XCTAssertFalse(session.app.buttons["mobile-voice-call"].exists)
        XCTAssertFalse(session.app.buttons["send-button"].exists)
        robot.tap(session.app.buttons["voice-input-button"], "Voice input")
        let stop = session.app.buttons["voice-input-stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        XCTAssertFalse(session.app.textViews["chat-input"].exists)
        XCTAssertTrue(session.app.staticTexts["Recording duration"].waitForExistence(timeout: 5))
        XCTAssertTrue(session.app.buttons["voice-input-settings"].exists)
        stop.tap()
        let voiceSend = session.app.buttons["voice-input-send"]
        XCTAssertTrue(voiceSend.waitForExistence(timeout: 5))
        XCTAssertTrue(session.app.buttons["voice-input-transcript"].exists)
        voiceSend.tap()
        XCTAssertTrue(session.app.buttons["voice-input-button"].waitForExistence(timeout: 5))
        // The composer is a text view now; an empty draft reports an empty value.
        XCTAssertEqual(session.app.textViews["chat-input"].value as? String ?? "", "")
        robot.assertExists(robot.chatScreen, "Chat after voice send")
    }

    @MainActor
    func testSelectedMacAgentHasVoiceCallInToolbarAndDictationInComposer() throws {
        continueAfterFailure = false
        let agent = AgentProfile(name: "Voice Agent")
        let thread = SessionSummary(id: "voice-thread", projectId: agent.id, title: "Conversation",
                                    updatedAt: .now, isPinned: false, isArchived: false, voiceProvider: .codex)
        let reply = ChatMessage(role: .assistant, content: "Ready for dictation.")
        let fixtures = MockFixtures(projects: [], sessions: [thread], branchBriefings: [], briefingPlans: [],
                                    briefingDocuments: [], threadSummaries: [], messagesBySession: [thread.id: [reply]],
                                    voiceCalls: .init(outgoing: true, incoming: false),
                                    agentHub: .init(agents: [.init(profile: agent, modelLabel: "Codex", primarySessionId: thread.id)]))
        let server = MockRelayServer(fixtures: fixtures)
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex, "-uitest-voice-input", "-uitest-call-provider"]
        app.launch()
        let call = app.navigationBars.buttons["mobile-voice-call"].firstMatch
        let agentTab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(agentTab.waitForExistence(timeout: 15))
        XCTAssertFalse(call.exists)
        agentTab.tap()
        let picker = app.buttons["assistant-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        XCTAssertFalse(call.exists)
        picker.tap()
        app.buttons[agent.name].tap()
        XCTAssertTrue(call.waitForExistence(timeout: 10))
        XCTAssertEqual(call.label, "Call \(agent.name)")
        XCTAssertTrue(app.staticTexts[reply.content].firstMatch.waitForExistence(timeout: 10))
        app.buttons["voice-input-button"].tap()
        app.buttons["voice-input-stop"].tap()
        let title = String(call.label.dropFirst("Call ".count))
        call.tap()
        let target = app.staticTexts["mobile-voice-call-target"]
        XCTAssertTrue(target.waitForExistence(timeout: 8))
        XCTAssertEqual(target.label, title)
        XCTAssertFalse(target.waitForNonExistence(timeout: 3), "The Mac ended the call")
        app.buttons["mobile-call-hang-up"].tap()
        XCTAssertTrue(target.waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.buttons["voice-input-transcript"].label.contains("Dictated test message"))
        let controls = server.receivedCallControls
        guard let first = controls.first, case .dial(let invitation) = first else {
            return XCTFail("The paired Mac did not receive a dial request.")
        }
        XCTAssertEqual(invitation.agentProfileID, agent.id)
        XCTAssertEqual(invitation.title, thread.title)
        XCTAssertEqual(invitation.host, server.desktopPublicKeyHex)
        XCTAssertTrue(controls.contains(.action(id: invitation.id, action: .end)))
        XCTAssertTrue(server.receivedUserMessages.isEmpty)
    }

    @MainActor
    func testRejectedAgentCallExplainsWhyItEnded() throws {
        continueAfterFailure = false
        let agent = AgentProfile(name: "Voice Agent")
        let thread = SessionSummary(id: "voice-thread", projectId: agent.id, title: "Conversation",
                                    updatedAt: .now, isPinned: false, isArchived: false, voiceProvider: .codex)
        let fixtures = MockFixtures(projects: [], sessions: [thread], branchBriefings: [], briefingPlans: [],
                                    briefingDocuments: [], threadSummaries: [], messagesBySession: [thread.id: []],
                                    voiceCalls: .init(outgoing: true, incoming: false),
                                    agentHub: .init(agents: [.init(profile: agent, modelLabel: "Codex", primarySessionId: thread.id)]))
        let server = MockRelayServer(fixtures: fixtures)
        server.callRejection = .busy
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex, "-uitest-voice-input", "-uitest-call-provider"]
        app.launch()
        let agentTab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(agentTab.waitForExistence(timeout: 15))
        agentTab.tap()
        let picker = app.buttons["assistant-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        picker.tap()
        app.buttons[agent.name].tap()
        let call = app.navigationBars.buttons["mobile-voice-call"].firstMatch
        XCTAssertTrue(call.waitForExistence(timeout: 10))
        call.tap()
        let alert = app.alerts["Voice Call"]
        XCTAssertTrue(alert.waitForExistence(timeout: 8))
        XCTAssertTrue(alert.staticTexts["Another call is already in progress on your Mac."].exists)
        alert.buttons["OK"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["mobile-voice-call-target"].exists)
        XCTAssertEqual(call.label, "Call \(agent.name)")
    }
}
