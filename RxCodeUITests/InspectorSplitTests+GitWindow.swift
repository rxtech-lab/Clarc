import XCTest

extension InspectorSplitTests {
    func testGitWindowSwitchesProjectsInPlace() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appending(path: "First")
        let second = directory.appending(path: "Second Project With a Long Name That Exceeds the Toolbar Width")
        let folder = directory.appending(path: "Plain Folder")
        for project in [first, second, folder] {
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        }

        func initializeRepository(at project: URL, branch: String) throws {
            for arguments in [
                ["init", "-q", "-b", branch],
                ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                 "commit", "--allow-empty", "-qm", branch],
            ] {
                let process = Process()
                process.executableURL = gitExecutableURL
                process.currentDirectoryURL = project
                process.arguments = arguments
                try process.run()
                process.waitUntilExit()
                XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " "))")
            }
        }
        try initializeRepository(at: first, branch: "first-branch")
        let longBranch = "feature/second-project-with-a-long-branch-name-for-the-toolbar"
        try initializeRepository(at: second, branch: longBranch)

        let app = try launchInspector(project: first, additionalProjects: [second, folder])
        let toolbar = app.windows.firstMatch.toolbars.firstMatch
        let title = toolbar.descendants(matching: .any)["toolbar-navigation-title"].firstMatch
        let search = toolbar.buttons["toolbar-global-search"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertTrue(search.exists)
        XCTAssertLessThan(title.frame.minX - search.frame.maxX, 30)
        let openGit = app.buttons["sidebar-git-window"]
        XCTAssertTrue(openGit.waitForExistence(timeout: 10))
        openGit.click()

        func element(_ id: String) -> XCUIElement {
            app.descendants(matching: .any).matching(identifier: id).firstMatch
        }
        let picker = element("git-project-picker")
        let firstBranch = element("git-branch-first-branch")
        let secondBranch = element("git-branch-\(longBranch)")
        XCTAssertTrue(firstBranch.waitForExistence(timeout: 10))
        let gitWindow = app.windows.containing(.any, identifier: "git-project-picker").firstMatch
        if gitWindow.frame.width > 960 {
            let edge = gitWindow.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
                .withOffset(CGVector(dx: -1, dy: 0))
            edge.click(forDuration: 0.2, thenDragTo: edge.withOffset(CGVector(dx: 960 - gitWindow.frame.width, dy: 0)))
        }
        XCTAssertLessThanOrEqual(gitWindow.frame.width, 980)
        let branchTitle = element("git-current-branch")
        XCTAssertTrue(branchTitle.waitForExistence(timeout: 5))
        XCTAssertTrue(picker.exists)
        let shortPickerWidth = picker.frame.width
        let shortBranchWidth = branchTitle.frame.width
        let windowCount = app.windows.count

        func choose(_ project: String) {
            XCTAssertTrue(picker.waitForExistence(timeout: 5))
            picker.click()
            let option = app.menuItems[project]
            XCTAssertTrue(option.waitForExistence(timeout: 5))
            option.click()
        }
        choose(second.lastPathComponent)
        XCTAssertTrue(secondBranch.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(picker.frame.width, shortPickerWidth)
        XCTAssertGreaterThan(branchTitle.frame.width, shortBranchWidth)
        // Allow native toolbar control margins around the 240-point content cap.
        XCTAssertLessThanOrEqual(picker.frame.width, 280)
        XCTAssertLessThanOrEqual(branchTitle.frame.width, 260)
        XCTAssertFalse(firstBranch.exists)
        XCTAssertEqual(app.windows.count, windowCount)

        choose("Plain Folder")
        XCTAssertTrue(app.staticTexts["No Git repository"].waitForExistence(timeout: 10))
        XCTAssertFalse(secondBranch.exists)

        choose("Branch Test")
        XCTAssertTrue(firstBranch.waitForExistence(timeout: 10))
        XCTAssertEqual(app.windows.count, windowCount)
    }

    func testGitWindowBranchCheckoutAndRemoteDeletion() throws {
        let project = FileManager.default.temporaryDirectory.appending(path: "GitBranchActions-\(UUID())")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }
        @discardableResult func git(_ arguments: String...) throws -> String {
            let process = Process()
            process.executableURL = gitExecutableURL
            process.arguments = ["-C", project.path] + arguments
            let output = Pipe()
            process.standardOutput = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, arguments.joined(separator: " "))
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        }
        try git("init", "-b", "main")
        try git("config", "user.name", "Git UI Test")
        try git("config", "user.email", "test@example.com")
        try git("config", "commit.gpgsign", "false")
        try git("commit", "--allow-empty", "-m", "Initial commit")
        try git("init", "--bare", "-b", "main", ".git/server")
        try git("remote", "add", "origin", project.appending(path: ".git/server").path)
        try git("push", "-u", "origin", "main")
        try git("switch", "-c", "topic")
        try git("commit", "--allow-empty", "-m", "Incoming commit")
        try git("push", "-u", "origin", "topic:refs/heads/review")
        try git("-C", ".git/server", "update-ref", "refs/heads/main", "refs/heads/review")
        try git("switch", "main")

        let app = try launchInspector(project: project)
        let openGit = app.buttons["sidebar-git-window"]
        XCTAssertTrue(openGit.waitForExistence(timeout: 10))
        openGit.click()
        let main = app.descendants(matching: .any).matching(identifier: "git-branch-main").firstMatch
        let topic = app.descendants(matching: .any).matching(identifier: "git-branch-topic").firstMatch
        let incoming = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "0 ahead, 1 behind"), object: main)
        wait(for: [incoming], timeout: 15)
        topic.click()
        XCTAssertEqual(try git("branch", "--show-current"), "main")
        func switchTo(_ branch: String, using row: XCUIElement) {
            row.doubleClick()
            let head = project.appending(path: ".git/HEAD")
            let switched = NSPredicate { _, _ in (try? String(contentsOf: head, encoding: .utf8)) == "ref: refs/heads/\(branch)\n" }
            wait(for: [XCTNSPredicateExpectation(predicate: switched, object: nil)], timeout: 10)
        }
        switchTo("topic", using: topic)
        main.rightClick()
        let pull = app.menuItems["Pull (Fast-forward Only)"]
        XCTAssertTrue(pull.waitForExistence(timeout: 5))
        XCTAssertTrue(pull.isEnabled)
        let menu = app.menus.containing(.menuItem, identifier: "Pull (Fast-forward Only)").firstMatch
        let attachment = XCTAttachment(screenshot: menu.screenshot())
        attachment.name = "Local branch context menu"
        attachment.lifetime = .keepAlways
        add(attachment)
        pull.click()
        let updated = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "0 ahead, 0 behind"), object: main)
        wait(for: [updated], timeout: 15)
        XCTAssertEqual(try git("branch", "--show-current"), "topic")
        XCTAssertEqual(try git("rev-parse", "main"), try git("rev-parse", "origin/main"))
        switchTo("main", using: main)

        topic.rightClick()
        app.menuItems["Delete…"].click()
        let sheet = app.sheets.containing(.button, identifier: "Delete Local Branch").firstMatch
        let checkbox = sheet.checkBoxes["Also delete “origin/review” from the remote"]
        XCTAssertTrue(checkbox.waitForExistence(timeout: 5))
        XCTAssertEqual(checkbox.value as? Int, 0)
        checkbox.click()
        app.sheets.buttons["Delete Both Branches"].click()
        XCTAssertTrue(topic.waitForNonExistence(timeout: 10))
        XCTAssertEqual(try git("branch", "--list", "topic"), "")
        XCTAssertEqual(try git("-C", ".git/server", "branch", "--list", "review"), "")
    }
}
