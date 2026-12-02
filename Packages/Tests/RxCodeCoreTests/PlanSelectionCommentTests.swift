import Foundation
import Testing
@testable import RxCodeCore

struct PlanSelectionCommentTests {
    @Test func blocksSplitAtBlankLinesAndKeepFencesAndListsWhole() {
        let markdown = """
        # Plan

        Intro line one.
        Intro line two.

        ```mermaid
        flowchart TD

            A --> B
        ```

        1. First step

        2. Second step
           continued

        Last line.

        """
        let blocks = PlanMarkdownBlock.split(markdown)
        #expect(blocks.map(\.markdown) == [
            "# Plan",
            "Intro line one.\nIntro line two.",
            "```mermaid\nflowchart TD\n\n    A --> B\n```",
            "1. First step\n\n2. Second step\n   continued",
            "Last line.",
        ])
        let source = markdown as NSString
        for block in blocks {
            #expect(source.substring(with: block.range) == block.markdown)
        }
        let list = blocks[3]
        #expect(PlanSelectionComment.lines(for: list.range, in: markdown) == 12...15)
    }

    @Test func blocksHandleEmptyAndUnclosedFences() {
        #expect(PlanMarkdownBlock.split("").isEmpty)
        #expect(PlanMarkdownBlock.split("\n\n").isEmpty)
        #expect(PlanMarkdownBlock.split("Text\n\n```\ncode\n\nmore").map(\.markdown) == ["Text", "```\ncode\n\nmore"])
    }

    @Test func messageQuotesCommentsBeforeTheDraft() {
        let comment = PlanSelectionComment(quote: " Use a file. ", lines: 3...3, versionNumber: 2, comment: "Write atomically.")
        #expect(PlanSelectionComment.message([], draft: " Hi ") == "Hi")
        #expect(PlanSelectionComment.message([comment], draft: "Thanks") == """
        Comment on the plan:

        **Line 3 (v2)**
        > Use a file.

        Write atomically.

        Thanks
        """)
    }
}
