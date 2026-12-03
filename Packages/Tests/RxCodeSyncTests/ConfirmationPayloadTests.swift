import Foundation
import Testing
@testable import RxCodeSync

@Suite("Confirmation tool sync payloads")
struct ConfirmationPayloadTests {
    @Test("confirmation queue round trips through the tagged payload")
    func queueRoundTrip() throws {
        let pending = PendingConfirmationPayload(
            id: UUID().uuidString,
            sessionID: "session-1",
            projectID: UUID(),
            title: "Delete 3 files?",
            message: "This cannot be undone.",
            confirmLabel: "Delete",
            cancelLabel: "Keep",
            isDestructive: true
        )
        let data = try JSONEncoder().encode(Payload.confirmationQueue(ConfirmationQueuePayload(confirmations: [pending])))
        #expect(String(decoding: data, as: UTF8.self).contains(#""type":"confirmation_queue""#))
        guard case .confirmationQueue(let decoded) = try JSONDecoder().decode(Payload.self, from: data) else {
            Issue.record("Expected confirmation_queue")
            return
        }
        #expect(decoded.confirmations == [pending])
    }

    @Test("confirmation decision round trips through the tagged payload")
    func decisionRoundTrip() throws {
        let data = try JSONEncoder().encode(Payload.confirmationDecision(ConfirmationDecisionPayload(id: "abc", confirmed: false)))
        guard case .confirmationDecision(let decoded) = try JSONDecoder().decode(Payload.self, from: data) else {
            Issue.record("Expected confirmation_decision")
            return
        }
        #expect(decoded.id == "abc")
        #expect(decoded.confirmed == false)
        #expect(decoded.always == nil)
    }

    @Test("tool permission details round trip, and older Macs and phones can leave them out")
    func permissionDetails() throws {
        let pending = PendingConfirmationPayload(
            id: "abc", sessionID: "session-1", projectID: nil, title: "Allow Bash?", message: "swift test",
            confirmLabel: "Allow", cancelLabel: "Deny", isDestructive: false,
            permission: PermissionDetailPayload(
                toolName: "Bash", summary: "swift test", inputJSON: "{}", reviewNote: "Runs code",
                alwaysAllowLabel: "Always allow this command"
            )
        )
        let decoded = try JSONDecoder().decode(PendingConfirmationPayload.self, from: JSONEncoder().encode(pending))
        #expect(decoded == pending)

        let older = Data(#"{"id":"a","sessionID":"s","title":"T","confirmLabel":"OK","cancelLabel":"No","isDestructive":false}"#.utf8)
        #expect(try JSONDecoder().decode(PendingConfirmationPayload.self, from: older).permission == nil)
        let olderDecision = Data(#"{"id":"a","confirmed":true}"#.utf8)
        #expect(try JSONDecoder().decode(ConfirmationDecisionPayload.self, from: olderDecision).always == nil)
    }
}
