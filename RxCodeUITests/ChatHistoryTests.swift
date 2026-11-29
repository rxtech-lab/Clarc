import XCTest

final class ChatHistoryTests: XCTestCase {
    @MainActor
    func testToolbarCallOpensSeparateWindowForSelectedThread() throws {
        continueAfterFailure = false
        let title = "Call window verification"
        let app = XCUIApplication()
        defer { app.terminate() }
        app.launchArguments = ["-onboardingCompleted", "YES", "-showMenuBarExtra", "NO", "-SUEnableAutomaticChecks", "NO",
                               "-ApplePersistenceIgnoreState", "YES", "-AppleLanguages", "(en)", "-globalChatSidebarVisible", "YES"]
        app.launchEnvironment = [
            "RXCODE_UI_TESTING": "1", "RXCODE_UNIT_TESTING": "1",
            "RXCODE_UI_TEST_CONNECTING_CALL_THREAD": title
        ]
        app.launch()
        let whatsNew = app.sheets.containing(.staticText, identifier: "New in RxCode").firstMatch
        if whatsNew.waitForExistence(timeout: 3) { whatsNew.buttons["xmark"].click() }
        let chat = app.buttons["general-route-chat"]
        XCTAssertTrue(chat.waitForExistence(timeout: 20))
        chat.click()
        let saved = app.staticTexts[title].firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 10))
        saved.click()
        let button = app.toolbars.buttons["thread-voice-call"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        let windows = app.windows.count
        button.click()
        let call = app.windows.containing(.button, identifier: "voice-call-hang-up").firstMatch
        XCTAssertTrue(call.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(app.windows.count, windows)
        let target = call.staticTexts["voice-call-target"]
        XCTAssertTrue(target.exists && (target.label == title || target.value as? String == title))
        XCTAssertTrue(call.staticTexts["Connecting…"].exists)
        XCTAssertFalse(call.staticTexts["Voice Call"].exists)
        let original = call.frame
        let distance = min(original.width * 0.8, original.minX - 12)
        if distance > 60 {
            let handle = call.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.04))
            handle.click(forDuration: 0.2, thenDragTo: handle.withOffset(CGVector(dx: -distance, dy: 0)))
            XCTAssertLessThan(call.frame.minX, original.minX - 30)
        }
        call.buttons["voice-call-hang-up"].click()
        XCTAssertTrue(call.waitForNonExistence(timeout: 10))
    }

    @MainActor
    func testWindowPreviewCommandFollowsChatNavigation() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let project = ["id": UUID().uuidString, "name": "Preview Project", "path": support.path]
        try JSONSerialization.data(withJSONObject: [project]).write(to: support.appendingPathComponent("projects.json"))
        let app = XCUIApplication()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: support)
        }
        app.launchArguments = [
            "-onboardingCompleted", "YES", "-showMenuBarExtra", "NO",
            "-SUEnableAutomaticChecks", "NO", "-ApplePersistenceIgnoreState", "YES",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
        ]
        app.launchEnvironment = ["RXCODE_APP_SUPPORT_DIR": support.path, "RXCODE_UNIT_TESTING": "1"]
        app.launch()
        let whatsNew = app.sheets.containing(.staticText, identifier: "New in RxCode").firstMatch
        if whatsNew.waitForExistence(timeout: 5) { whatsNew.buttons["xmark"].click() }
        app.activate()

        func assertPreviewCommand(enabled: Bool) {
            app.menuBarItems["View"].click()
            let preview = app.menuItems["Preview a Window…"]
            XCTAssertTrue(preview.waitForExistence(timeout: 5))
            XCTAssertEqual(preview.isEnabled, enabled)
            app.typeKey(.escape, modifierFlags: [])
        }

        let chat = app.buttons["general-route-chat"]
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        chat.click()
        XCTAssertTrue(app.buttons["global-new-chat"].firstMatch.waitForExistence(timeout: 10))
        assertPreviewCommand(enabled: true)
        app.buttons["general-route-tasks"].click()
        XCTAssertTrue(app.buttons["task-board-add"].waitForExistence(timeout: 10))
        assertPreviewCommand(enabled: false)
    }

    func testBrowseHistoryInsideChatTab() throws {
        continueAfterFailure = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ChatHistory-\(UUID())")
        let project = root.appendingPathComponent("Repository")
        let support = root.appendingPathComponent("AppSupport")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let projectID = UUID().uuidString
        let globalID = "28D14445-94B0-4474-BA4D-BFAD56F93B01"
        let date = ISO8601DateFormatter().string(from: Date())

        func write(_ value: Any, to path: String) throws {
            let url = support.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: value).write(to: url)
        }

        try write([["id": projectID, "name": "History Repository", "path": project.path]], to: "projects.json")
        for (id, owner, title, message, archived) in [
            ("project-chat", projectID, "Saved repository chat", "Repository transcript content", false),
            ("global-chat", globalID, "Saved global chat", "Global transcript content", false),
            ("archived-chat", globalID, "Archived conversation", "Archived transcript content", true),
        ] {
            try write([
                "id": id, "projectId": owner, "title": title,
                "createdAt": date, "updatedAt": date, "origin": "legacyRxCode",
                "isArchived": archived,
                "messages": [["id": UUID().uuidString, "role": "user", "content": message, "timestamp": date]],
            ], to: "sessions/\(id).json")
        }

        let app = XCUIApplication()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: root)
        }
        app.launchArguments = [
            "-onboardingCompleted", "YES", "-showMenuBarExtra", "NO",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-historyShowAllProjects", "NO", "-historyShowArchived", "NO",
            "-autoArchiveEnabled", "NO", "-globalChatSidebarVisible", "YES",
        ]
        app.launchEnvironment = ["RXCODE_APP_SUPPORT_DIR": support.path, "RXCODE_UI_TESTING": "1"]
        app.launch()

        let chatTab = app.buttons["general-route-chat"]
        XCTAssertTrue(chatTab.waitForExistence(timeout: 30))
        chatTab.click()

        // History lives in a collapsible sidebar inside the Chat tab, scoped
        // to chats started from the Chat tab.
        let history = app.descendants(matching: .any)["global-chat-history"].firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["global-chat-welcome-history"].exists)
        let globalChat = history.staticTexts["Saved global chat"].firstMatch
        XCTAssertTrue(globalChat.waitForExistence(timeout: 10))
        XCTAssertFalse(history.staticTexts["Saved repository chat"].firstMatch.exists)
        XCTAssertFalse(history.staticTexts["Archived conversation"].firstMatch.exists)

        // Picking a thread opens it while the sidebar stays visible.
        globalChat.click()
        XCTAssertTrue(app.staticTexts["Global transcript content"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(history.exists)

        // The toggle collapses and restores the sidebar.
        let toggle = app.buttons["global-chat-sidebar-toggle"]
        toggle.click()
        XCTAssertFalse(history.waitForExistence(timeout: 2))
        toggle.click()
        XCTAssertTrue(history.waitForExistence(timeout: 5))

        app.buttons["global-new-chat"].click()
        XCTAssertFalse(app.staticTexts["Global transcript content"].firstMatch.exists)

        // Switching back to Projects must dismiss the global chat surface,
        // including when its history list has an active selection.
        globalChat.click()
        XCTAssertTrue(app.staticTexts["Global transcript content"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["general-route-tasks"].click()
        XCTAssertTrue(app.buttons["task-board-add"].waitForExistence(timeout: 10))
        XCTAssertFalse(history.exists)
    }
}

@MainActor
final class BriefingNavigationTests: XCTestCase {
    func testSelectedProjectsCurrentBranchBriefingOpensInTimeline() throws {
        continueAfterFailure = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BriefingNavigation-\(UUID())")
        let project = root.appendingPathComponent("Repository")
        let support = root.appendingPathComponent("AppSupport")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)

        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["init", "-b", "main", project.path]
        git.standardOutput = Pipe()
        git.standardError = Pipe()
        try git.run()
        git.waitUntilExit()
        XCTAssertEqual(git.terminationStatus, 0)

        let projects = [["id": UUID().uuidString, "name": "Briefing Repository", "path": project.path]]
        try JSONSerialization.data(withJSONObject: projects)
            .write(to: support.appendingPathComponent("projects.json"))

        let app = XCUIApplication()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: root)
        }
        app.launchArguments = ["-onboardingCompleted", "YES", "-showMenuBarExtra", "NO"]
        app.launchEnvironment = [
            "RXCODE_APP_SUPPORT_DIR": support.path,
            "RXCODE_UI_TESTING": "1",
            "RXCODE_UI_TEST_SEED_BRIEFING": "1",
        ]
        app.launch()

        let projectRow = app.staticTexts["Briefing Repository"].firstMatch
        XCTAssertTrue(projectRow.waitForExistence(timeout: 30))
        projectRow.click()
        let briefingTab = app.buttons["general-route-briefing"]
        XCTAssertTrue(briefingTab.waitForExistence(timeout: 10))
        briefingTab.click()

        // The briefing tab opens the all-projects timeline, which includes
        // the selected project's current-branch briefing as a folded card.
        XCTAssertTrue(app.staticTexts["Seeded briefing for the local UI acceptance test."].waitForExistence(timeout: 10))
    }
}
