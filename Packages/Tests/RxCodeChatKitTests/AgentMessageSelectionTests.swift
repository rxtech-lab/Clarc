import Foundation
import RxCodeCore
import Testing
@testable import RxCodeChatKit

@MainActor
struct AgentMessageSelectionTests {
    let id = UUID()

    @Test func bubblesCanBeSelectedIndependentlyAndCancelled() {
        let selection = AgentMessageSelection()
        let first = AgentMessageDeletion(messageID: id, bubbleID: "0-0-0")
        let second = AgentMessageDeletion(messageID: id, bubbleID: "0-0-1")
        selection.toggle(first)
        selection.toggle(second)
        #expect(selection.selected == [first, second])
        selection.toggle(first)
        #expect(selection.selected == [second])
        selection.toggle(second)
        #expect(selection.selected?.isEmpty == true)
        selection.cancel()
        #expect(selection.selected == nil)
    }

    @Test func cloudSelectionTargetsEachMessageOnce() async throws {
        let selection = AgentMessageSelection(wholeMessages: true)
        let text = AgentMessageDeletion(messageID: id, bubbleID: "user-text")
        let image = AgentMessageDeletion(messageID: id, bubbleID: "attachment:photo")
        selection.toggle(text)
        #expect(selection.contains(image))
        selection.toggle(image)
        #expect(!selection.contains(text))
        selection.toggle(image)
        var requests: [AgentMessageDeletion] = []
        let items = try #require(selection.selected)
        await selection.delete(items) { requests.append($0) }
        #expect(requests == [AgentMessageDeletion(messageID: id)])
        #expect(selection.selected == nil)
    }

    @Test func partialFailureLeavesOnlyOutstandingMessagesSelected() async throws {
        let selection = AgentMessageSelection()
        let items = Set((0..<3).map { AgentMessageDeletion(messageID: id, bubbleID: String($0)) })
        for item in items { selection.toggle(item) }
        var deleted = Set<AgentMessageDeletion>()
        await selection.delete(items) { item in
            if !deleted.isEmpty { throw CancellationError() }
            deleted.insert(item)
        }
        #expect(selection.error != nil)
        #expect(!selection.isDeleting)
        let remaining = try #require(selection.selected)
        #expect(remaining.count == 2)
        #expect(remaining == items.subtracting(deleted))
        await selection.delete(remaining) { item in
            #expect(!deleted.contains(item))
            deleted.insert(item)
        }
        #expect(deleted == items)
        #expect(selection.selected == nil)
        #expect(selection.error == nil)
    }
}
