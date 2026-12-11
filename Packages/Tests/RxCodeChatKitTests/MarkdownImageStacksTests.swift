import Foundation
import Testing
import RxCodeCore
@testable import RxCodeChatKit

@Suite("Markdown image stacks")
struct MarkdownImageStacksTests {
    @Test("adjacent images become one stack between the text around them")
    func groupsAdjacentImages() {
        let text = """
        Here are the screens:

        ![Home](/tmp/shots/home.png)
        ![Settings](</tmp/shots/my settings.png>)

        ![](file:///tmp/shots/profile.png) ![Web](https://example.com/a.png "Title")

        That's all.
        """
        let segments = MarkdownImageStacks.segments(in: text)
        #expect(segments.count == 3)
        #expect(segments.first == .markdown("Here are the screens:\n"))
        guard case .images(let images) = segments[1] else { Issue.record("Expected a stack"); return }
        #expect(images.map(\.path) == ["/tmp/shots/home.png", "/tmp/shots/my settings.png",
                                       "/tmp/shots/profile.png", "https://example.com/a.png"])
        #expect(images.map(\.name) == ["Home", "Settings", "profile.png", "Web"])
        #expect(segments.last == .markdown("\nThat's all."))
    }

    @Test("a lone image, images in running text and images in code stay in the text")
    func leavesOtherImagesAlone() {
        let texts = [
            "Only one:\n\n![a](/tmp/a.png)\n\nDone.",
            "See ![a](/tmp/a.png) and ![b](/tmp/b.png) inline.",
            "```\n![a](/tmp/a.png)\n![b](/tmp/b.png)\n```",
            "- ![a](/tmp/a.png)\n- ![b](/tmp/b.png)",
            "![a](relative/a.png)\n![b](relative/b.png)",
            "![a](/tmp/a.png)\nWords between\n![b](/tmp/b.png)",
        ]
        for text in texts {
            #expect(MarkdownImageStacks.segments(in: text) == [.markdown(text)], "\(text)")
            #expect(MarkdownImageStacks.stackedImagePaths(in: text).isEmpty)
        }
    }

    @Test("stacked paths match the paths a message reports for its images")
    func pathsMatchMessageImages() {
        let text = "![a](/tmp/a%20b.png)\n![b](/tmp/c.png)"
        var message = ChatMessage(role: .assistant, content: text)
        message.isStreaming = false
        #expect(MarkdownImageStacks.stackedImagePaths(in: text) == ["/tmp/a b.png", "/tmp/c.png"])
        #expect(Set(MarkdownImageStacks.stackedImagePaths(in: text)).isSubset(of: Set(message.localChatImagePaths)))
    }
}
