import Foundation
import Testing
@testable import RxCodeCore

struct ChatImagePathsTests {
    @Test func extractsLocalImagesFromReply() {
        let message = ChatMessage(role: .assistant, content: """
        ![Result](<renders/new%20image.png>) [Full image](/tmp/final.jpg)
        ![Duplicate](<renders/new%20image.png>) ![Web](https://example.org/remote.png)
        `![Example](/tmp/example.png)` [Notes](notes.md)
        """)
        #expect(message.localChatImagePaths == ["renders/new image.png", "/tmp/final.jpg"])
    }

    @Test func preservesStructuredImagesAndIgnoresIncompleteMarkdown() {
        var message = ChatMessage(role: .assistant, content: "![Pending](draft.png)", isStreaming: true)
        message.attachmentPaths = [.init(name: "done.png", path: "/tmp/done.png", type: "image")]
        #expect(message.localChatImagePaths == ["/tmp/done.png"])
    }
}
