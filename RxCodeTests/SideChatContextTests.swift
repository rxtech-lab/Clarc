import RxCodeCore
import XCTest
@testable import RxCode

@MainActor
final class SideChatContextTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    func testFirstQuestionSharesTheWholeMainConversation() throws {
        let main = [
            ChatMessage(role: .user, content: "Add a login page", timestamp: start),
            ChatMessage(role: .assistant, content: "Done, see LoginView.swift", timestamp: start + 10),
        ]
        let prompt = try XCTUnwrap(SideChatContext.prompt(parentTitle: "Login", parentMessages: main, sideChatMessages: []))
        XCTAssertTrue(prompt.contains("\"Login\""))
        XCTAssertTrue(prompt.contains("User: Add a login page"))
        XCTAssertTrue(prompt.contains("Assistant: Done, see LoginView.swift"))
    }

    func testLaterQuestionsShareOnlyNewMainMessages() throws {
        let main = [
            ChatMessage(role: .user, content: "Old question", timestamp: start),
            ChatMessage(role: .assistant, content: "Newer answer", timestamp: start + 30),
        ]
        let side = [ChatMessage(role: .user, content: "What changed?", timestamp: start + 20)]
        let prompt = try XCTUnwrap(SideChatContext.prompt(parentTitle: nil, parentMessages: main, sideChatMessages: side))
        XCTAssertFalse(prompt.contains("Old question"))
        XCTAssertTrue(prompt.contains("Assistant: Newer answer"))

        let caughtUp = [ChatMessage(role: .user, content: "And now?", timestamp: start + 40)]
        XCTAssertNil(SideChatContext.prompt(parentTitle: nil, parentMessages: main, sideChatMessages: caughtUp))
    }

    func testLongConversationsKeepTheMostRecentMessages() throws {
        let long = String(repeating: "a", count: SideChatContext.messageCharacterLimit * 2)
        let main = (0..<40).map { ChatMessage(role: .assistant, content: "\($0) \(long)", timestamp: start + Double($0)) }
        let prompt = try XCTUnwrap(SideChatContext.prompt(parentTitle: nil, parentMessages: main, sideChatMessages: []))
        XCTAssertLessThan(prompt.count, SideChatContext.totalCharacterLimit + 1_000)
        XCTAssertTrue(prompt.contains("Assistant: 39 "))
        XCTAssertFalse(prompt.contains("Assistant: 0 "))
        XCTAssertTrue(prompt.contains("earlier messages omitted"))
    }

    func testSelectionAttachmentQuotesTheTranscript() {
        let selection = Attachment.selection("What can I help with?")
        XCTAssertEqual(selection.name, Attachment.selectionName)
        XCTAssertEqual(selection.promptContext, "[Selected text from the conversation:\nWhat can I help with?\n]")
    }
}
