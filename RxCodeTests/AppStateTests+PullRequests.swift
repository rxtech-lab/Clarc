import XCTest
import RxCodeChatKit
import RxCodeCore
@testable import RxCode

extension AppStateTests {
    // MARK: - Pull request content

    func testParsePullRequestContentNormalizesConventionalTitle() {
        let raw = """
        Fix: Enhance parallel API calls and improve startup warmup and Autopilot API handling.

        Updates the branch behavior.
        """

        let result = AppState.parsePullRequestContent(raw, branch: "context-menu")

        XCTAssertEqual(
            result.title,
            "fix: enhance parallel API calls and improve startup warmup and Autopilot API handling"
        )
        XCTAssertEqual(result.body, "Updates the branch behavior.")
    }

    func testParsePullRequestContentNormalizesScopedConventionalTitle() {
        let raw = """
        Title: Feat(Autopilot): Add docs search!

        Adds the docs search flow.
        """

        let result = AppState.parsePullRequestContent(raw, branch: "context-menu")

        XCTAssertEqual(result.title, "feat(autopilot): add docs search")
        XCTAssertEqual(result.body, "Adds the docs search flow.")
    }

    func testIsConventionalCommitTitleAcceptsValidTitles() {
        XCTAssertTrue(AppState.isConventionalCommitTitle("fix: correct the crash"))
        XCTAssertTrue(AppState.isConventionalCommitTitle("feat(autopilot): add docs search"))
        XCTAssertTrue(AppState.isConventionalCommitTitle("docs: update readme"))
        XCTAssertTrue(AppState.isConventionalCommitTitle("feat!: drop legacy api"))
        XCTAssertTrue(AppState.isConventionalCommitTitle("refactor(core)!: restructure store"))
    }

    func testIsConventionalCommitTitleRejectsInvalidTitles() {
        // Type not on the allowed list.
        XCTAssertFalse(AppState.isConventionalCommitTitle("feature: add docs search"))
        XCTAssertFalse(AppState.isConventionalCommitTitle("update: tweak things"))
        // No conventional prefix at all.
        XCTAssertFalse(AppState.isConventionalCommitTitle("Add a new docs search flow"))
        // Missing description after the colon.
        XCTAssertFalse(AppState.isConventionalCommitTitle("fix:"))
        XCTAssertFalse(AppState.isConventionalCommitTitle(""))
    }

    func testParsePullRequestContentTruncatesTitleToTwentyWords() {
        let raw = """
        feat: add one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty

        Body text.
        """

        let result = AppState.parsePullRequestContent(raw, branch: "context-menu")

        let wordCount = result.title.split(whereSeparator: { $0.isWhitespace }).count
        XCTAssertEqual(wordCount, AppState.maxPullRequestTitleWords)
        XCTAssertEqual(
            result.title,
            "feat: add one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen"
        )
        XCTAssertEqual(result.body, "Body text.")
    }

    func testParsePullRequestContentKeepsShortTitleUnchanged() {
        let raw = """
        fix: correct the crash on launch

        Body text.
        """

        let result = AppState.parsePullRequestContent(raw, branch: "context-menu")

        XCTAssertEqual(result.title, "fix: correct the crash on launch")
    }

    func testTruncatePullRequestTitleWordsStripsDanglingPunctuation() {
        // 21 words where the 20th word ends in a period; truncation must drop the
        // trailing punctuation left dangling at the cut.
        let title = "feat: add one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen. nineteen"

        let truncated = AppState.truncatePullRequestTitleWords(title)

        XCTAssertEqual(
            truncated,
            "feat: add one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen"
        )
        XCTAssertEqual(
            truncated.split(whereSeparator: { $0.isWhitespace }).count,
            AppState.maxPullRequestTitleWords
        )
    }
}
