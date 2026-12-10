import RxCodeCore
import RxCodeSync
import UIKit
import XCTest

final class MobileAgentComposerUITests: XCTestCase {
    @MainActor
    func testPhotosAndMultilineCaptionStayAboveSoftwareKeyboard() throws {
        continueAfterFailure = false
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let agent = AgentProfile(name: "Bello")
        let thread = UUID().uuidString
        let reply = ChatMessage(role: .assistant, content: "Send me the two options and I’ll compare them.")
        let session = SessionSummary(id: thread, projectId: agent.id, title: agent.name, updatedAt: .now,
                                     isPinned: false, isArchived: false, isStreaming: false)
        let hub = AgentHubSnapshot(agents: [.init(profile: agent, modelLabel: "Codex", primarySessionId: thread)])
        let server = MockRelayServer(fixtures: .init(projects: [], sessions: [session], branchBriefings: [],
                                                     briefingPlans: [], briefingDocuments: [], threadSummaries: [],
                                                     messagesBySession: [thread: [reply]], agentHub: hub))
        try server.start()
        defer { server.stop() }

        let app = XCUIApplication()
        app.launchArguments = [
            "-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
            "-uitest-desktop-pubkey", server.desktopPublicKeyHex, "-flowcy.assistant.selection", agent.id.uuidString,
            "-flowcy.appearance", "light", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ]
        app.launch()
        XCUIDevice.shared.orientation = isPad ? .landscapeLeft : .portrait
        defer {
            XCUIDevice.shared.orientation = .portrait
            app.terminate()
        }

        let agentTab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(agentTab.waitForExistence(timeout: 15))
        agentTab.tap()
        XCTAssertTrue(app.staticTexts[reply.content].firstMatch.waitForExistence(timeout: 10))
        if isPad { XCTAssertGreaterThan(app.frame.width, app.frame.height) }

        let attach = app.buttons["agent-composer-attachment"]
        let input = app.textViews["chat-input"]
        let send = app.buttons["send-button"]
        let panel = app.descendants(matching: .any)["mobile-chat-composer-panel"].firstMatch
        let keyboard = app.keyboards.firstMatch
        let previews = app.images.matching(identifier: "agent-attachment-preview")
        let removeButtons = app.buttons.matching(identifier: "remove-attachment-preview")

        XCTAssertTrue(attach.waitForExistence(timeout: 10))
        attach.tap()
        let choosePhotos = app.buttons["Choose Photos"]
        XCTAssertTrue(choosePhotos.waitForExistence(timeout: 5))
        choosePhotos.tap()
        let photos = app.images.matching(NSPredicate(format: "label BEGINSWITH[c] 'Photo,' OR label BEGINSWITH[c] 'Screenshot,'"))
        XCTAssertTrue(photos.element(boundBy: 1).waitForExistence(timeout: 35), "The simulator needs two photos in its library.")
        photos.element(boundBy: 0).tap()
        photos.element(boundBy: 1).tap()
        let addPhotos = app.navigationBars["Photos"].buttons
            .matching(NSPredicate(format: "label BEGINSWITH[c] 'Add' OR label == 'Done'")).firstMatch
        XCTAssertTrue(addPhotos.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        addPhotos.tap()
        XCTAssertTrue(previews.element(boundBy: 1).waitForExistence(timeout: 35))

        input.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        // A fresh simulator can show the QuickPath tutorial over the keyboard.
        let continueButton = app.buttons["Continue"].firstMatch
        if continueButton.exists && continueButton.isHittable { continueButton.tap() }
        let initialEditorHeight = input.frame.height
        let caption = "Compare these two palettes.\nWhich one feels warmer?\nSuggest a matching accent."
        input.typeText(caption)
        XCTAssertEqual(input.value as? String, caption)
        XCTAssertGreaterThan(input.frame.height, initialEditorHeight)
        assertComposerFits(panel: panel, input: input, send: send, keyboard: keyboard, app: app)
        XCTAssertEqual(previews.count, 2)
        XCTAssertEqual(removeButtons.count, 2)
        for index in 0..<2 {
            let photo = previews.element(boundBy: index)
            let remove = removeButtons.element(boundBy: index)
            XCTAssertTrue(remove.isHittable)
            XCTAssertTrue(panel.frame.insetBy(dx: -2, dy: -2).contains(photo.frame))
            XCTAssertTrue(panel.frame.insetBy(dx: -2, dy: -2).contains(remove.frame))
            XCTAssertLessThanOrEqual(photo.frame.maxY, input.frame.minY)
        }

        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = isPad ? "rxcode-composer-wide" : "rxcode-composer-iphone"
        capture.lifetime = .keepAlways
        add(capture)

        let longerCaption = "\nKeep the blue.\nTry a lighter green.\nUse a pale gray.\nKeep text legible.\nShare the final option."
        input.typeText(longerCaption)
        XCTAssertEqual(input.value as? String, caption + longerCaption)
        assertComposerFits(panel: panel, input: input, send: send, keyboard: keyboard, app: app)
        XCTAssertLessThan(input.frame.height, initialEditorHeight * 7, "Long drafts should scroll within the editor.")

        removeButtons.firstMatch.tap()
        XCTAssertEqual(previews.count, 1)
        XCTAssertEqual(input.value as? String, caption + longerCaption)
        assertComposerFits(panel: panel, input: input, send: send, keyboard: keyboard, app: app)
        removeButtons.firstMatch.tap()
        XCTAssertTrue(previews.firstMatch.waitForNonExistence(timeout: 5))
        send.tap()
        let delivered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            server.receivedUserMessages.contains { $0.sessionID == thread && $0.text == caption + longerCaption }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [delivered], timeout: 5), .completed)
    }

    @MainActor
    private func assertComposerFits(panel: XCUIElement, input: XCUIElement, send: XCUIElement,
                                    keyboard: XCUIElement, app: XCUIApplication,
                                    file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(panel.exists, file: file, line: line)
        XCTAssertTrue(send.isHittable && send.isEnabled, file: file, line: line)
        XCTAssertTrue(keyboard.exists, file: file, line: line)
        XCTAssertGreaterThan(keyboard.frame.height, 100, file: file, line: line)
        XCTAssertGreaterThan(app.frame.intersection(keyboard.frame).height, 100, file: file, line: line)
        let frame = panel.frame
        XCTAssertTrue(app.frame.insetBy(dx: -2, dy: -2).contains(frame), file: file, line: line)
        XCTAssertLessThanOrEqual(frame.maxY, keyboard.frame.minY + 2, file: file, line: line)
        XCTAssertTrue(frame.insetBy(dx: -2, dy: -2).contains(input.frame), file: file, line: line)
        XCTAssertTrue(frame.insetBy(dx: -2, dy: -2).contains(send.frame), file: file, line: line)
    }
}
