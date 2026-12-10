import AppKit
import XCTest

@MainActor final class DesignStudioUITests: XCTestCase {
    private let app = XCUIApplication()
    private let id = UUID()
    private let support = FileManager.default.temporaryDirectory.appending(path: "DesignStudioUI-\(UUID())")
    private func item(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }

    private func configureApp(extraEnvironment: [String: String]) throws {
        continueAfterFailure = false
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        var env: [String: String] = [
            "RXCODE_APP_SUPPORT_DIR": support.path,
            "RXCODE_UI_TESTING": "1",
            "RXCODE_UNIT_TESTING": "1",
            "RXCODE_DESIGN_PLAN": id.uuidString
        ]
        for (key, value) in extraEnvironment { env[key] = value }
        app.launchEnvironment = env
        app.launchArguments = ["-onboardingCompleted", "YES", "-showMenuBarExtra", "NO", "-AppleLanguages", "(en)",
                               "-AppleLocale", "en_US", "-ApplePersistenceIgnoreState", "YES", "-com.apple.TipKit.HideAllTips", "1",
                               "-SUEnableAutomaticChecks", "NO"]
        addTeardownBlock { @MainActor [app, support] in
            app.terminate()
            try? FileManager.default.removeItem(at: support)
        }
    }

    private func launch(twoVersions: Bool = false) throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "sample.rxdesign", withExtension: "json"))
        try configureApp(extraEnvironment: [
            "RXCODE_DESIGN_FIXTURE": fixture.path,
            "RXCODE_DESIGN_SIM_FIXTURE": "1",
            "RXCODE_DESIGN_TWO_VERSIONS": twoVersions ? "1" : "0"
        ])
        openPlan()
    }

    private func launchAndOpenPlanThread() {
        app.launch()
        app.activate()
        let new = app.sheets.containing(.staticText, identifier: "New in RxCode").firstMatch
        if new.waitForExistence(timeout: 2) { new.buttons["xmark"].click() }
        let chat = item("general-route-agents")
        XCTAssertTrue(chat.waitForExistence(timeout: 25))
        chat.click()
        if !item("open-design-studio").exists {
            let row = item("history-thread-\(id.uuidString)")
            if !row.waitForExistence(timeout: 2) { item("agent-hub-sidebar-toggle").click() }
            XCTAssertTrue(row.waitForExistence(timeout: 8), app.windows.firstMatch.debugDescription)
            row.click()
        }
        XCTAssertTrue(item("open-design-studio").waitForExistence(timeout: 8))
    }

    private func openPlan() {
        launchAndOpenPlanThread()
        XCTAssertTrue(app.staticTexts["3 screens"].firstMatch.waitForExistence(timeout: 8))
        item("open-design-studio").click()
        XCTAssertTrue(item("design-canvas-frame").waitForExistence(timeout: 12))
    }

    private func menu(_ id: String, choose title: String) {
        item(id).click()
        let entry = app.menuItems[title].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 4), app.debugDescription)
        entry.click()
    }

    private func switchSegment(_ title: String, picker: String) {
        let target = item(picker).descendants(matching: .any).matching(NSPredicate(format: "label == %@ OR title == %@", title, title)).firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 3), item(picker).debugDescription)
        target.click()
    }

    private func saveComment(_ text: String) {
        let field = item("design-comment-text")
        XCTAssertTrue(field.waitForExistence(timeout: 4), app.debugDescription)
        field.click()
        field.typeText(text)
        item("design-save-comment").click()
        XCTAssertTrue(item("studio-chat-queued").waitForExistence(timeout: 3), "The comment waits in the chat sidebar.")
    }

    func testQuickCanvasCommentsApprovalAndRelaunch() throws {
        try launch()
        let node = item("design-node-favorites")
        XCTAssertTrue(node.waitForExistence(timeout: 4))
        node.coordinate(withNormalizedOffset: .init(dx: 0.6, dy: 0.5)).rightClick()
        saveComment("Keep this label")
        let row = item("design-tree-favorites")
        if !row.exists {
            let root = app.outlineRows.containing(.button, identifier: "design-tree-library").firstMatch
            root.disclosureTriangles.firstMatch.click()
        }
        XCTAssertTrue(row.isSelected, "The canvas selected the favorites node in the layout tree.")
        row.click()
        saveComment("Use a visible switch")
        XCTAssertTrue(row.isSelected, "The tree kept the same node selected.")
        XCTAssertEqual(item("design-issues").label, "Issues (2)")
        switchSegment("Interact", picker: "design-interaction")
        let old = String(describing: node.value)
        node.click()
        XCTAssertNotEqual(String(describing: node.value), old)
        item("design-node-open-book").click()
        XCTAssertTrue(item("design-node-chapter-one").waitForExistence(timeout: 5))
        XCTAssertTrue(item("design-screen-book").isSelected)
        item("design-node-edit-book").click()
        XCTAssertTrue(item("design-node-done").waitForExistence(timeout: 4))
        item("design-node-done").click()
        item("design-approve").click()
        XCTAssertEqual(item("design-approve").label, "Approved")
        app.terminate()
        openPlan()
        XCTAssertEqual(item("design-approve").label, "Approved")
        XCTAssertEqual(item("design-issues").label, "Issues (2)")
        item("design-issues").click()
        for note in ["Keep this label", "Use a visible switch"] {
            let saved = app.descendants(matching: .any).matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", note, note))
            XCTAssertTrue(saved.firstMatch.exists, note)
        }
    }

    func testDevicesAndSimulatorProgressAndApprovalMismatch() throws {
        try launch(twoVersions: true)
        var sizes: [CGSize] = []
        for device in ["Mac", "iPhone", "iPad", "iPhone Duo"] {
            menu("design-device", choose: device)
            let size = item("design-canvas-frame").frame.size
            XCTAssertFalse(sizes.contains(size), "\(device) used \(size)")
            sizes.append(size)
        }
        XCTAssertTrue(item("design-canvas-hinge").exists)
        menu("design-versions", choose: "v1 · Reading Library")
        switchSegment("Simulator", picker: "design-mode")
        XCTAssertTrue(item("design-tree-library").exists && item("design-issues").exists && item("design-approve").exists)
        item("design-simulator-device").click()
        XCTAssertFalse(app.menuItems["Mac"].exists || app.menuItems["iPhone Duo"].exists)
        app.typeKey(.escape, modifierFlags: [])
        app.buttons["Boot Fixture iPhone"].click()
        let card = item("coding-plan-document")
        for status in ["Booting Fixture iPhone…", "Installing player…", "Loading v1 in Simulator…", "Simulator: Viewing v1"] {
            XCTAssertTrue(card.staticTexts[status].firstMatch.waitForExistence(timeout: 12), status)
            XCTAssertTrue(item("open-design-studio").isEnabled && item("coding-plan-implement").isEnabled)
        }
        menu("design-versions", choose: "v2 · Reading Library")
        item("design-approve").click()
        XCTAssertTrue(app.staticTexts["Simulator is showing v1. Approve v2 anyway?"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["Approve"].firstMatch.click()
        XCTAssertEqual(item("design-approve").label, "Approved")
        switchSegment("Quick", picker: "design-mode")
        XCTAssertTrue(item("design-canvas-hinge").waitForExistence(timeout: 4))
    }

    func testPlatformPickerSheetFromCardAndEmptyStudioAndCancel() throws {
        try configureApp(extraEnvironment: ["RXCODE_DESIGN_EMPTY_PLAN": "1"])
        launchAndOpenPlanThread()

        let cardDraft = item("coding-plan-draft-design")
        XCTAssertTrue(cardDraft.waitForExistence(timeout: 8))
        XCTAssertEqual(cardDraft.label, "Choose Platform")
        cardDraft.click()

        let picker = item("design-platform-picker")
        XCTAssertTrue(picker.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(item("design-platform-iOS").exists)
        XCTAssertTrue(item("design-platform-macOS").exists)
        XCTAssertTrue(item("design-platform-web").exists)

        let confirm = item("design-platform-confirm")
        XCTAssertEqual(confirm.label, "Create Web Design")
        item("design-platform-iOS").click()
        XCTAssertEqual(confirm.label, "Create iOS Design")
        item("design-platform-macOS").click()
        XCTAssertEqual(confirm.label, "Create macOS Design")
        item("design-platform-web").click()
        XCTAssertEqual(confirm.label, "Create Web Design")

        // Cancelling the sheet leaves the plan untouched without starting a run.
        item("design-platform-cancel").click()
        XCTAssertFalse(picker.waitForExistence(timeout: 2))
        XCTAssertEqual(cardDraft.label, "Choose Platform")

        // Opening the empty Design Studio routes both first-time creation actions through the same picker sheet.
        item("open-design-studio").click()
        let draftButton = item("design-draft-with-agent")
        let scratchButton = item("design-start-from-scratch")
        XCTAssertTrue(draftButton.waitForExistence(timeout: 10))
        XCTAssertTrue(scratchButton.exists)

        draftButton.click()
        XCTAssertTrue(picker.waitForExistence(timeout: 6))
        item("design-platform-cancel").click()
        XCTAssertFalse(picker.waitForExistence(timeout: 2))

        scratchButton.click()
        XCTAssertTrue(picker.waitForExistence(timeout: 6))
        item("design-platform-cancel").click()
        XCTAssertFalse(picker.waitForExistence(timeout: 2))
        XCTAssertTrue(draftButton.exists && scratchButton.exists)
    }

    func testWebDesignStudioShowsBrowserAndHidesSimulatorControls() throws {
        try configureApp(extraEnvironment: ["RXCODE_DESIGN_WEB_FIXTURE": "1"])
        launchAndOpenPlanThread()

        XCTAssertTrue(app.staticTexts["1 page"].firstMatch.waitForExistence(timeout: 8))
        item("open-design-studio").click()

        XCTAssertTrue(item("design-web-bar").waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertTrue(item("design-web-back").exists)
        XCTAssertTrue(item("design-web-forward").exists)
        XCTAssertTrue(item("design-web-reload").exists)
        XCTAssertTrue(item("design-web-path").exists)
        XCTAssertTrue(item("design-web-page-/").exists)
        XCTAssertTrue(item("design-versions").exists)
        XCTAssertTrue(item("design-approve").exists)

        // Web Design Studio must never expose iOS/Simulator or native canvas chrome.
        XCTAssertFalse(item("design-mode").exists)
        XCTAssertFalse(item("design-simulator-device").exists)
        XCTAssertFalse(item("design-device").exists)
        XCTAssertFalse(item("design-canvas-bar").exists)

        // Wait for the live Next.js preview WKWebView to finish building and mount.
        XCTAssertTrue(item("design-web-view").waitForExistence(timeout: 75), "Web preview WKWebView did not appear.")
        XCTAssertTrue(item("tool-calls-toggle").exists)
        item("tool-calls-toggle").click()
        XCTAssertEqual(item("tool-calls-toggle").value as? String, "Expanded")
        let preview = item("design-web-view")
        let title = preview.descendants(matching: .any).matching(NSPredicate(format: "label == %@ OR value == %@", "Untitled Web Design", "Untitled Web Design")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        title.doubleClick()
        title.rightClick()
        app.menuItems["Refine…"].click()
        XCTAssertTrue(item("design-comment-text").waitForExistence(timeout: 4))
        let screenshot = XCTAttachment(screenshot: app.windows.containing(.any, identifier: "design-web-bar").firstMatch.screenshot())
        screenshot.name = "Design Studio refinement"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        saveComment("Keep this heading")
        XCTAssertEqual(item("design-approve").label, "Approve v1")
        item("design-approve").click()
        XCTAssertEqual(item("design-approve").label, "Approved")
    }
}
