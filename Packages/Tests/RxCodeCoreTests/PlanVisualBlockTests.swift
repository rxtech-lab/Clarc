import Foundation
import Testing
@testable import RxCodeCore

@Suite struct PlanVisualBlockTests {
    @Test func splitsAPlanAroundItsVisualsAndKeepsSourceRanges() throws {
        let markdown = """
        # Café checkout 🛒

        ~~~storyboard
        1. Open the cart
        2) Choose delivery
           to a saved address
        - Pay
        * See the receipt
        ~~~
        Between the visuals.

        ```design-studio
        Draw the cart and receipt.
        ```
        """
        let segments = PlanDocumentSegment.split(markdown)
        #expect(segments.count == 4)
        let blocks = PlanVisualBlock.find(in: markdown)
        #expect(blocks.map(\.kind) == [.storyboard, .designStudio])
        #expect(blocks[0].scenes == ["Open the cart", "Choose delivery to a saved address", "Pay", "See the receipt"])
        #expect(blocks[1].scenes.isEmpty)
        #expect(blocks[1].content == "Draw the cart and receipt.")
        let source = markdown as NSString
        #expect(source.substring(with: blocks[0].range).hasPrefix("~~~storyboard\n"))
        guard case .text(let range) = segments[2] else { Issue.record("Expected text"); return }
        #expect(source.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines) == "Between the visuals.")
    }

    @Test func samplesRepeatsAndInlineMentionsStayLiteral() {
        let sample = "````markdown\n~~~storyboard\n1. Sample\n~~~\n````"
        #expect(PlanVisualBlock.find(in: sample).isEmpty)
        #expect(PlanVisualBlock.find(in: "    ~~~storyboard\n    1. Indented").isEmpty)
        #expect(PlanVisualBlock.find(in: "Use a storyboard and the design-studio.").isEmpty)
        let repeated = "~~~storyboard\n1. One\n~~~\n\n~~~storyboard\n1. Two\n~~~"
        #expect(PlanVisualBlock.find(in: repeated).map(\.content) == ["1. One"])
    }

    @Test func streamingBlockRunsToTheEnd() {
        let block = PlanVisualBlock.first(.storyboard, in: "Intro\n\n~~~storyboard\n1. First sce")
        #expect(block?.scenes == ["First sce"])
        #expect(PlanVisualBlock.first(.storyboard, in: "~~~storyboard")?.content == "")
    }

    @Test func replacesOnlyTheRequestedBlocks() {
        let markdown = "Before\n\n~~~storyboard\n1. One\n~~~\nMiddle\n\n~~~design-studio\nCart\n~~~\nAfter"
        let result = PlanVisualBlock.replacing(in: markdown) { $0.kind == .storyboard ? "Pictures" : nil }
        #expect(result == "Before\n\nPictures\nMiddle\n\n~~~design-studio\nCart\n~~~\nAfter")
        #expect(PlanVisualBlock.replacing(in: markdown) { _ in "" } == "Before\n\nMiddle\n\nAfter")
    }

    @Test func phonePassagesKeepVisualsSeparateFromAdjacentText() {
        let visual = "~~~storyboard\n1. One\n\n2. Two\n~~~"
        let blocks = PlanMarkdownBlock.split("Before\n\(visual)\nAfter")
        #expect(blocks.map { $0.markdown.trimmingCharacters(in: .newlines) } == ["Before", visual, "After"])
    }
}
