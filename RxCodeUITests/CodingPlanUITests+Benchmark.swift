import XCTest

extension CodingPlanUITests {
    func initializeBenchmarkProject(at repo: URL) throws {
        for args in [["init", "-q", "-b", "main"],
                     ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                      "commit", "--allow-empty", "-qm", "Benchmark base"]] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RXCODE_TEST_GIT"] ?? "/usr/bin/git")
            process.currentDirectoryURL = repo
            process.arguments = args
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
    }

    func testBenchmarkMode() throws {
        try launchFixture(benchmark: true)
        let menu = control("composer-add-menu")
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.click()
        let benchmark = control("composer-benchmark-mode")
        XCTAssertTrue(benchmark.waitForExistence(timeout: 5))
        benchmark.click()
        let run = control("benchmark-run")
        XCTAssertTrue(run.waitForExistence(timeout: 8))
        XCTAssertFalse(run.isEnabled)
        let prompt = control("benchmark-prompt")
        prompt.click()
        enterText("How should we back up settings?", in: prompt)
        XCTAssertFalse(run.isEnabled)
        let search = control("benchmark-search")
        search.click()
        enterText("Fixture Client")
        let alternate = control("benchmark-choice-acp:plan-fixture::alternate-model")
        XCTAssertTrue(alternate.waitForExistence(timeout: 5))
        alternate.click()
        XCTAssertTrue(run.isEnabled)
        run.click()
        let compare = control("benchmark-compare")
        XCTAssertTrue(compare.waitForExistence(timeout: 20))
        XCTAssertTrue(text("Local snapshots", in: app).waitForExistence(timeout: 25))
        let picker = control("benchmark-picker")
        if picker.exists { picker.click() }
        let other = control("benchmark-chat-plan-fixture::alternate-model")
        XCTAssertTrue(other.waitForExistence(timeout: 8))
        other.click()
        XCTAssertTrue(text("Versioned export", in: app).waitForExistence(timeout: 15))
        XCTAssertFalse(text("Local snapshots", in: app).exists)
        if picker.exists { picker.click() }
        control("benchmark-chat-plan-fixture::fixture-model").click()
        XCTAssertTrue(text("Local snapshots", in: app).waitForExistence(timeout: 15))
        compare.click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(text("Local snapshots", in: sheet).waitForExistence(timeout: 8))
        XCTAssertTrue(text("Versioned export", in: sheet).waitForExistence(timeout: 8))
        XCTAssertTrue(text("settings.md", in: sheet).waitForExistence(timeout: 8))
        control("benchmark-done").click()
        XCTAssertTrue(compare.waitForExistence(timeout: 8))
    }
}
