import Foundation
import RxCodeSync
import XCTest
@testable import RxCodeMobile

@MainActor
final class MobileAgentOutboxTests: XCTestCase {
    /// A Mac whose connection and replies the test controls.
    @MainActor private final class Mac {
        var peer = "mac"
        var isConnected = true
        var recognizesRepeats: Bool? = true
        /// Errors for the next attempts, in order. Attempts after them succeed.
        var errors: [Error] = []
        var attempts: [MobileAgentOutbox.Message] = []
        var delivered: [String] = []

        func outbox(_ store: MobileAgentHistoryCache) -> MobileAgentOutbox {
            MobileAgentOutbox(transport: .init(
                peer: { self.peer },
                waitUntilConnected: {
                    while !self.isConnected { try? await Task.sleep(for: .milliseconds(5)) }
                },
                recognizesRepeats: { self.recognizesRepeats },
                send: { message in
                    self.attempts.append(message)
                    if !self.errors.isEmpty { throw self.errors.removeFirst() }
                    return .init(clientRequestID: message.id, ok: true, agentID: message.agentID, sessionID: "thread")
                },
                onDelivered: { message, _ in self.delivered.append(message.text) },
                retryDelay: .milliseconds(5)
            ), store: store)
        }
    }

    private let agent = UUID()
    private var root: URL!
    private var store: MobileAgentHistoryCache { MobileAgentHistoryCache(root: root) }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func wait(_ condition: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), line: line)
    }

    func testOfflineMessagesAreListedAtOnceAndSentInOrderAfterReconnecting() async throws {
        let mac = Mac()
        mac.isConnected = false
        let outbox = mac.outbox(store)
        outbox.send("First", to: agent)
        outbox.send("Second", to: agent)
        XCTAssertEqual(outbox.messages(for: agent).map(\.text), ["First", "Second"])
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(mac.attempts.isEmpty)
        XCTAssertTrue(outbox.messages(for: agent).allSatisfy { $0.failure == nil })

        mac.isConnected = true
        try await wait { outbox.messages.isEmpty }
        XCTAssertEqual(mac.delivered, ["First", "Second"])
        XCTAssertEqual(outbox.conversations[agent], "thread")
    }

    func testUnconfirmedMessageKeepsItsIDAcrossAttempts() async throws {
        let mac = Mac()
        mac.errors = [URLError(.networkConnectionLost), MobileAgentRequestError.timedOut]
        let outbox = mac.outbox(store)
        outbox.send("Hello", to: agent)
        try await wait { outbox.messages.isEmpty }
        XCTAssertEqual(mac.attempts.count, 3)
        XCTAssertEqual(Set(mac.attempts.map(\.id)).count, 1)
        XCTAssertEqual(mac.delivered, ["Hello"])
    }

    func testReferencedProjectIDsArePreservedAcrossRetries() async throws {
        let mac = Mac()
        mac.errors = [URLError(.networkConnectionLost)]
        let projectID = UUID()
        let outbox = mac.outbox(store)
        outbox.send("Status of @Alpha?", to: agent, referencedProjectIDs: [projectID])
        try await wait { outbox.messages.isEmpty }
        XCTAssertEqual(mac.attempts.count, 2)
        XCTAssertEqual(mac.attempts[0].referencedProjectIDs, [projectID])
        XCTAssertEqual(mac.attempts[1].referencedProjectIDs, [projectID])
    }

    func testOlderMacNeverReceivesAnUnconfirmedMessageTwiceUnasked() async throws {
        let mac = Mac()
        mac.recognizesRepeats = false
        // A send that never left the phone is safe to repeat on any Mac.
        mac.errors = [URLError(.notConnectedToInternet), MobileAgentRequestError.timedOut]
        let outbox = mac.outbox(store)
        outbox.send("Hello", to: agent)
        try await wait { outbox.messages.first?.failure != nil }
        XCTAssertEqual(mac.attempts.count, 2)

        outbox.retry(try XCTUnwrap(outbox.messages.first).id)
        try await wait { outbox.messages.isEmpty }
        XCTAssertEqual(mac.attempts.count, 3)
    }

    func testRefusedMessageStaysListedWithoutHoldingBackTheNext() async throws {
        let mac = Mac()
        mac.errors = [MobileAgentRequestError.failed("Busy")]
        let outbox = mac.outbox(store)
        outbox.send("Refused", to: agent)
        outbox.send("Accepted", to: agent)
        try await wait { mac.delivered == ["Accepted"] }
        XCTAssertEqual(outbox.messages(for: agent).map(\.text), ["Refused"])
        XCTAssertEqual(outbox.messages.first?.failure, "Busy")
        outbox.remove(try XCTUnwrap(outbox.messages.first).id)
        XCTAssertTrue(outbox.messages.isEmpty)
    }

    func testUnsentMessagesSurviveRelaunchAndStayWithTheirMac() async throws {
        let offline = Mac()
        offline.isConnected = false
        offline.outbox(store).send("Saved", to: agent)
        // A separate store has its own queue, so let the write land.
        try await wait {
            ((try? FileManager.default.subpathsOfDirectory(atPath: self.root.path)) ?? []).contains { $0.hasSuffix(".json") }
        }

        let mac = Mac()
        mac.peer = "other"
        let outbox = mac.outbox(store)
        await outbox.resume()
        XCTAssertTrue(outbox.messages(for: agent).isEmpty)
        mac.peer = "mac"
        await outbox.resume()
        try await wait { mac.delivered == ["Saved"] }
        XCTAssertEqual(mac.attempts.first?.peer, "mac")
        XCTAssertTrue(outbox.messages.isEmpty)
    }
}
