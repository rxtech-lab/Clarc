import CryptoKit
import RxCodeCore
import RxCodeSync
import UIKit
import XCTest

final class MobileAgentConversationUITests: XCTestCase {
    @MainActor
    func testLongPressDeletesOnlyTheSelectedAgentBubble() throws {
        continueAfterFailure = false
        let agent = AgentProfile(name: "Nova")
        let sessionID = UUID().uuidString
        let session = SessionSummary(id: sessionID, projectId: agent.id, title: agent.name, updatedAt: .now,
                                     isPinned: false, isArchived: false, isStreaming: false)
        let reply = ChatMessage(role: .assistant, content: "Delete this bubble.\n\nKeep this bubble.", isResponseComplete: true)
        let fixtures = MockFixtures(projects: [], sessions: [session], branchBriefings: [], briefingPlans: [],
                                    briefingDocuments: [], threadSummaries: [], messagesBySession: [sessionID: [reply]],
                                    agentHub: .init(agents: [.init(profile: agent, modelLabel: "Codex", primarySessionId: sessionID)]))
        let server = MockRelayServer(fixtures: fixtures)
        try server.start()
        defer { server.stop() }

        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex, "-flowcy.assistant.selection", agent.id.uuidString]
        app.launch()
        let agentTab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(agentTab.waitForExistence(timeout: 15))
        agentTab.tap()
        let bubbles = app.descendants(matching: .any).matching(identifier: "agent-bubble-incoming")
        let selected = bubbles.matching(NSPredicate(format: "label CONTAINS %@", "Delete this bubble.")).firstMatch
        let retained = bubbles.matching(NSPredicate(format: "label CONTAINS %@", "Keep this bubble.")).firstMatch
        XCTAssertTrue(selected.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(retained.exists)
        selected.press(forDuration: 0.6)
        let delete = app.buttons["Delete"].firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        keepScreenshot("iPhone Agent message context menu", in: app)
        delete.tap()
        let confirmation = app.alerts["Delete Message?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["Delete"].tap()
        XCTAssertTrue(selected.waitForNonExistence(timeout: 5))
        XCTAssertTrue(retained.exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(agentTab.waitForExistence(timeout: 15))
        agentTab.tap()
        XCTAssertTrue(retained.waitForExistence(timeout: 15))
        XCTAssertFalse(selected.exists)
    }

    @MainActor
    func testOpensMiniAppAndUpdatesItsLocalPreview() throws {
        continueAfterFailure = false
        let agent = AgentProfile(name: "Nova")
        let sessionID = UUID().uuidString
        let session = SessionSummary(id: sessionID, projectId: agent.id, title: agent.name, updatedAt: .now,
                                     isPinned: false, isArchived: false, isStreaming: false)
        let appCall = ToolCall(id: "implementation-result", name: JSONUITool.ideName, input: [
            "title": "Implementation Preview",
            "summary": "Review the updated photo experience.",
            "presentation": "mini_app",
            "spec": [
                "root": "root",
                "elements": [
                    "root": ["type": "Stack", "children": ["heading", "toggle", "button", "details"]],
                    "heading": ["type": "Heading", "props": ["text": "Photo viewer"]],
                    "toggle": ["type": "Toggle", "props": ["label": "Show details", "name": "details"]],
                    "button": ["type": "Button", "props": [
                        "label": "View changes", "action": ["type": "set", "name": "details", "value": true],
                    ]],
                    "details": ["type": "Text", "props": [
                        "text": "Photos now fit the available space.",
                        "visibleWhen": ["name": "details", "equals": true],
                    ]],
                ],
            ],
        ], result: "Added to the chat.")
        var photo = ChatMessage(role: .assistant, content: "Here’s the updated view.")
        photo.attachmentPaths = [.init(name: "Preview.png", path: "/tmp/Preview.png", type: "image")]
        let card = ChatMessage(role: .assistant, blocks: [.toolCall(appCall)], isResponseComplete: true)
        let fixtures = MockFixtures(projects: [], sessions: [session], branchBriefings: [],
                                    briefingPlans: [], briefingDocuments: [], threadSummaries: [],
                                    messagesBySession: [sessionID: [photo, card]],
                                    agentHub: .init(agents: [.init(profile: agent, modelLabel: "Codex", primarySessionId: sessionID)]))
        let server = MockRelayServer(fixtures: fixtures)
        try server.start()
        defer { server.stop() }

        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex, "-flowcy.assistant.selection", agent.id.uuidString]
        app.launch()
        let agentTab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(agentTab.waitForExistence(timeout: 15))
        agentTab.tap()
        let open = app.buttons["json-ui-implementation-result"]
        XCTAssertTrue(open.waitForExistence(timeout: 15))
        let loadingImage = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Loading image…")).firstMatch
        XCTAssertTrue(loadingImage.exists, app.debugDescription)
        keepScreenshot("Agent image loading and mini app card", in: app)

        let surface = app.navigationBars["Implementation Preview"]
        XCTAssertFalse(surface.exists)
        open.tap()
        XCTAssertTrue(surface.waitForExistence(timeout: 5))
        let details = app.staticTexts["Photos now fit the available space."]
        XCTAssertFalse(details.exists)
        app.buttons["View changes"].tap()
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        app.buttons["Dismiss status"].tap()
        keepScreenshot("Agent mini app full screen", in: app)
        surface.buttons["Done"].tap()
        XCTAssertTrue(open.waitForExistence(timeout: 5))
    }

    @MainActor
    private func keepScreenshot(_ name: String, in app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testImageStackSwipesWithoutOpeningPhoto() throws {
        continueAfterFailure = false
        let agent = AgentProfile(name: "Photo Review Agent")
        let session = SessionSummary(id: UUID().uuidString, projectId: agent.id, title: agent.name, updatedAt: .now,
                                     isPinned: false, isArchived: false, isStreaming: false)
        let photoSize = CGSize(width: 420, height: 1180)
        func photo(_ filename: String, endOfReply: Bool) -> ChatMessage {
            var message = ChatMessage(role: .assistant, isResponseComplete: endOfReply)
            message.attachmentPaths = [.init(name: filename, path: "/tmp/\(filename)", type: "image",
                                             width: Int(photoSize.width), height: Int(photoSize.height))]
            return message
        }
        let first = photo("First.png", endOfReply: false)
        let second = photo("Second.png", endOfReply: true)
        let messages = [
            ChatMessage(role: .user, content: "Show me both photos."),
            first,
            ChatMessage(role: .assistant, content: "Here are both options."),
            second,
        ]
        let fixtures = MockFixtures(projects: [], sessions: [session], branchBriefings: [], briefingPlans: [],
                                    briefingDocuments: [], threadSummaries: [], messagesBySession: [session.id: messages],
                                    agentHub: .init(agents: [.init(profile: agent, modelLabel: "Codex", primarySessionId: session.id)]))
        let server = MockRelayServer(fixtures: fixtures)
        try server.start()
        defer { server.stop() }

        let png = UIGraphicsImageRenderer(size: photoSize).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: photoSize))
            UIColor.systemYellow.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 260, y: 180, width: 100, height: 100))
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(x: 0, y: 980, width: photoSize.width, height: 200))
        }
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex, "-flowcy.assistant.selection", agent.id.uuidString,
                               "-uitest-cached-photo", [first.id, second.id].map(\.uuidString).joined(separator: ",")]
        app.launchEnvironment["UITEST_PHOTO_PNG"] = png.base64EncodedString()
        app.launch()
        let agentTab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(agentTab.waitForExistence(timeout: 15))
        agentTab.tap()

        let count = app.buttons["agent-image-stack-count"]
        let stack = app.descendants(matching: .any)["agent-image-stack"].firstMatch
        XCTAssertTrue(stack.waitForExistence(timeout: 15))
        XCTAssertTrue(count.wait(for: \.label, toEqual: "1 of 2 images", timeout: 5))
        stack.swipeLeft()
        XCTAssertTrue(count.wait(for: \.label, toEqual: "2 of 2 images", timeout: 5))
        XCTAssertFalse(app.buttons["Done"].exists)

        stack.swipeRight()
        XCTAssertTrue(count.wait(for: \.label, toEqual: "1 of 2 images", timeout: 5))
        XCTAssertFalse(app.buttons["Done"].exists)
        stack.swipeLeft()
        XCTAssertTrue(count.wait(for: \.label, toEqual: "2 of 2 images", timeout: 5))
        keepScreenshot("Photo stack after swiping", in: app)

        stack.tap()
        let photoTitle = app.staticTexts["2 of 2"].firstMatch
        let detailPhoto = app.images["Second.png"].firstMatch
        XCTAssertTrue(photoTitle.waitForExistence(timeout: 5))
        XCTAssertTrue(detailPhoto.waitForExistence(timeout: 5))
        keepScreenshot("Selected photo detail after tapping", in: app)
        XCTAssertLessThan(detailPhoto.frame.minY, photoTitle.frame.minY)
        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertGreaterThanOrEqual(detailPhoto.frame.maxY, app.frame.maxY - 4)
        }
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.38, dy: 0.5))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.84, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(app.staticTexts["1 of 2"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        count.tap()
        XCTAssertTrue(app.navigationBars["2 Images"].waitForExistence(timeout: 5))
        let galleryPhotos = app.buttons.matching(identifier: "agent-image-gallery-cell")
        XCTAssertEqual(galleryPhotos.count, 2)
        galleryPhotos.firstMatch.tap()
        let back = app.buttons["agent-photo-gallery-back"]
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(app.navigationBars["2 Images"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testAgentSentPhotoRendersFromEncryptedStorage() throws {
        continueAfterFailure = false
        let agent = AgentProfile(name: "Photo Review Agent")
        let session = SessionSummary(id: UUID().uuidString, projectId: agent.id, title: agent.name, updatedAt: .now,
                                     isPinned: false, isArchived: false, isStreaming: false)
        let fixture = try sentPhotoFixture()
        let photo = fixture.message
        let reference = try XCTUnwrap(photo.agentPhoto)
        let expired = AgentPhotoReference(ticket: "synthetic-expired", key: reference.key, filename: "Expired.webp",
                                          size: reference.size, expiresAt: .distantPast)
        let expiredMessage = ChatMessage(role: .assistant, isResponseComplete: true, agentPhoto: expired)
        let fixtures = MockFixtures(projects: [], sessions: [session], branchBriefings: [], briefingPlans: [],
                                    briefingDocuments: [], threadSummaries: [],
                                    messagesBySession: [session.id: [ChatMessage(role: .user, content: "Send me the mountain study.")]],
                                    agentHub: .init(agents: [.init(profile: agent, modelLabel: "Codex", primarySessionId: session.id)]))
        let server = MockRelayServer(fixtures: fixtures)
        try server.start()
        defer { server.stop() }
        let photoURL = try server.serveEncryptedPhoto(fixture.ciphertext)

        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex,
                               "-flowcy.assistant.selection", agent.id.uuidString,
                               "-uitest-agent-photo-url", photoURL.absoluteString]
        app.launch()
        let tab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(app.staticTexts["Send me the mountain study."].waitForExistence(timeout: 12))
        server.sendMessageUpdate(photo, in: session.id, kind: .messageAppended)

        let bubble = app.buttons["agent-sent-photo"]
        XCTAssertTrue(bubble.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertEqual(bubble.label, reference.filename)
        if !photo.content.isEmpty { XCTAssertTrue(app.staticTexts[photo.content].exists) }
        let sentScreenshot = XCTAttachment(screenshot: app.screenshot())
        sentScreenshot.name = "rxcode-agent-sent-photo"
        sentScreenshot.lifetime = .keepAlways
        add(sentScreenshot)

        bubble.tap()
        XCTAssertTrue(app.staticTexts[reference.filename].firstMatch.waitForExistence(timeout: 5))
        keepScreenshot("Single photo detail with glass title", in: app)
        app.buttons["Done"].tap()
        XCTAssertTrue(bubble.waitForExistence(timeout: 5))

        server.sendMessageUpdate(expiredMessage, in: session.id, kind: .messageAppended)
        XCTAssertTrue(app.descendants(matching: .any)["agent-photo-expired"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons.matching(identifier: "agent-sent-photo").count, 1)
        let expiredScreenshot = XCTAttachment(screenshot: app.screenshot())
        expiredScreenshot.name = "rxcode-agent-photo-expired"
        expiredScreenshot.lifetime = .keepAlways
        add(expiredScreenshot)
    }

    private struct SentPhotoFixture: Decodable {
        let message: ChatMessage
        let ciphertext: Data
    }

    @MainActor
    private func sentPhotoFixture() throws -> SentPhotoFixture {
        // A desktop dispatch test can provide its exact emitted message and
        // encrypted storage bytes for a local cross-app verification run.
        if let encoded = ProcessInfo.processInfo.environment["RXCODE_SENT_PHOTO_FIXTURE"] {
            return try JSONDecoder().decode(SentPhotoFixture.self, from: XCTUnwrap(Data(base64Encoded: encoded)))
        }
        let sky = UIColor(red: 0.26, green: 0.55, blue: 0.82, alpha: 1)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 420, height: 264)).image { context in
            sky.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 420, height: 264))
            UIColor(red: 1, green: 0.83, blue: 0.49, alpha: 1).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 310, y: 35, width: 60, height: 60))
            UIColor(red: 0.27, green: 0.37, blue: 0.58, alpha: 1).setFill()
            let peaks = UIBezierPath()
            peaks.move(to: CGPoint(x: 0, y: 206))
            peaks.addLine(to: CGPoint(x: 128, y: 77))
            peaks.addLine(to: CGPoint(x: 240, y: 190))
            peaks.addLine(to: CGPoint(x: 308, y: 118))
            peaks.addLine(to: CGPoint(x: 420, y: 206))
            peaks.addLine(to: CGPoint(x: 420, y: 264))
            peaks.addLine(to: CGPoint(x: 0, y: 264))
            peaks.close()
            peaks.fill()
            UIColor(red: 0.14, green: 0.39, blue: 0.40, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 207, width: 420, height: 57))
        }
        let webp = try XCTUnwrap(WebPEncoder.encode(try XCTUnwrap(image.cgImage)))
        let key = SymmetricKey(size: .bits256)
        let ciphertext = try XCTUnwrap(AES.GCM.seal(webp, using: key).combined)
        let reference = AgentPhotoReference(ticket: "synthetic-photo", key: key.withUnsafeBytes { Data($0) },
                                            filename: "Mountain study.webp", size: webp.count,
                                            expiresAt: .now.addingTimeInterval(7 * 24 * 60 * 60))
        let photo = ChatMessage(role: .assistant, content: "Here’s the mountain study.", isResponseComplete: true, agentPhoto: reference)
        return SentPhotoFixture(message: photo, ciphertext: ciphertext)
    }

    @MainActor
    func testAssistantMenuKeepsScrollPositionDuringAgentUpdates() throws {
        continueAfterFailure = false
        let agents = (1...32).map { index in
            AgentHubAgent(profile: AgentProfile(name: "Picker Agent \(index)"), modelLabel: "Codex")
        }
        var fixtures = MockFixtures.standard()
        fixtures.agentHub = AgentHubSnapshot(agents: agents)
        let server = MockRelayServer(fixtures: fixtures)
        try server.start()
        defer { server.stop() }

        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex]
        app.launch()
        let tab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()

        let picker = app.buttons["assistant-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        picker.tap()
        let sheet = app.navigationBars["Choose Assistant"]
        let first = app.buttons[agents[0].profile.displayName]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        first.tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", agents[0].profile.displayName), object: picker
        )
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        picker.tap()
        let list = app.collectionViews["assistant-picker-list"]
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        let finalAgent = try XCTUnwrap(agents.last)
        let last = app.buttons[finalAgent.profile.displayName]
        for _ in 0..<16 {
            if last.exists, last.isHittable { break }
            list.swipeUp()
        }
        XCTAssertTrue(last.isHittable)
        let scrolledFrame = last.frame

        var updated = AgentHubSnapshot(agents: agents)
        updated.agents[0].isStreaming = true
        updated.agents[0].lastMessagePreview = "Working on the latest request"
        server.updateAgentHub(updated)

        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !last.exists || !last.isHittable || abs(last.frame.midY - scrolledFrame.midY) > 2
        }, object: nil)
        moved.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 3), .completed, "The menu moved after an agent activity update.")
        last.tap()
        let selected = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", finalAgent.profile.displayName), object: picker
        )
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed)
    }

    @MainActor
    func testAttachButtonSharesComposerDraftBeforeAndAfterFirstMessage() throws {
        try checkBothAttachmentComposers { app, hasThread in
            let attach = app.buttons["agent-composer-attachment"]
            XCTAssertTrue(attach.waitForExistence(timeout: 12))
            let input = app.textViews[hasThread ? "chat-input" : "agent-first-message-composer"]
            XCTAssertTrue(input.exists)
            XCTAssertEqual(attach.frame.width, 48, accuracy: 2)
            XCTAssertEqual(attach.frame.height, attach.frame.width, accuracy: 2)
            XCTAssertGreaterThanOrEqual(input.frame.minX - attach.frame.maxX, 20)
            XCTAssertLessThan(abs(attach.frame.midY - input.frame.midY), 12)
            input.tap()
            input.typeText("Check this image")
            attach.tap()
            XCTAssertTrue(app.buttons["Choose File"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["Choose Photos"].exists)
            XCTAssertFalse(app.navigationBars["Send Attachment"].exists)
            app.buttons["Choose File"].tap()
            let cancel = app.buttons["Cancel"].firstMatch
            XCTAssertTrue(cancel.waitForExistence(timeout: 8))
            cancel.tap()
            XCTAssertTrue(attach.waitForExistence(timeout: 5))
            XCTAssertEqual(input.value as? String, "Check this image")
        }
    }

    @MainActor
    func testRemovingImagePreviewPreservesCaption() throws {
        try checkBothAttachmentComposers { app, hasThread in
            let input = app.textViews[hasThread ? "chat-input" : "agent-first-message-composer"]
            XCTAssertTrue(input.waitForExistence(timeout: 10))
            input.tap()
            input.typeText("Keep my caption")
            app.buttons["agent-composer-attachment"].tap()
            app.buttons["Choose Photos"].tap()
            let photos = app.images.matching(NSPredicate(format: "label BEGINSWITH[c] 'Photo,' OR label BEGINSWITH[c] 'Screenshot,'"))
            let second = photos.element(boundBy: 1)
            XCTAssertTrue(second.waitForExistence(timeout: 35), app.debugDescription)
            photos.element(boundBy: 0).tap()
            second.tap()
            let add = app.navigationBars["Photos"].buttons.matching(NSPredicate(format: "label BEGINSWITH[c] 'Add' OR label == 'Done'")).firstMatch
            XCTAssertTrue(add.wait(for: \.isEnabled, toEqual: true, timeout: 5), app.debugDescription)
            add.tap()
            let previews = app.images.matching(identifier: "agent-attachment-preview")
            let remove = app.buttons.matching(identifier: "remove-attachment-preview").firstMatch
            // Both full-size photos are encoded before the previews become removable.
            XCTAssertTrue(previews.element(boundBy: 1).waitForExistence(timeout: 60), app.debugDescription)
            remove.tap()
            XCTAssertEqual(previews.count, 1)
            let image = previews.firstMatch
            XCTAssertLessThanOrEqual(image.frame.maxY, input.frame.minY)
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = hasThread ? "Image preview in conversation" : "Image preview before first send"
            screenshot.lifetime = .keepAlways
            self.add(screenshot)
            remove.tap()
            XCTAssertFalse(image.exists)
            XCTAssertFalse(remove.exists)
            XCTAssertEqual(input.value as? String, "Keep my caption")
        }
    }

    @MainActor
    private func checkBothAttachmentComposers(_ check: (XCUIApplication, Bool) throws -> Void) throws {
        continueAfterFailure = false
        for hasThread in [false, true] {
            let agent = AgentProfile(name: "Attachment Agent")
            let thread = UUID().uuidString
            let session = SessionSummary(id: thread, projectId: agent.id, title: agent.name, updatedAt: .now,
                                         isPinned: false, isArchived: false, isStreaming: false)
            let hub = AgentHubSnapshot(agents: [.init(profile: agent, modelLabel: "Codex", primarySessionId: hasThread ? thread : nil)])
            let fixtures = MockFixtures(projects: [], sessions: hasThread ? [session] : [], branchBriefings: [],
                                        briefingPlans: [], briefingDocuments: [], threadSummaries: [],
                                        messagesBySession: hasThread ? [thread: [ChatMessage(role: .assistant, content: "Hello")]] : [:],
                                        agentHub: hub)
            let server = MockRelayServer(fixtures: fixtures)
            try server.start()
            defer { server.stop() }
            let app = XCUIApplication()
            app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                                   "-uitest-desktop-pubkey", server.desktopPublicKeyHex, "-flowcy.assistant.selection", agent.id.uuidString]
            app.launch()
            let tab = app.buttons["Agent"].firstMatch
            XCTAssertTrue(tab.waitForExistence(timeout: 15))
            tab.tap()
            defer { app.terminate() }
            try check(app, hasThread)
        }
    }

    @MainActor
    func testSubagentsOpensAssignedProjectThread() throws {
        continueAfterFailure = false
        let agent = AgentProfile(name: "Nova")
        var fixtures = MockFixtures.standard()
        let thread = try XCTUnwrap(fixtures.sessions.first)
        var job = AgentJob(agentId: agent.id, kind: .subagent, title: "Fix sidebar", prompt: "Fix the sidebar")
        job.sessionKey = thread.id
        job.presentation = .init(phase: .waiting, ownerName: agent.name, projectName: "Project Alpha",
                                 threadTitle: thread.title, waitingFor: "Update login")
        fixtures.agentHub = .init(agents: [.init(profile: agent, modelLabel: "Codex")], jobs: [job])
        let server = MockRelayServer(fixtures: fixtures)
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex, "-flowcy.assistant.selection", agent.id.uuidString]
        app.launch()
        let tab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        app.buttons["agent-actions-menu"].tap()
        app.buttons["Subagents"].tap()
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", job.title, "Update login")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(app.staticTexts["Hello from \(thread.title)."].firstMatch.waitForExistence(timeout: 10))
    }

    /// The same switches open from the agent's menu and from Notifications.
    @MainActor
    func testAgentEventsSwitchFromTheAgentMenuAndNotifications() throws {
        continueAfterFailure = false
        let agent = AgentProfile(name: "Events Agent")
        let hooks = [
            AgentHookInfo(name: "task_board.item_completed", title: "Task-board item completed",
                          summary: "A task on any project's board moves to Done.", systemImage: "checkmark.circle"),
            AgentHookInfo(name: "thread.created", title: "New thread created",
                          summary: "A new chat thread starts in any project.", systemImage: "plus.bubble"),
        ]
        var fixtures = MockFixtures.standard()
        fixtures.agentHub = AgentHubSnapshot(agents: [.init(profile: agent, modelLabel: "Codex")], hooks: hooks)
        let server = MockRelayServer(fixtures: fixtures)
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication()
        app.launchArguments = ["-uitest-cloud", "-uitest-flowcy", "-uitest-relay-url", server.relayURL,
                               "-uitest-desktop-pubkey", server.desktopPublicKeyHex, "-flowcy.assistant.selection", agent.id.uuidString]
        app.launch()
        func keepScreenshot(_ name: String) {
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = name
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }

        let tab = app.buttons["Agent"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        let actions = app.buttons["agent-actions-menu"]
        XCTAssertTrue(actions.waitForExistence(timeout: 10))
        actions.tap()
        let actionsList = app.collectionViews["agent-actions-list"]
        XCTAssertTrue(actionsList.waitForExistence(timeout: 5))
        let agentEvents = actionsList.buttons["agent-events"]
        for _ in 0..<3 {
            if agentEvents.exists, agentEvents.isHittable { break }
            actionsList.swipeUp()
        }
        XCTAssertTrue(agentEvents.exists && agentEvents.isHittable)
        agentEvents.tap()
        let toggle = app.switches["agent-event-\(hooks[0].name)"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "0")
        toggle.switches.firstMatch.tap()
        XCTAssertTrue(toggle.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        XCTAssertEqual(toggle.value as? String, "1")
        keepScreenshot("Agent events sheet")
        app.buttons["Done"].firstMatch.tap()

        app.buttons["Settings"].firstMatch.tap()
        let integrations = app.buttons["Integrations"]
        XCTAssertTrue(integrations.waitForExistence(timeout: 5))
        integrations.tap()
        app.buttons["Notifications"].firstMatch.tap()
        let settings = app.buttons["Notification Settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        let events = app.buttons["notifications-agent-events"].firstMatch
        XCTAssertTrue(events.waitForExistence(timeout: 5))
        keepScreenshot("Notification settings")
        events.tap()
        // On a fresh device the app's own permission prompt can take the tap.
        let deny = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons
            .matching(NSPredicate(format: "label BEGINSWITH 'Don'")).firstMatch
        if deny.waitForExistence(timeout: 3) {
            deny.tap()
            if !app.navigationBars["Agent Events"].waitForExistence(timeout: 2) { events.tap() }
        }
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", agent.name)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertTrue(row.label.contains("1 of 2"), row.label)
        keepScreenshot("Agent events list")
        row.tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "1")
        toggle.switches.firstMatch.tap()
        XCTAssertTrue(toggle.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        XCTAssertEqual(toggle.value as? String, "0")
    }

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
        XCTAssertEqual(app.buttons["assistant-picker"].value as? String, agent.name)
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
