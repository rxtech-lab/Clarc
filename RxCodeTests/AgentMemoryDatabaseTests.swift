import Foundation
import RxCodeCore
import XCTest
@testable import RxCode

final class AgentMemoryDatabaseTests: XCTestCase {
    func testEmbeddedSearchAndConditionalWrites() async throws {
        let root = makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let stores = [
            EmbeddedMemoryStore { try SQLiteMemoryDatabase(directory: root) },
            EmbeddedMemoryStore { try CouchbaseMemoryDatabase(directory: root) },
        ]
        for store in stores {
            let location = MemoryDatabaseLocation(scope: .init(project: UUID(), agent: "runtime:codex"), generation: UUID())
            let initial: [String: JSONValue] = ["device": ["os": "macOS"], "status": .null]
            let request = try MemoryInsert(collection: "tests", requestID: "insert-a", id: "a", document: initial)
            let receipt = try await store.insert(request, at: location)
            _ = try await store.insert(.init(collection: "tests", requestID: "insert-b", id: "b", document: ["device": ["os": "macOS"]]), at: location)
            _ = try await store.insert(.init(collection: "tests", requestID: "insert-c", id: "c", document: ["status": true]), at: location)

            let query = try MemorySearch(collection: "tests", filter: ["device.os": "macOS", "status": .null], limit: 1)
            let first = try await store.search(query, at: location)
            XCTAssertEqual(first.records.map(\.id), ["a"])
            let continuation = try XCTUnwrap(first.pageToken)
            let next = try MemorySearch(collection: "tests", filter: query.filter, limit: 1, pageToken: continuation)
            let page = try await store.search(next, at: location)
            XCTAssertEqual(page.records.map(\.id), ["b"])

            let explicit = try await store.search(.init(collection: "tests", filter: ["status": ["$exists": true, "$eq": .null]]), at: location)
            XCTAssertEqual(explicit.records.map(\.id), ["a"])
            let otherProject = MemoryDatabaseLocation(scope: .init(project: UUID(), agent: location.scope.agent), generation: location.generation)
            let unrelated = try await store.search(query, at: otherProject)
            XCTAssertTrue(unrelated.records.isEmpty)

            let firstEdit = try MemoryUpdate(collection: "tests", id: "a", revision: receipt.revision, set: ["status": "fixed"], unset: [])
            let secondEdit = try MemoryUpdate(collection: "tests", id: "a", revision: receipt.revision, set: ["status": "ignored"], unset: [])
            async let editA = Self.attemptEdit(firstEdit, in: store, at: location)
            async let editB = Self.attemptEdit(secondEdit, in: store, at: location)
            let contenders = try await [editA, editB]
            XCTAssertEqual(contenders.compactMap(\.record).count, 1)
            XCTAssertEqual(contenders.compactMap(\.error).count, 1)
            let winner = try XCTUnwrap(contenders.compactMap(\.record).first)
            XCTAssertEqual(contenders.compactMap(\.error).first?.currentRevision, winner.revision)
            do {
                _ = try await store.search(next, at: location)
                XCTFail("A changed collection must reject the old cursor")
            } catch let error as MemoryDatabaseError { XCTAssertEqual(error.code, .restartSearch) }

            _ = try await store.delete(.init(collection: "tests", id: "a", revision: winner.revision), at: location)
            let retry = try await store.insert(request, at: location)
            XCTAssertEqual(retry, receipt)
            let deleted = try await store.search(.init(collection: "tests", filter: ["_id": "a"]), at: location)
            XCTAssertTrue(deleted.records.isEmpty)
            let recreated = try await store.insert(.init(collection: "tests", requestID: "second-a", id: "a", document: initial), at: location)
            XCTAssertNotEqual(recreated.revision, receipt.revision)
        }
    }

    func testMigrationPreservesBothDatabasesAndReceipts() async throws {
        let root = makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let router = MemoryDatabaseRouter(directory: root)
        let scope = MemoryDatabaseScope(project: UUID(), agent: "runtime:codex")
        let request = try MemoryInsert(collection: "tests", requestID: "insert-a", id: "a", document: ["status": "failing"])
        let original = try await router.insert(request, scope: scope)
        _ = try await router.delete(.init(collection: "tests", id: "a", revision: original.revision), scope: scope)
        for index in 0..<30 {
            _ = try await router.insert(.init(collection: "tests", requestID: "test-\(index)", id: "test-\(index)", document: ["status": "failing"]), scope: scope)
        }
        try await router.setDefault(.couchbase, scopes: [scope])
        let pending = try await router.status(scope)
        XCTAssertEqual(pending.active, .sqlite)
        XCTAssertEqual(pending.requested, .couchbase)
        try await router.migrate(scope)
        let reopened = MemoryDatabaseRouter(directory: root)
        let status = try await reopened.status(scope)
        XCTAssertEqual(status.active, .couchbase)
        XCTAssertEqual(status.count, 30)
        let retry = try await reopened.insert(request, scope: scope)
        XCTAssertEqual(retry, original)
        try await reopened.setDefault(.sqlite, scopes: [scope])
        try await reopened.migrate(scope)
        let restored = try await reopened.status(scope)
        XCTAssertEqual(restored.active, .sqlite)
        XCTAssertEqual(restored.count, 30)
    }

    @MainActor
    func testOnlyAgentsTabAgentsGetMemoryDatabaseTools() async throws {
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let project = Project(name: "Memory fixture", path: NSTemporaryDirectory())
        app.projects.append(project)
        var ordinary = SessionStreamState()
        ordinary.agentProvider = .claudeCode
        let ordinaryKey = UUID().uuidString
        app.sessionStates[ordinaryKey] = ordinary
        let ordinaryTools = await app.ideAvailableTools(forSession: ordinaryKey)
        XCTAssertFalse(ordinaryTools.contains { IDEToolRegistry.memoryDatabaseReadTools.contains($0.name) })
        let rejected = try await app.ideHandleToolCall(name: "ide__memory_list_collections", arguments: [:], sessionKey: ordinaryKey)
        XCTAssertEqual(rejected["isError"]?.boolValue, true)
        XCTAssertEqual(try decode(rejected)["code"]?.stringValue, "unavailable")

        let agent = AgentProfile(name: "Memory agent")
        app.agentProfiles = [agent]
        for provider in [AgentProvider.claudeCode, .codex, .acp, .localAgent] {
            var state = SessionStreamState()
            state.agentProvider = provider
            state.acpClientId = provider == .acp ? "fixture-acp" : nil
            let initial = UUID().uuidString
            app.sessionStates[initial] = state
            app.agentSessionOwners[initial] = agent.id
            let tools = await app.ideAvailableTools(forSession: initial)
            XCTAssertTrue(IDEToolRegistry.memoryDatabaseTools.allSatisfy { tool in tools.contains { $0.name == tool.name } })
            let args: JSONValue = ["collection": "tests", "request_id": .string("insert-\(provider.rawValue)"), "id": .string(provider.rawValue),
                                   "document": ["platform": "macOS", "status": "failing", "agent": .string(provider.rawValue)]]
            let inserted = try await app.ideHandleToolCall(name: "ide__memory_insert_document", arguments: args, sessionKey: initial)
            let receipt = try decode(inserted)
            // A later session of the same agent, in any runtime, sees the same store.
            let fresh = UUID().uuidString
            app.sessionStates[fresh] = state
            app.agentSessionOwners[fresh] = agent.id
            let found = try await app.ideHandleToolCall(name: "ide__memory_find_documents",
                arguments: ["collection": "tests", "filter": ["_id": .string(provider.rawValue)]], sessionKey: fresh)
            XCTAssertEqual(try decode(found)["records"]?[0]?["document"]?["agent"]?.stringValue, provider.rawValue)
            XCTAssertEqual(try decode(found)["records"]?[0]?["revision"], receipt["revision"])
            var readOnly = state
            readOnly.planMode = true
            app.sessionStates[fresh] = readOnly
            let denied = try await app.ideHandleToolCall(name: "ide__memory_delete_document",
                arguments: ["collection": "tests", "id": .string(provider.rawValue), "revision": try XCTUnwrap(receipt["revision"])], sessionKey: fresh)
            XCTAssertEqual(denied["isError"]?.boolValue, true)
        }
    }

    private func decode(_ result: JSONValue) throws -> JSONValue {
        let text = try XCTUnwrap(result["content"]?[0]?["text"]?.stringValue)
        return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    func testReadOnlyRolesCanSearchButCannotChangeRecords() {
        for tool in IDEToolRegistry.memoryDatabaseReadTools {
            XCTAssertTrue(IDEToolRegistry.readOnlyToolNames.contains(tool))
            XCTAssertNil(AgentToolRoles.denial(of: tool, role: .helper))
        }
        for tool in IDEToolRegistry.memoryDatabaseWriteTools {
            XCTAssertNotNil(AgentToolRoles.denial(of: tool, role: .helper))
            XCTAssertNotNil(AgentToolRoles.denial(of: tool, role: .teammate))
            XCTAssertNil(AgentToolRoles.denial(of: tool, role: .direct))
        }
    }

    private func makeDirectory() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

    private static func attemptEdit(_ request: MemoryUpdate, in store: EmbeddedMemoryStore,
                             at location: MemoryDatabaseLocation) async throws -> (record: MemoryDatabaseRecord?, error: MemoryDatabaseError?) {
        do { return (try await store.update(request, at: location), nil) }
        catch let error as MemoryDatabaseError { return (nil, error) }
    }
}
