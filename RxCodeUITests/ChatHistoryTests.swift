import XCTest

final class ChatHistoryTests: XCTestCase {
    @MainActor
    func testSelectedThreadToolbarHasNoCallButton() throws {
        continueAfterFailure = false
        let title = "Thread toolbar verification"
        let app = XCUIApplication()
        defer { app.terminate() }
        app.launchArguments = ["-onboardingCompleted", "YES", "-showMenuBarExtra", "NO", "-SUEnableAutomaticChecks", "NO",
                               "-ApplePersistenceIgnoreState", "YES", "-AppleLanguages", "(en)", "-agentHubSidebarVisible", "YES"]
        app.launchEnvironment = [
            "RXCODE_UI_TESTING": "1", "RXCODE_UNIT_TESTING": "1",
            "RXCODE_UI_TEST_SAVED_THREAD": title
        ]
        app.launch()
        let whatsNew = app.sheets.containing(.staticText, identifier: "New in RxCode").firstMatch
        if whatsNew.waitForExistence(timeout: 3) { whatsNew.buttons["xmark"].click() }
        let chat = app.buttons["general-route-agents"]
        XCTAssertTrue(chat.waitForExistence(timeout: 20))
        chat.click()
        let saved = app.staticTexts[title].firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 10))
        saved.click()
        XCTAssertTrue(app.staticTexts["Saved conversation"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.toolbars.buttons["thread-voice-call"].firstMatch.exists)
        XCTAssertFalse(app.buttons["agent-voice-call"].firstMatch.exists)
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

        let chat = app.buttons["general-route-agents"]
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        chat.click()
        XCTAssertTrue(app.buttons["agents-new-chat"].firstMatch.waitForExistence(timeout: 10))
        assertPreviewCommand(enabled: true)
        app.buttons["general-route-tasks"].click()
        XCTAssertTrue(app.buttons["task-board-add"].waitForExistence(timeout: 10))
        assertPreviewCommand(enabled: false)
    }

    @MainActor
    func testOpenThreadInRightSidebarAndDragToRevealDraft() throws {
        continueAfterFailure = false
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let app = XCUIApplication()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: support)
        }
        app.launchArguments = [
            "-onboardingCompleted", "YES", "-showMenuBarExtra", "NO",
            "-SUEnableAutomaticChecks", "NO", "-ApplePersistenceIgnoreState", "YES",
            "-AppleLanguages", "(en)", "-historyShowAllProjects", "YES",
            "-showRightSidebar", "NO", "-rightInspectorLayout", "",
            "-com.apple.TipKit.HideAllTips", "1",
            "-agentHubSidebarVisible", "YES", "-autoArchiveEnabled", "NO",
        ]
        app.launchEnvironment = [
            "RXCODE_APP_SUPPORT_DIR": support.path, "RXCODE_UNIT_TESTING": "1",
            "RXCODE_UI_TESTING": "1", "RXCODE_UI_TEST_AGENTS_HISTORY": "1",
        ]
        app.launch()
        let notes = app.sheets.containing(.staticText, identifier: "New in RxCode").firstMatch
        if notes.waitForExistence(timeout: 3) { notes.buttons["xmark"].click() }
        let agents = app.buttons["general-route-agents"]
        XCTAssertTrue(agents.waitForExistence(timeout: 30))
        agents.click()

        let elements = app.descendants(matching: .any)
        let global = elements["history-thread-global-chat"].firstMatch
        let repository = elements["history-thread-project-chat"].firstMatch
        XCTAssertTrue(global.waitForExistence(timeout: 10))
        global.click()
        let main = app.staticTexts["Global transcript content"].firstMatch
        XCTAssertTrue(main.waitForExistence(timeout: 10))
        let mainInput = elements["agents-conversation-view"].firstMatch.textViews["chat-input-text-view"].firstMatch
        mainInput.click()
        app.typeText("Main draft")
        XCTAssertTrue(repository.waitForExistence(timeout: 10))
        repository.rightClick()
        let open = app.menuItems["Open in Right Sidebar"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.click()

        let pane = elements["inspector-pane"].firstMatch
        let transcript = pane.staticTexts["Repository transcript content"].firstMatch
        XCTAssertTrue(transcript.waitForExistence(timeout: 10))
        XCTAssertTrue(main.waitForExistence(timeout: 5))
        let input = pane.textViews["chat-input-text-view"].firstMatch
        XCTAssertLessThanOrEqual(mainInput.frame.maxX, pane.frame.minX)
        input.click()
        app.typeText("Sidebar draft")
        func capture(_ name: String) {
            guard ProcessInfo.processInfo.environment["RXCODE_THREAD_SCREENSHOTS"] == "1" else { return }
            let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
            screenshot.name = name
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
        capture("Side-by-side threads")
        app.buttons["inspector-tab-changes"].firstMatch.click()
        XCTAssertTrue(transcript.waitForNonExistence(timeout: 5))

        let center = CGVector(dx: 0.5, dy: 0.5)
        repository.coordinate(withNormalizedOffset: center)
            .click(forDuration: 0.2, thenDragTo: pane.coordinate(withNormalizedOffset: center),
                   withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(transcript.waitForExistence(timeout: 10))
        XCTAssertEqual(elements.matching(identifier: "inspector-tab-thread").count, 1)
        XCTAssertTrue(main.exists)
        XCTAssertLessThan(main.frame.midX, transcript.frame.midX)
        XCTAssertEqual(mainInput.value as? String, "Main draft")
        XCTAssertEqual(input.value as? String, "Sidebar draft")

        let tab = app.buttons["inspector-tab-thread"].firstMatch
        tab.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
            .withOffset(CGVector(dx: -13, dy: 0)).click()
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        capture("Close inspector tab")
        cancel.click()
        XCTAssertTrue(tab.exists)
        XCTAssertEqual(input.value as? String, "Sidebar draft")

        tab.rightClick()
        app.menuItems["Close Tab"].firstMatch.click()
        let confirm = app.buttons["Close Tab"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.click()
        XCTAssertTrue(tab.waitForNonExistence(timeout: 5))
        XCTAssertTrue(main.exists)
        XCTAssertTrue(repository.exists)
    }

    func testBrowseHistoryInsideAgents() {
        continueAfterFailure = false
        let app = XCUIApplication()
        defer { app.terminate() }
        app.launchArguments = [
            "-onboardingCompleted", "YES", "-showMenuBarExtra", "NO",
            "-SUEnableAutomaticChecks", "NO", "-ApplePersistenceIgnoreState", "YES",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-autoArchiveEnabled", "NO",
        ]
        app.launchEnvironment = [
            "RXCODE_UNIT_TESTING": "1",
            "RXCODE_UI_TESTING": "1",
            "RXCODE_UI_TEST_AGENTS_HISTORY": "1",
        ]
        app.launch()
        let releaseNotes = app.sheets.containing(.staticText, identifier: "New in RxCode").firstMatch
        if releaseNotes.waitForExistence(timeout: 3) { releaseNotes.buttons["xmark"].click() }

        let agents = app.buttons["general-route-agents"]
        XCTAssertTrue(agents.waitForExistence(timeout: 30))
        agents.click()

        // The current-project filter starts with the workspace conversation history.
        let history = app.descendants(matching: .any)["agents-conversation-history"].firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["general-route-chat"].exists)
        let globalChat = history.descendants(matching: .any)["history-thread-global-chat"].firstMatch
        XCTAssertTrue(globalChat.waitForExistence(timeout: 10))
        XCTAssertFalse(history.descendants(matching: .any)["history-thread-project-chat"].firstMatch.exists)
        let archivedChat = history.descendants(matching: .any)["history-thread-archived-chat"].firstMatch
        XCTAssertFalse(archivedChat.exists)
        let archive = history.buttons["history-archive-filter"]
        archive.click()
        XCTAssertTrue(archivedChat.waitForExistence(timeout: 5))
        archive.click()

        // Picking a thread opens it while the sidebar stays visible.
        globalChat.click()
        XCTAssertTrue(app.staticTexts["Global transcript content"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(history.exists)
        let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        screenshot.name = "Agents conversation history"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        // The toggle collapses and restores the sidebar.
        let toggle = app.buttons["agent-hub-sidebar-toggle"]
        toggle.click()
        XCTAssertFalse(history.waitForExistence(timeout: 2))
        toggle.click()
        XCTAssertTrue(history.waitForExistence(timeout: 5))

        app.buttons["agents-new-chat"].click()
        XCTAssertFalse(app.staticTexts["Global transcript content"].firstMatch.exists)

        // Switching to Tasks must dismiss the workspace conversation pane,
        // including when its history list has an active selection.
        globalChat.click()
        XCTAssertTrue(app.staticTexts["Global transcript content"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["general-route-tasks"].click()
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: history)
        wait(for: [dismissed], timeout: 5)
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
