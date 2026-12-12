import AppKit
import XCTest

final class AgentHubUITests: XCTestCase {
    @MainActor
    func testAgentsPlusCreatesAndReopensAProjectGroup() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        try XCTSkipIf(app.state != .notRunning, "Use an isolated app bundle for this test.")
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let project = support.appendingPathComponent("Dashboard")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: support.appendingPathComponent("agents"), withIntermediateDirectories: true)
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: support)
        }
        let alex = UUID().uuidString
        try JSONSerialization.data(withJSONObject: [["id": UUID().uuidString, "name": "Dashboard", "path": project.path]])
            .write(to: support.appendingPathComponent("projects.json"))
        try JSONSerialization.data(withJSONObject: [
            ["id": alex, "name": "Alex", "primarySessionId": UUID().uuidString],
            ["id": UUID().uuidString, "name": "Bea", "primarySessionId": UUID().uuidString]
        ]).write(to: support.appendingPathComponent("agents/agents.json"))
        app.launchEnvironment = [
            "RXCODE_APP_SUPPORT_DIR": support.path, "RXCODE_UI_TESTING": "1",
            "RXCODE_UNIT_TESTING": "1", "RXCODE_UI_TEST_AGENT_CHAT": "1",
        ]
        app.launchArguments = [
            "-onboardingCompleted", "YES", "-AppleLanguages", "(en)", "-ApplePersistenceIgnoreState", "YES",
            "-showMenuBarExtra", "NO", "-SUEnableAutomaticChecks", "NO", "-agentHubSidebarVisible", "YES"
        ]
        app.launch()
        let releaseNotes = app.sheets.containing(.staticText, identifier: "New in RxCode").firstMatch
        if releaseNotes.waitForExistence(timeout: 3) { releaseNotes.buttons["xmark"].click() }
        let agents = app.buttons["general-route-agents"]
        XCTAssertTrue(agents.waitForExistence(timeout: 30))
        agents.click()
        let back = app.buttons["agents-back-to-team"]
        if back.waitForExistence(timeout: 2) { back.click() }
        let plus = app.descendants(matching: .any)["agents-add-menu"].firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 5))
        plus.click()
        let item = app.menuItems["agents-new-group"].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 3))
        let capture = ProcessInfo.processInfo.environment["RXCODE_GROUP_SCREEN"] != nil
        if capture { captureConversation(app, named: "Agents plus menu") }
        item.click()
        let sheet = app.sheets.firstMatch
        let name = sheet.textFields["project-group-name"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeText("Launch review")
        sheet.buttons["project-group-member-\(alex)"].firstMatch.click()
        if capture { captureConversation(app, named: "New project group") }
        sheet.buttons["Create"].firstMatch.click()
        let empty = sheet.staticTexts["Assign a task"].firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        sheet.buttons["Close"].firstMatch.click()
        let row = app.buttons["Launch review"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
    }

    @MainActor
    private func withAgentConversation(_ test: (XCUIApplication, () -> Void) -> Void) throws {
        continueAfterFailure = false
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let agentID = UUID().uuidString
        let threadID = UUID().uuidString
        let date = ISO8601DateFormatter().string(from: Date())
        func write(_ object: Any, to path: String) throws {
            let file = support.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: object).write(to: file)
        }
        try write([["id": agentID, "name": "Studio Assistant", "primarySessionId": threadID]], to: "agents/agents.json")
        try write([
            "id": threadID, "projectId": agentID, "title": "Studio Assistant", "createdAt": date, "updatedAt": date,
            "messages": [
                ["id": UUID().uuidString, "role": "user", "content": "How did the build go?", "timestamp": date],
                ["id": UUID().uuidString, "role": "assistant", "content": "The build passed.\n\nThe preview is ready.", "timestamp": date, "isResponseComplete": true]
            ]
        ], to: "sessions/\(threadID).json")

        let app = XCUIApplication()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: support)
        }
        app.launchEnvironment = [
            "RXCODE_APP_SUPPORT_DIR": support.path, "RXCODE_UI_TESTING": "1",
            "RXCODE_UNIT_TESTING": "1", "RXCODE_UI_TEST_AGENT_CHAT": "1",
        ]
        app.launchArguments = [
            "-onboardingCompleted", "YES", "-AppleLanguages", "(en)", "-ApplePersistenceIgnoreState", "YES",
            "-showMenuBarExtra", "NO", "-SUEnableAutomaticChecks", "NO", "-agentHubSidebarVisible", "YES",
        ]
        func openConversation() {
            app.launch()
            let releaseNotes = app.sheets.containing(.staticText, identifier: "New in RxCode").firstMatch
            if releaseNotes.waitForExistence(timeout: 3) { releaseNotes.buttons["xmark"].click() }
            let agents = app.buttons["general-route-agents"]
            XCTAssertTrue(agents.waitForExistence(timeout: 30))
            agents.click()
            let selected = app.descendants(matching: .any)["agent-bubble-incoming"].firstMatch
            if selected.waitForExistence(timeout: 4) { return }
            let back = app.buttons["agents-back-to-team"]
            if back.exists { back.click() }
            let profile = app.descendants(matching: .any)["agent-profile-Studio Assistant"].firstMatch
            XCTAssertTrue(profile.waitForExistence(timeout: 10), app.debugDescription)
            app.activate()
            profile.click()
        }
        openConversation()
        test(app, openConversation)
    }

    /// Capture the test window and its popovers on the display hosting the app.
    @MainActor
    private func captureConversation(_ app: XCUIApplication, named name: String) {
        let frame = app.windows.firstMatch.frame
        guard let main = NSScreen.screens.first else { return }
        let center = CGPoint(x: frame.midX, y: main.frame.maxY - frame.midY)
        guard let index = NSScreen.screens.firstIndex(where: { $0.frame.contains(center) }),
              XCUIScreen.screens.indices.contains(index) else { return }
        let screen = NSScreen.screens[index]
        let local = frame.offsetBy(dx: -screen.frame.minX, dy: screen.frame.maxY - main.frame.maxY)
        let scale = screen.backingScaleFactor
        let rect = local.applying(CGAffineTransform(scaleX: scale, y: scale))
        let image = XCUIScreen.screens[index].screenshot().image
        guard let crop = image.cgImage(forProposedRect: nil, context: nil, hints: nil)?.cropping(to: rect) else { return }
        let attachment = XCTAttachment(image: NSImage(cgImage: crop, size: frame.size))
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testAgentContextMenuOpensEditor() throws {
        try withAgentConversation { app, _ in
            let row = app.buttons["agent-profile-Studio Assistant"]
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            row.rightClick()
            let edit = app.menuItems["agent-editAgent"].firstMatch
            XCTAssertTrue(edit.waitForExistence(timeout: 5))
            XCTAssertTrue(app.menuItems["agent-chat"].exists)
            XCTAssertTrue(app.menuItems["agent-deleteAgent"].exists)
            captureConversation(app, named: "Mac Agent Context Menu")
            edit.click()
            XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 5))
        }
    }

    @MainActor
    func testTapbackOpensOverSelectableTextAndFromHoverButton() throws {
        try withAgentConversation { app, _ in
            let incoming = app.descendants(matching: .any)["agent-bubble-incoming"].firstMatch
            let outgoing = app.descendants(matching: .any)["agent-bubble-outgoing"].firstMatch
            XCTAssertTrue(incoming.waitForExistence(timeout: 10), app.debugDescription)
            let like = app.buttons["agent-tapback-like"].firstMatch
            let button = app.buttons["agent-tapback-button"].firstMatch
            for bubble in [incoming, outgoing] {
                app.activate()
                let text = bubble.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                text.hover()
                XCTAssertTrue(button.waitForExistence(timeout: 3))
                text.doubleClick()
                XCTAssertTrue(like.waitForExistence(timeout: 3), app.debugDescription)
                captureConversation(app, named: "Mac Tapback on \(bubble.identifier)")
                app.typeKey(.escape, modifierFlags: [])
                XCTAssertTrue(like.waitForNonExistence(timeout: 3))
            }
            incoming.hover()
            XCTAssertTrue(button.waitForExistence(timeout: 3))
            captureConversation(app, named: "Mac Tapback on hover")
            button.click()
            XCTAssertTrue(like.waitForExistence(timeout: 3))
        }
    }

    @MainActor
    func testSelectAndDeleteMultipleAgentMessages() throws {
        try withAgentConversation { app, openConversation in
            let outgoing = app.descendants(matching: .any)["agent-bubble-outgoing"].firstMatch
            let incoming = app.descendants(matching: .any).matching(identifier: "agent-bubble-incoming")
            let first = incoming.matching(NSPredicate(format: "label CONTAINS %@", "The build passed.")).firstMatch
            let retained = incoming.matching(NSPredicate(format: "label CONTAINS %@", "The preview is ready.")).firstMatch
            XCTAssertTrue(outgoing.waitForExistence(timeout: 10))
            outgoing.rightClick()
            let select = app.menuItems["Select Messages"].firstMatch
            XCTAssertTrue(select.waitForExistence(timeout: 5), app.debugDescription)
            select.click()
            let delete = app.buttons["agent-selection-delete"].firstMatch
            XCTAssertTrue(delete.waitForExistence(timeout: 5))
            XCTAssertTrue(first.waitForExistence(timeout: 5), app.debugDescription)
            first.click()
            XCTAssertTrue(app.staticTexts["2 Selected"].waitForExistence(timeout: 5))
            captureConversation(app, named: "Mac Agent multiple selection")
            delete.click()
            XCTAssertTrue(app.staticTexts["Delete 2 Messages?"].waitForExistence(timeout: 5))
            app.buttons["Delete"].firstMatch.click()
            XCTAssertTrue(delete.waitForNonExistence(timeout: 5))
            XCTAssertFalse(outgoing.exists)
            XCTAssertFalse(first.exists)
            XCTAssertTrue(retained.exists)
            app.terminate()
            openConversation()
            XCTAssertTrue(retained.waitForExistence(timeout: 10))
            XCTAssertFalse(outgoing.exists)
            XCTAssertFalse(first.exists)
        }
    }

    @MainActor
    func testRightClickDeletesOnlyTheSelectedAgentMessage() throws {
        try withAgentConversation { app, openConversation in
            let outgoing = app.descendants(matching: .any)["agent-bubble-outgoing"].firstMatch
            let incoming = app.descendants(matching: .any)["agent-bubble-incoming"].firstMatch
            XCTAssertTrue(outgoing.waitForExistence(timeout: 10), app.debugDescription)
            XCTAssertTrue(incoming.exists)
            outgoing.hover()
            outgoing.rightClick()
            let delete = app.menus.containing(.menuItem, identifier: "Reply").menuItems["Delete"].firstMatch
            XCTAssertTrue(delete.waitForExistence(timeout: 5), app.debugDescription)
            captureConversation(app, named: "macOS Agent message context menu")
            delete.click()
            let title = app.staticTexts["Delete Message?"].firstMatch
            XCTAssertTrue(title.waitForExistence(timeout: 5))
            app.buttons["Delete"].firstMatch.click()
            XCTAssertTrue(outgoing.waitForNonExistence(timeout: 5))
            XCTAssertTrue(incoming.exists)
            app.terminate()
            openConversation()
            XCTAssertTrue(incoming.waitForExistence(timeout: 10))
            XCTAssertFalse(outgoing.exists)
        }
    }

    @MainActor
    func testCreateAgentAndRestoreItWhenReopeningAgents() throws {
        continueAfterFailure = false
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let app = XCUIApplication()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: support)
        }
        app.launchEnvironment = ["RXCODE_APP_SUPPORT_DIR": support.path, "RXCODE_UI_TESTING": "1"]
        app.launchArguments = [
            "-onboardingCompleted", "YES", "-AppleLanguages", "(en)", "-ApplePersistenceIgnoreState", "YES",
            "-showMenuBarExtra", "NO", "-SUEnableAutomaticChecks", "NO", "-agentHubSidebarVisible", "YES",
        ]
        func launch() {
            app.launch()
            let releaseNotes = app.sheets.containing(.staticText, identifier: "New in RxCode").firstMatch
            if releaseNotes.waitForExistence(timeout: 3) { releaseNotes.buttons["xmark"].click() }
        }
        launch()
        let agents = app.buttons["general-route-agents"]
        XCTAssertTrue(agents.waitForExistence(timeout: 30))
        XCTAssertFalse(app.buttons["general-route-chat"].exists)
        agents.click()
        let backToAgents = app.buttons["agents-back-to-team"]
        XCTAssertTrue(backToAgents.waitForExistence(timeout: 10))
        backToAgents.click()
        app.buttons["New Agent"].firstMatch.click()
        let name = app.sheets.textFields["agent-profile-name"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeText("Studio Assistant")
        app.sheets.buttons["Save"].click()
        let profile = app.descendants(matching: .any)["agent-profile-Studio Assistant"].firstMatch
        XCTAssertTrue(profile.waitForExistence(timeout: 5))
        profile.click()
        app.descendants(matching: .any)["agent-memory"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["No Memory Yet"].firstMatch.waitForExistence(timeout: 5))

        XCTAssertFalse(app.buttons["agents-conversations"].exists)
        let team = app.buttons["Team"].firstMatch
        let agentChat = app.buttons["agent-chat"]
        team.click()
        XCTAssertTrue(agentChat.waitForNonExistence(timeout: 5))
        agents.click()
        XCTAssertTrue(agentChat.waitForExistence(timeout: 5))

        app.buttons["general-route-tasks"].click()
        agents.click()
        XCTAssertTrue(agentChat.waitForExistence(timeout: 5))

        app.terminate()
        launch()
        XCTAssertTrue(agents.waitForExistence(timeout: 30))
        agents.click()
        XCTAssertTrue(agentChat.waitForExistence(timeout: 10))

        // Agent actions live outside the Settings window's view hierarchy.
        let actions = app.menuButtons["ellipsis.circle"].firstMatch
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        actions.click()
        let memorySettings = app.menuItems["Agent Memory Database…"].firstMatch
        XCTAssertTrue(memorySettings.waitForExistence(timeout: 5))
        memorySettings.click()

        let settings = app.windows["Settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        let heading = settings.staticTexts["Agent Memory Database"].firstMatch
        XCTAssertTrue(heading.wait(for: \.isHittable, toEqual: true, timeout: 5))
        let screenshot = XCTAttachment(screenshot: settings.screenshot())
        screenshot.name = "Agent Memory Database settings"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
