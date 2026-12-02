import XCTest
@testable import RxCode

final class CodingPlanQueuedCommentTests: XCTestCase {
    func testLinesCoverTheSelectedSourceRange() {
        let markdown = "# Plan\n\n- First step\n- Second step\n\nLast line.\n"
        let source = markdown as NSString
        XCTAssertEqual(CodingPlanQueuedComment.lines(for: source.range(of: "First"), in: markdown), 3...3)
        XCTAssertEqual(CodingPlanQueuedComment.lines(for: source.range(of: "Second step\n\nLast"), in: markdown), 4...6)
        XCTAssertEqual(CodingPlanQueuedComment.lines(for: source.range(of: "Second step\n"), in: markdown), 4...4)
        XCTAssertNil(CodingPlanQueuedComment.lines(for: nil, in: markdown))
        XCTAssertNil(CodingPlanQueuedComment.lines(for: NSRange(location: 200, length: 2), in: markdown))
    }

    func testMessageQuotesEachCommentBeforeTheDraft() {
        let first = CodingPlanQueuedComment(quote: "Use a file.", lines: 3...3, versionNumber: 2, comment: "Write atomically.")
        let second = CodingPlanQueuedComment(quote: "Step one\n\nStep two", lines: 5...7, versionNumber: nil,
                                             comment: " Merge these. ")
        XCTAssertEqual(CodingPlanQueuedComment.message([], draft: "  Hello "), "Hello")
        XCTAssertEqual(CodingPlanQueuedComment.message([first, second], draft: "Also add tests."), """
        Comments on the plan:

        **Line 3 (v2)**
        > Use a file.

        Write atomically.

        **Lines 5–7**
        > Step one
        >
        > Step two

        Merge these.

        Also add tests.
        """)
        XCTAssertEqual(CodingPlanQueuedComment.message([first], draft: ""), """
        Comment on the plan:

        **Line 3 (v2)**
        > Use a file.

        Write atomically.
        """)
    }
}
