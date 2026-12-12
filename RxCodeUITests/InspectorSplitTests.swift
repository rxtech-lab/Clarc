import AppKit
import XCTest

@MainActor
final class InspectorSplitTests: XCTestCase {
    // The sandboxed UI test runner needs the Git executable behind Apple's xcrun shim.
    var gitExecutableURL: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["RXCODE_TEST_GIT"] ?? "/usr/bin/git")
    }

    func launchInspector(
        project: URL? = nil,
        width: Int = 600,
        additionalProjects: [URL] = [],
        composerFixture: Bool = false
    ) throws -> XCUIApplication {
        continueAfterFailure = false
        let workspace = "inspector-split-ui-test"
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in
            app.terminate()
            try? FileManager.default.removeItem(at: support)
        }
        let date = ISO8601DateFormatter().string(from: .now)
        let registry: [String: Any] = [
            "activeWorkspaceID": workspace,
            "workspaces": [["id": workspace, "name": "Inspector Test", "createdAt": date, "updatedAt": date]],
        ]
        try JSONSerialization.data(withJSONObject: registry).write(to: support.appendingPathComponent("workspaces.json"))

        if let project {
            let workspaceDirectory = support.appending(path: "workspaces/\(workspace)")
            try FileManager.default.createDirectory(at: workspaceDirectory, withIntermediateDirectories: true)
            var projects: [[String: Any]] = [["id": UUID().uuidString, "name": "Branch Test", "path": project.path]]
                + additionalProjects.map { ["id": UUID().uuidString, "name": $0.lastPathComponent, "path": $0.path] }
            if composerFixture {
                projects[0]["lastAgentProvider"] = "claudeCode"
                projects[0]["lastModel"] = "opus"
                projects[0]["effortsByModel"] = ["claudeCode:opus": "high"]
                let client: [String: Any] = [
                    "id": "sample", "displayName": "Sample ACP", "enabled": true,
                    "launch": ["binary": ["path": "/usr/bin/true", "args": [], "env": [:]]],
                    "models": ["Expert", "Basic"], "extraArgs": [], "extraEnv": [:],
                    "thinkingLevelsByModel": [
                        "Expert": [["id": "quick", "displayName": "Quick"], ["id": "deep", "displayName": "Deep"]],
                        "Basic": []
                    ]
                ]
                try JSONSerialization.data(withJSONObject: [client])
                    .write(to: workspaceDirectory.appendingPathComponent("acp_clients.json"))
            }
            try JSONSerialization.data(withJSONObject: projects).write(to: workspaceDirectory.appending(path: "projects.json"))
        }
        // These local window checks do not need background services or notification prompts.
        app.launchEnvironment = ["RXCODE_APP_SUPPORT_DIR": support.path, "RXCODE_UI_TESTING": "1", "RXCODE_UNIT_TESTING": "1"]
        app.launchArguments = [
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-ApplePersistenceIgnoreState", "YES", "-com.apple.TipKit.HideAllTips", "1",
            "-workspace.\(workspace).rightInspectorLayout", "",
            "-workspace.\(workspace).onboardingCompleted", "YES", "-showMenuBarExtra", "NO", "-SUEnableAutomaticChecks", "NO",
            "-workspace.\(workspace).showRightSidebar", "YES", "-workspace.\(workspace).rightInspectorWidth", String(width),
        ]
        if composerFixture {
            // SDK thinking levels are available without an installed or signed-in CLI.
            app.launchEnvironment["RXCODE_UI_TEST_COMPOSER_CATALOG"] = """
            {"models":[{"slug":"gpt-6.3-astra","service_tiers":[{"id":"priority"}],
            "supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"},{"effort":"high"},{"effort":"ultra"}]}]}
            """
            app.launchArguments += [
                "-UseAgentSDK", "YES",
                "-workspace.\(workspace).selectedAgentProvider", "claudeCode",
                "-workspace.\(workspace).selectedModel", "opus",
            ]
        }
        app.launch()
        app.activate()

        let panes = app.descendants(matching: .any).matching(identifier: "inspector-pane")
        XCTAssertTrue(panes.firstMatch.waitForExistence(timeout: 30))
        let whatsNew = app.sheets.containing(.button, identifier: "xmark").firstMatch
        if whatsNew.waitForExistence(timeout: 2) {
            whatsNew.buttons["xmark"].click()
            XCTAssertTrue(whatsNew.waitForNonExistence(timeout: 5))
        }
        return app
    }

    func testModelAndThinkingStayVisibleWhenInspectorNarrowsTheComposer() throws {
        let project = FileManager.default.temporaryDirectory.appending(path: "Composer-\(UUID())")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }

        let branch = "feature/responsive-settings-for-the-chat-composer"
        for arguments in [["init", "-b", branch], ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.test",
                                                   "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "Fixture"]] {
            let git = Process()
            git.executableURL = gitExecutableURL
            git.currentDirectoryURL = project
            git.arguments = arguments
            try git.run()
            git.waitUntilExit()
            XCTAssertEqual(git.terminationStatus, 0)
        }

        let app = try launchInspector(project: project, composerFixture: true)
        let window = app.windows.firstMatch
        let input = app.textViews["chat-input-text-view"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.click()
        app.typeText("Draft message")

        let send = app.buttons["chat-send-button"]
        func control(_ id: String) -> XCUIElement {
            app.descendants(matching: .any).matching(identifier: id).firstMatch
        }

        let permissions = control("permission-mode-menu")
        let model = control("provider-model-menu")
        let slider = control("composer-effort-slider")
        let chooseModel = control("composer-choose-model")

        func capture(_ element: XCUIElement, _ name: String) {
            guard ProcessInfo.processInfo.environment["RXCODE_COMPOSER_SCREENSHOTS"] == "1" else { return }
            // Capture the display hosting the composer, including the separate popover window.
            let frame = element.elementType == .window ? window.frame : element.frame.union(model.frame)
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
            let screenshot = XCTAttachment(image: NSImage(cgImage: crop, size: frame.size))
            screenshot.name = name
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }

        func verifyComposerAndCapture(_ name: String) {
            XCTAssertTrue(model.waitForExistence(timeout: 10))
            XCTAssertFalse(control("effort-menu").exists)
            capture(window, name)

            for element in [model, send] {
                XCTAssertTrue(element.isHittable, "\(element)")
                XCTAssertGreaterThanOrEqual(element.frame.minX, input.frame.minX - 2)
                XCTAssertLessThanOrEqual(element.frame.maxX, input.frame.maxX + 2)
            }
            XCTAssertLessThan(model.frame.maxX, send.frame.minX)
            // The permission menu lives in the context footer docked under the input.
            let footer = control("composer-context-footer")
            XCTAssertTrue(permissions.isHittable)
            XCTAssertTrue(footer.frame.contains(permissions.frame))
            XCTAssertGreaterThan(permissions.frame.minY, input.frame.maxY)
            XCTAssertEqual(input.value as? String, "Draft message")
        }

        verifyComposerAndCapture("Compact Composer")
        XCTAssertLessThan(send.frame.maxX, control("inspector-pane").frame.minX)
        let compactWidth = input.frame.width

        func expectSelection(_ text: String) {
            let matches = NSPredicate(format: "value CONTAINS[c] %@", text)
            wait(for: [XCTNSPredicateExpectation(predicate: matches, object: model)], timeout: 5)
        }
        expectSelection("High")
        model.click()
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        capture(app.popovers.firstMatch, "High")
        let center = slider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.click(forDuration: 0.2, thenDragTo: slider.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)))
        expectSelection("Max")
        capture(app.popovers.firstMatch, "Thinking level")
        slider.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5)).click()
        expectSelection("Low")
        app.typeKey(.rightArrow, modifierFlags: [])
        expectSelection("Medium")

        chooseModel.click()
        let sonnet = control("composer-model-claudeCode:sonnet")
        XCTAssertTrue(sonnet.waitForExistence(timeout: 5))
        capture(app.popovers.firstMatch, "Select model")
        sonnet.click()
        expectSelection("Sonnet")
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        chooseModel.click()
        control("composer-model-claudeCode:opus").click()
        expectSelection("Medium")
        control("composer-effort-reset").click()
        expectSelection("Agent default")
        chooseModel.click()
        let list = app.popovers.firstMatch.scrollViews.firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        list.scroll(byDeltaX: 0, deltaY: -600)
        let codex = control("composer-model-codex:gpt-6.3-astra")
        XCTAssertTrue(codex.waitForExistence(timeout: 5))
        codex.click()
        let fast = control("composer-fast-mode")
        XCTAssertTrue(fast.waitForExistence(timeout: 5))
        slider.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).click()
        expectSelection("Ultra")
        fast.click()
        expectSelection("Fast")
        expectSelection("Ultra")
        capture(app.popovers.firstMatch, "Codex Fast")
        fast.click()
        expectSelection("Ultra")
        XCTAssertFalse((model.value as? String ?? "").contains("Fast"))
        chooseModel.click()
        let expert = control("composer-model-acp:sample::Expert")
        XCTAssertTrue(expert.waitForExistence(timeout: 5))
        expert.click()
        expectSelection("Expert")
        XCTAssertFalse(fast.exists)
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        slider.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5)).click()
        expectSelection("Quick")
        capture(app.popovers.firstMatch, "ACP Quick")
        app.typeKey(.rightArrow, modifierFlags: [])
        expectSelection("Deep")
        capture(app.popovers.firstMatch, "ACP Deep")
        chooseModel.click()
        control("composer-model-acp:sample::Basic").click()
        expectSelection("Basic")
        XCTAssertTrue(slider.waitForNonExistence(timeout: 5))
        model.click()
        XCTAssertTrue(expert.waitForExistence(timeout: 5))
        XCTAssertFalse(slider.exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(expert.waitForNonExistence(timeout: 5))

        app.buttons["Hide inspector"].click()
        let expanded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in input.frame.width > compactWidth },
                                                 object: input)
        wait(for: [expanded], timeout: 5)
        verifyComposerAndCapture("Expanded Composer")

        let branchMenu = control("thread-branch-menu")
        XCTAssertTrue(branchMenu.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(branchMenu.frame.minY, input.frame.maxY)
        XCTAssertLessThan(branchMenu.frame.maxX, permissions.frame.minX)
    }

    func testDeniedProjectRecoversToItsDetachedCheckoutWithoutOfferingInitialization() throws {
        let fm = FileManager.default
        let project = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: project, withIntermediateDirectories: false)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: project.path)
            try? fm.removeItem(at: project)
        }
        for arguments in [["init", "-b", "main"], ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.test",
            "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "Fixture"], ["checkout", "--detach", "HEAD"]] {
            let git = Process()
            git.executableURL = gitExecutableURL
            git.arguments = ["-C", project.path] + arguments
            try git.run()
            git.waitUntilExit()
            XCTAssertEqual(git.terminationStatus, 0)
        }
        try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: project.path)
        let app = try launchInspector(project: project)
        let unavailable = app.buttons["Status unavailable"]
        XCTAssertTrue(unavailable.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Initialize Git"].exists)
        unavailable.click()
        XCTAssertTrue(app.sheets.buttons["Choose Folder…"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.sheets.buttons["Initialize Git"].exists)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: project.path)
        XCTAssertTrue(app.sheets.textFields["Filter branches"].waitForExistence(timeout: 15))
        app.sheets.buttons["Close"].click()
        let branch = app.buttons["sidebar-git-branches"]
        XCTAssertTrue(branch.waitForExistence(timeout: 5))
        XCTAssertTrue(branch.label.hasPrefix("Detached at "))
        XCTAssertFalse(app.buttons["Initialize Git"].exists)
    }

    func testSidebarGitChangesCanReturnToTools() throws {
        continueAfterFailure = false
        let project = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: project) }

        let gitDirectory = project.appending(path: ".git")
        for directory in ["objects", "refs"] {
            try FileManager.default.createDirectory(at: gitDirectory.appending(path: directory), withIntermediateDirectories: true)
        }
        try "ref: refs/heads/main\n".write(to: gitDirectory.appending(path: "HEAD"), atomically: true, encoding: .utf8)

        let app = try launchInspector(project: project, width: 420)
        let changes = app.buttons["sidebar-git-changes"]
        XCTAssertTrue(changes.waitForExistence(timeout: 10))
        changes.click()

        let changesTab = app.buttons["inspector-tab-changes"]
        XCTAssertTrue(changesTab.wait(for: \.isSelected, toEqual: true, timeout: 5))
        assertInspectorNavigationIsVisible(in: app)
        openInspectorTab("run", in: app)

        let run = app.descendants(matching: .any).matching(identifier: "inspector-tab-run").firstMatch
        XCTAssertTrue(run.wait(for: \.isSelected, toEqual: true, timeout: 5))
    }

    func testLocalChangesPreviewsAmendFilesAndReportsStaging() throws {
        continueAfterFailure = false
        let project = FileManager.default.temporaryDirectory.appendingPathComponent("GitChanges-\(UUID())")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }

        func git(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = gitExecutableURL
            process.currentDirectoryURL = project
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " "))")
        }

        try git(["init", "-q", "-b", "main"])
        try Data("original\n".utf8).write(to: project.appending(path: "original.txt"))
        try Data("pending.txt filter=hold-stage\n".utf8).write(to: project.appending(path: ".gitattributes"))
        try git(["add", "."])
        try git(["config", "user.name", "Test"])
        try git(["config", "user.email", "test@example.com"])
        try git(["config", "commit.gpgsign", "false"])
        try git(["commit", "-qm", "Original"])
        // Hold git add until the progress overlay is visible, with a timeout if the test stops.
        try git(["config", "filter.hold-stage.clean", "for i in 1 2 3 4 5 6 7 8 9 10; do test -f .git/hold-stage || break; sleep 1; done; cat"])

        let app = try launchInspector(project: project, width: 420)
        let openGit = app.buttons["sidebar-git-window"]
        XCTAssertTrue(openGit.waitForExistence(timeout: 10))
        openGit.click()
        let localChanges = app.staticTexts["Local Changes"].firstMatch
        XCTAssertTrue(localChanges.waitForExistence(timeout: 10))
        localChanges.click()
        let window = app.windows.containing(.checkBox, identifier: "Amend").firstMatch
        let amend = window.checkBoxes["Amend"]
        XCTAssertTrue(amend.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        amend.click()

        func row(_ id: String, in scope: XCUIElement) -> XCUIElement {
            scope.descendants(matching: .any).matching(identifier: id).firstMatch
        }
        let staged = row("git-staged-files", in: window)
        let unstaged = row("git-unstaged-files", in: window)
        XCTAssertTrue(row("git-commit-file-original.txt", in: staged).waitForExistence(timeout: 10))

        let gate = project.appending(path: ".git/hold-stage")
        try Data().write(to: gate)
        try Data("pending\n".utf8).write(to: project.appending(path: "pending.txt"))
        XCTAssertTrue(row("git-file-pending.txt", in: unstaged).waitForExistence(timeout: 10))
        window.buttons["Stage All"].click()
        XCTAssertTrue(window.staticTexts["Staging pending.txt…"].waitForExistence(timeout: 5))
        try FileManager.default.removeItem(at: gate)
        XCTAssertTrue(row("git-file-pending.txt", in: staged).waitForExistence(timeout: 10))
        XCTAssertTrue(row("git-file-pending.txt", in: unstaged).waitForNonExistence(timeout: 5))

        window.buttons["Unstage All"].click()
        XCTAssertTrue(row("git-file-pending.txt", in: unstaged).waitForExistence(timeout: 10))
        amend.click()
        XCTAssertTrue(row("git-commit-file-original.txt", in: window).waitForNonExistence(timeout: 5))

        window.buttons["Stage All"].click()
        XCTAssertTrue(row("git-file-pending.txt", in: staged).waitForExistence(timeout: 10))
        amend.click()
        let openAmend = window.buttons["Amend Commit…"]
        XCTAssertTrue(openAmend.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        openAmend.click()
        let sheet = window.sheets.firstMatch
        XCTAssertTrue(row("git-commit-file-original.txt", in: sheet).waitForExistence(timeout: 5))
        XCTAssertTrue(row("git-file-pending.txt", in: sheet).exists)
        let draft = try XCTUnwrap(sheet.textViews.firstMatch.value as? String)
        let modelPicker = sheet.popUpButtons["git-commit-model"]
        modelPicker.click()
        XCTAssertTrue(app.menuItems["GPT 5.4"].exists)
        app.menuItems["Haiku"].click()
        XCTAssertEqual(sheet.textViews.firstMatch.value as? String, draft)
        sheet.buttons["Cancel"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        openAmend.click()
        XCTAssertTrue(modelPicker.waitForExistence(timeout: 5))
        XCTAssertEqual(modelPicker.value as? String, "Haiku")
        modelPicker.click()
        app.menuItems["Settings Default"].click()
        sheet.buttons["Amend"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10))
        try git(["cat-file", "-e", "HEAD:pending.txt"])
    }

    func testGitSelectAllUsesOnlyTheFocusedFilePane() throws {
        continueAfterFailure = false
        let project = FileManager.default.temporaryDirectory.appendingPathComponent("GitSelectAll-\(UUID())")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }
        func git(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = gitExecutableURL
            process.currentDirectoryURL = project
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        try git(["init", "-q", "-b", "main"])
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                 "commit", "--allow-empty", "-qm", "Initial"])
        try git(["branch", "topic"])
        for path in ["stage-one", "stage-two", "unstage-one", "unstage-two"] {
            try Data("changed\n".utf8).write(to: project.appending(path: path))
        }
        try git(["add", "stage-one", "stage-two"])

        let app = try launchInspector(project: project)
        let openGit = app.buttons["sidebar-git-window"]
        XCTAssertTrue(openGit.waitForExistence(timeout: 10))
        openGit.click()
        let topic = app.descendants(matching: .any).matching(identifier: "git-branch-topic").firstMatch
        XCTAssertTrue(topic.waitForExistence(timeout: 10))
        topic.click()
        app.typeKey("a", modifierFlags: .command)
        let window = app.windows.containing(.checkBox, identifier: "Amend").firstMatch
        XCTAssertTrue(window.buttons["Stage"].waitForExistence(timeout: 5))
        XCTAssertTrue(window.buttons["Unstage All"].exists)

        let staged = window.descendants(matching: .any).matching(identifier: "git-staged-files").firstMatch
        staged.descendants(matching: .any).matching(identifier: "git-file-stage-one").firstMatch.click()
        app.typeKey("a", modifierFlags: .command)
        XCTAssertTrue(window.buttons["Stage All"].waitForExistence(timeout: 5))
        window.buttons["Unstage"].click()
        XCTAssertTrue(staged.descendants(matching: .any).matching(identifier: "git-file-stage-two").firstMatch
            .waitForNonExistence(timeout: 10))

        let unstaged = window.descendants(matching: .any).matching(identifier: "git-unstaged-files").firstMatch
        unstaged.descendants(matching: .any).matching(identifier: "git-file-unstage-one").firstMatch.click()
        app.typeKey("a", modifierFlags: .command)
        window.buttons["Stage"].click()
        XCTAssertTrue(staged.descendants(matching: .any).matching(identifier: "git-file-unstage-two").firstMatch
            .waitForExistence(timeout: 10))
        XCTAssertTrue(staged.descendants(matching: .any).matching(identifier: "git-file-stage-two").firstMatch.exists)
    }

    func testGitShowsMainWorktreeOnlyFromLinkedWorktree() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "GitWorktreeNavigation-\(UUID())")
        let project = directory.appending(path: "Project")
        let linked = directory.appending(path: "Linked")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        for arguments in [
            ["init", "-q", "-b", "main"],
            ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
             "commit", "--allow-empty", "-qm", "Initial"],
            ["worktree", "add", "-b", "linked", linked.path],
        ] {
            let process = Process()
            process.executableURL = gitExecutableURL
            process.currentDirectoryURL = project
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }

        let app = try launchInspector(project: project)
        let openGit = app.buttons["sidebar-git-window"]
        XCTAssertTrue(openGit.waitForExistence(timeout: 10))
        openGit.click()

        func row(_ id: String) -> XCUIElement {
            app.descendants(matching: .any).matching(identifier: id).firstMatch
        }
        let mainRow = row("git-main-worktree")
        let linkedRow = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@", "git-worktree-", "/Linked"
        )).firstMatch
        XCTAssertTrue(linkedRow.waitForExistence(timeout: 10))
        XCTAssertFalse(mainRow.exists)

        linkedRow.doubleClick()
        XCTAssertTrue(mainRow.waitForExistence(timeout: 10))
        mainRow.doubleClick()
        XCTAssertTrue(mainRow.waitForNonExistence(timeout: 10))
        XCTAssertTrue(linkedRow.exists)
    }

    func testLocalChangesCanIgnoreAFolderAndAFile() throws {
        let project = FileManager.default.temporaryDirectory.appendingPathComponent("GitIgnore-\(UUID())")
        let folder = project.appendingPathComponent("Scratch")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }

        for arguments in [
            ["init", "-q", "-b", "main"],
            ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
             "commit", "--allow-empty", "-qm", "Initial"],
        ] {
            let process = Process()
            process.executableURL = gitExecutableURL
            process.currentDirectoryURL = project
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        try Data().write(to: folder.appendingPathComponent("cache.tmp"))
        try Data().write(to: project.appendingPathComponent("draft.txt"))

        let app = try launchInspector(project: project)
        let openGit = app.buttons["sidebar-git-window"]
        XCTAssertTrue(openGit.waitForExistence(timeout: 10))
        openGit.click()
        let localChanges = app.staticTexts["Local Changes"].firstMatch
        XCTAssertTrue(localChanges.waitForExistence(timeout: 10))
        localChanges.click()
        let window = app.windows.containing(.checkBox, identifier: "Amend").firstMatch
        let sheet = window.sheets.firstMatch
        let editor = sheet.textViews["git-ignore-patterns"]
        let save = sheet.buttons["git-ignore-save"]
        let ignore = project.appendingPathComponent(".gitignore")
        for (name, pattern, ignoredPath) in [("Scratch", "/Scratch/", "Scratch/cache.tmp"), ("draft.txt", "/draft.txt", "draft.txt")] {
            let row = window.staticTexts[name].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            row.rightClick()
            app.menuItems["Add to .gitignore…"].click()
            XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 10))
            XCTAssertTrue((editor.value as? String)?.contains(pattern) == true)
            save.click()
            XCTAssertTrue(sheet.staticTexts[ignoredPath].waitForExistence(timeout: 10))
            XCTAssertTrue(try String(contentsOf: ignore, encoding: .utf8).contains(pattern))
            let close = sheet.buttons["Close"]
            XCTAssertTrue(close.wait(for: \.isEnabled, toEqual: true, timeout: 10))
            close.click()
            XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        }
    }

    func testInspectorToolbarShortcutsKeepTheSameSidebarLayout() throws {
        let app = try launchInspector(width: 420)
        let toggle = app.buttons["toggle-inspector-button"]
        let panel = app.descendants(matching: .any).matching(identifier: "inspector-pane").firstMatch
        let tools = app.buttons["inspector-new-tab"]

        for (shortcut, tool) in [("open-terminal-button", "terminal"), ("open-views-button", "views")] {
            toggle.click()
            XCTAssertTrue(panel.waitForNonExistence(timeout: 5))
            app.buttons[shortcut].click()
            let selected = app.buttons["inspector-tab-\(tool)"]
            XCTAssertTrue(selected.wait(for: \.isSelected, toEqual: true, timeout: 5))
            assertInspectorNavigationIsVisible(in: app)
            let shortcutFrame = panel.frame
            let shortcutToolsFrame = tools.frame

            toggle.click()
            XCTAssertTrue(panel.waitForNonExistence(timeout: 5))
            toggle.click()
            XCTAssertTrue(selected.wait(for: \.isSelected, toEqual: true, timeout: 5))
            assertInspectorNavigationIsVisible(in: app)
            XCTAssertEqual(panel.frame, shortcutFrame)
            XCTAssertEqual(tools.frame, shortcutToolsFrame)
        }
    }

    func testNewTabPageOpensToolsBesideTheFixedChangesTab() throws {
        let project = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }
        let app = try launchInspector(project: project, width: 560)
        let window = app.windows.firstMatch

        XCTAssertTrue(app.buttons["inspector-tab-changes"].waitForExistence(timeout: 10))
        app.buttons["inspector-new-tab"].firstMatch.click()
        let launcher = app.descendants(matching: .any).matching(identifier: "inspector-launcher").firstMatch
        XCTAssertTrue(launcher.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["inspector-launcher-side-chat"].isEnabled, "Side chats need a main thread")
        let launcherShot = XCTAttachment(screenshot: window.screenshot())
        launcherShot.name = "inspector-new-tab"
        launcherShot.lifetime = .keepAlways
        add(launcherShot)

        app.buttons["inspector-launcher-terminal"].click()
        let terminal = app.buttons["inspector-tab-terminal"]
        XCTAssertTrue(terminal.wait(for: \.isSelected, toEqual: true, timeout: 5))
        openInspectorTab("browser", in: app)
        XCTAssertTrue(app.buttons["inspector-tab-browser"].wait(for: \.isSelected, toEqual: true, timeout: 5))
        let tabsShot = XCTAttachment(screenshot: window.screenshot())
        tabsShot.name = "inspector-tabs"
        tabsShot.lifetime = .keepAlways
        add(tabsShot)

        app.buttons["inspector-tab-changes"].click()
        XCTAssertTrue(app.buttons["inspector-tab-changes"].wait(for: \.isSelected, toEqual: true, timeout: 5))
    }

    /// Opens a New Tab and turns it into the launcher destination `name`.
    private func openInspectorTab(_ name: String, in app: XCUIApplication) {
        app.buttons["inspector-new-tab"].firstMatch.click()
        let card = app.buttons["inspector-launcher-\(name)"]
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        card.click()
    }

    private func assertInspectorNavigationIsVisible(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let tools = app.buttons["inspector-new-tab"].firstMatch
        let panel = app.descendants(matching: .any).matching(identifier: "inspector-pane").firstMatch
        XCTAssertGreaterThanOrEqual(tools.frame.minY, app.toolbars.firstMatch.frame.maxY, file: file, line: line)
        XCTAssertEqual(panel.frame.maxX, app.windows.firstMatch.frame.maxX, accuracy: 1, file: file, line: line)
        XCTAssertTrue(tools.isHittable, file: file, line: line)
    }

    func testSidebarBranchesDismissWithTheInspectorShownAndHidden() throws {
        let project = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }

        let app = try launchInspector(project: project)
        let setup = app.buttons["Set up Git…"]
        XCTAssertTrue(setup.waitForExistence(timeout: 10))
        setup.click()
        let sheet = app.sheets.containing(.textField, identifier: "Filter branches").firstMatch
        app.sheets.buttons["Initialize Git"].click()
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        sheet.buttons["Close"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))

        let run = app.descendants(matching: .any).matching(identifier: "inspector-tab-changes").firstMatch
        XCTAssertTrue(run.wait(for: \.isSelected, toEqual: true, timeout: 5))

        let branches = app.buttons["sidebar-git-branches"]
        XCTAssertTrue(branches.waitForExistence(timeout: 10))
        branches.click()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        sheet.buttons["Close"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertTrue(run.isSelected)

        app.buttons["toggle-inspector-button"].click()
        let panel = app.descendants(matching: .any).matching(identifier: "inspector-pane").firstMatch
        XCTAssertTrue(panel.waitForNonExistence(timeout: 5))
        branches.click()
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertFalse(panel.exists)
        XCTAssertTrue(branches.isHittable)
    }

    func testDragEachTabIntoASplitAndBackToTheTabBar() throws {
        let app = try launchInspector()
        let panes = app.descendants(matching: .any).matching(identifier: "inspector-pane")
        let center = CGVector(dx: 0.5, dy: 0.5)
        for name in ["preview", "browser", "run"] { openInspectorTab(name, in: app) }
        for (index, mode) in ["preview", "run", "changes", "browser"].enumerated() {
            let tab = app.buttons["inspector-tab-\(mode)"]
            let companion = app.buttons[mode == "browser" ? "inspector-tab-preview" : "inspector-tab-browser"]
            companion.click()
            XCTAssertTrue(companion.wait(for: \.isSelected, toEqual: true, timeout: 5))
            let above = index.isMultiple(of: 2)
            let target = panes.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: above ? 0.4 : 0.8))
            tab.coordinate(withNormalizedOffset: center)
                .click(forDuration: 0.2, thenDragTo: target, withVelocity: .slow, thenHoldForDuration: 0.3)

            let secondPane = panes.element(boundBy: 1)
            XCTAssertTrue(secondPane.waitForExistence(timeout: 5), "Splitting \(mode)")
            XCTAssertEqual(tab.frame.midY < companion.frame.midY, above)
            tab.coordinate(withNormalizedOffset: center)
                .click(forDuration: 0.2, thenDragTo: companion.coordinate(withNormalizedOffset: center),
                       withVelocity: .slow, thenHoldForDuration: 0.3)
            XCTAssertTrue(secondPane.waitForNonExistence(timeout: 5), "Rejoining \(mode)")
            XCTAssertEqual(tab.frame.midY, companion.frame.midY, accuracy: 1)
        }
    }
}
