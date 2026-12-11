import RxCodeCore
import RxCodeSync
import UIKit
import XCTest

final class MobileAgentComposerUITests: XCTestCase {
    @MainActor
    func testProjectSuggestionsStayAboveComposerAndKeyboard() throws {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        try assertProjectSuggestions(orientation: isPad ? .landscapeLeft : .portrait)
    }

    @MainActor
    func testProjectSuggestionsStayAboveComposerInCompactLandscape() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        try assertProjectSuggestions(orientation: .landscapeLeft)
    }

    @MainActor
    func testNativePhotoAndTextPasteUseTheAgentComposer() throws {
        continueAfterFailure = false
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        try withAgentConversation(orientation: isPad ? .landscapeLeft : .portrait) { app, server, thread in
            let input = app.textViews["chat-input"]
            let panel = app.descendants(matching: .any)["mobile-chat-composer-panel"].firstMatch
            let keyboard = app.keyboards.firstMatch
            let preview = app.images["agent-attachment-preview"].firstMatch
            let remove = app.buttons["remove-attachment-preview"].firstMatch
            let send = app.buttons["send-button"]
            let clipboard = UIPasteboard.general
            defer { clipboard.items = [] }
            let photo = clipboardPhoto()
            clipboard.image = photo

            focusComposer(input, app: app)
            tapPaste(in: input, app: app)
            XCTAssertTrue(preview.waitForExistence(timeout: 10))
            XCTAssertTrue(remove.isHittable)
            assertComposerFits(panel: panel, input: input, send: send, keyboard: keyboard, app: app)
            XCTAssertLessThanOrEqual(preview.frame.maxY, input.frame.minY)

            let caption = "Describe the teal and yellow."
            clipboard.string = caption
            tapPaste(in: input, app: app)
            XCTAssertEqual(input.value as? String, caption)
            XCTAssertTrue(preview.exists)
            capture("rxcode-composer-\(isPad ? "ipad" : "iphone")-photo")

            remove.tap()
            XCTAssertTrue(preview.waitForNonExistence(timeout: 5))
            XCTAssertEqual(input.value as? String, caption)
            send.tap()
            let delivered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                server.receivedUserMessages.contains { $0.sessionID == thread && $0.text == caption }
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [delivered], timeout: 5), .completed)

            clipboard.image = photo
            if !keyboard.exists { focusComposer(input, app: app) }
            tapPaste(in: input, app: app)
            XCTAssertTrue(preview.waitForExistence(timeout: 10))
            send.tap()
            XCTAssertTrue(preview.waitForNonExistence(timeout: 5))
            let outgoing = app.descendants(matching: .any)["agent-pending-attachment"].firstMatch
            XCTAssertTrue(outgoing.waitForExistence(timeout: 5))
        }
    }

    @MainActor
    func testFirstAgentMessageSupportsProjectSuggestionsAndPhotoPaste() throws {
        continueAfterFailure = false
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        try withAgentConversation(orientation: isPad ? .landscapeLeft : .portrait, hasThread: false) { app, _, _ in
            let input = app.textViews["agent-first-message-composer"]
            let keyboard = app.keyboards.firstMatch
            let suggestion = app.buttons["project-mention-row-quick-search-project"]
            focusComposer(input, app: app)
            input.typeText("@cloud Work")
            XCTAssertTrue(suggestion.waitForExistence(timeout: 8))
            XCTAssertTrue(suggestion.isHittable)
            XCTAssertLessThanOrEqual(suggestion.frame.maxY, input.frame.minY)
            XCTAssertLessThanOrEqual(input.frame.maxY, keyboard.frame.minY)
            suggestion.tap()
            XCTAssertTrue(suggestion.waitForNonExistence(timeout: 3))
            let mention = "@Cloud Workspace "
            XCTAssertEqual(input.value as? String, mention)

            let clipboard = UIPasteboard.general
            defer { clipboard.items = [] }
            clipboard.image = clipboardPhoto()
            tapPaste(in: input, app: app)
            let preview = app.images["agent-attachment-preview"].firstMatch
            XCTAssertTrue(preview.waitForExistence(timeout: 10))
            XCTAssertEqual(input.value as? String, mention)
            app.buttons["remove-attachment-preview"].firstMatch.tap()
            XCTAssertTrue(preview.waitForNonExistence(timeout: 5))
        }
    }

    @MainActor
    func testPhotosAndMultilineCaptionStayAboveSoftwareKeyboard() throws {
        continueAfterFailure = false
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        try withAgentConversation(orientation: isPad ? .landscapeLeft : .portrait) { app, server, thread in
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

            focusComposer(input, app: app)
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

            capture(isPad ? "rxcode-composer-wide" : "rxcode-composer-iphone")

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
    }

    @MainActor
    private func assertProjectSuggestions(orientation: UIDeviceOrientation) throws {
        continueAfterFailure = false
        try withAgentConversation(orientation: orientation) { app, _, _ in
            let input = app.textViews["chat-input"]
            let keyboard = app.keyboards.firstMatch
            let panel = app.descendants(matching: .any)["mobile-chat-composer-panel"].firstMatch
            let send = app.buttons["send-button"]
            let suggestion = app.buttons["project-mention-row-quick-search-project"]
            focusComposer(input, app: app)
            input.typeText("@cloud Work")

            XCTAssertTrue(suggestion.waitForExistence(timeout: 8))
            XCTAssertTrue(suggestion.isHittable)
            assertComposerFits(panel: panel, input: input, send: send, keyboard: keyboard, app: app)
            XCTAssertTrue(app.frame.contains(suggestion.frame))
            let visibleSuggestions = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "project-mention-row-"))
                .allElementsBoundByIndex.filter(\.isHittable)
            let bottom = visibleSuggestions.map(\.frame.maxY).max() ?? suggestion.frame.maxY
            XCTAssertLessThanOrEqual(bottom, panel.frame.minY)
            XCTAssertLessThan(panel.frame.minY - bottom, 28)

            let form = UIDevice.current.userInterfaceIdiom == .pad ? "ipad"
                : orientation.isLandscape ? "iphone-landscape" : "iphone"
            capture("rxcode-composer-\(form)-suggestions")
            suggestion.tap()
            XCTAssertTrue(suggestion.waitForNonExistence(timeout: 3))
            XCTAssertEqual(input.value as? String, "@Cloud Workspace ")
            XCTAssertTrue(keyboard.exists)
        }
    }

    @MainActor
    private func withAgentConversation(
        orientation: UIDeviceOrientation,
        hasThread: Bool = true,
        perform: (XCUIApplication, MockRelayServer, String) -> Void
    ) throws {
        let agent = AgentProfile(name: "Bello")
        let thread = UUID().uuidString
        let message = ChatMessage(role: .assistant, content: "Send me the two options and I’ll compare them.")
        let session = SessionSummary(id: thread, projectId: agent.id, title: agent.name, updatedAt: .now,
                                     isPinned: false, isArchived: false, isStreaming: false)
        let hub = AgentHubSnapshot(agents: [.init(profile: agent, modelLabel: "Codex", primarySessionId: hasThread ? thread : nil)])
        let server = MockRelayServer(fixtures: .init(projects: [], sessions: hasThread ? [session] : [], branchBriefings: [],
                                                     briefingPlans: [], briefingDocuments: [], threadSummaries: [],
                                                     messagesBySession: hasThread ? [thread: [message]] : [:], agentHub: hub))
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication()
        app.launchArguments = [
            "-uitest-cloud", "-uitest-flowcy", "-uitest-project-mention-results", "-uitest-relay-url", server.relayURL,
            "-uitest-desktop-pubkey", server.desktopPublicKeyHex, "-flowcy.assistant.selection", agent.id.uuidString,
            "-flowcy.appearance", "light", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ]
        app.launch()
        XCUIDevice.shared.orientation = orientation
        defer {
            XCUIDevice.shared.orientation = .portrait
            app.terminate()
        }

        let agentTab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(agentTab.waitForExistence(timeout: 15))
        agentTab.tap()
        if hasThread {
            XCTAssertTrue(app.staticTexts[message.content].firstMatch.waitForExistence(timeout: 10))
        }
        if orientation.isLandscape { XCTAssertGreaterThan(app.frame.width, app.frame.height) }
        perform(app, server, thread)
    }

    @MainActor
    private func focusComposer(_ input: XCUIElement, app: XCUIApplication) {
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        // A fresh simulator can show the QuickPath tutorial over the keyboard.
        let continueButton = app.buttons["Continue"].firstMatch
        if continueButton.exists && continueButton.isHittable { continueButton.tap() }
    }

    @MainActor
    private func clipboardPhoto() -> UIImage {
        let size = CGSize(width: 144, height: 96)
        return UIGraphicsImageRenderer(size: size).image { renderer in
            UIColor.systemTeal.setFill()
            renderer.fill(CGRect(origin: .zero, size: size))
            UIColor.systemYellow.setFill()
            renderer.cgContext.fillEllipse(in: CGRect(x: 50, y: 26, width: 44, height: 44))
        }
    }

    @MainActor
    private func tapPaste(in input: XCUIElement, app: XCUIApplication,
                          file: StaticString = #filePath, line: UInt = #line) {
        input.press(forDuration: 0.8)
        let paste = app.descendants(matching: .any).matching(identifier: "Paste").firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5), file: file, line: line)
        paste.tap()
        let allowPaste = app.buttons["Allow Paste"].firstMatch
        if allowPaste.waitForExistence(timeout: 2) { allowPaste.tap() }
    }

    @MainActor
    private func capture(_ name: String) {
        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = name
        capture.lifetime = .keepAlways
        add(capture)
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
