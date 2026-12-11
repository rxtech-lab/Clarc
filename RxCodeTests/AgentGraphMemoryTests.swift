import Foundation
import RxCodeCore
import XCTest
@testable import RxCode

final class AgentGraphMemoryTests: XCTestCase {
    @MainActor
    func testGraphToolsUseTheSessionScopeAndRejectPlanWrites() async throws {
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let project = Project(name: "Graph fixture", path: NSTemporaryDirectory())
        app.projects.append(project)
        var session = SessionStreamState()
        session.agentProvider = .codex
        session.memoryProjectID = project.id
        let key = UUID().uuidString
        app.sessionStates[key] = session

        let id = UUID().uuidString
        let write = try await app.ideHandleToolCall(name: "ide__memory_graph_save_entity",
            arguments: ["id": .string(id), "name": "Export Test"], sessionKey: key)
        XCTAssertNotEqual(write["isError"]?.boolValue, true)
        let found = try await app.ideHandleToolCall(name: "ide__memory_graph_find",
            arguments: ["query": "export"], sessionKey: key)
        XCTAssertTrue(found["content"]?[0]?["text"]?.stringValue?.contains(id) == true)

        session.planMode = true
        app.sessionStates[key] = session
        let denied = try await app.ideHandleToolCall(name: "ide__memory_graph_save_entity",
            arguments: ["id": .string(id), "name": "Renamed"], sessionKey: key)
        XCTAssertEqual(denied["isError"]?.boolValue, true)
        let stillOriginal = try await app.ideHandleToolCall(name: "ide__memory_graph_find", arguments: [:], sessionKey: key)
        XCTAssertTrue(stillOriginal["content"]?[0]?["text"]?.stringValue?.contains("Export Test") == true)
    }

    func testGraphPersistsDirectedRelationshipsAndIsolatesScopes() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = UUID()
        let agent = UUID()
        let scope = MemoryDatabaseScope.profile(agent, project: project)
        let graph = AgentGraphMemoryStore()
        let product = AgentMemoryGraph.Entity(id: UUID(), name: "Release")
        let dependency = AgentMemoryGraph.Entity(id: UUID(), name: "Export Test")
        let relationship = AgentMemoryGraph.Relationship(id: UUID(), source: product.id, target: dependency.id, label: "depends on")

        _ = try await graph.apply(.saveEntity(product), scope: scope, in: directory)
        do {
            _ = try await graph.apply(.saveRelationship(relationship), scope: scope, in: directory)
            XCTFail("Both endpoints must exist before saving a relationship.")
        } catch let error as MemoryDatabaseError {
            XCTAssertEqual(error.code, .invalid)
        }
        _ = try await graph.apply(.saveEntity(dependency), scope: scope, in: directory)
        _ = try await graph.apply(.saveRelationship(relationship), scope: scope, in: directory)

        let reopened = AgentGraphMemoryStore()
        let snapshot = try await reopened.read(scope: scope, in: directory)
        XCTAssertEqual(snapshot.entities, [product, dependency])
        XCTAssertEqual(snapshot.relationships, [relationship])
        let otherAgent = try await reopened.read(scope: .profile(UUID(), project: project), in: directory)
        let otherProject = try await reopened.read(scope: .profile(agent, project: UUID()), in: directory)
        XCTAssertEqual(otherAgent, AgentMemoryGraph())
        XCTAssertEqual(otherProject, AgentMemoryGraph())

        var renamed = dependency
        renamed.name = "Export Regression"
        let updated = try await reopened.apply(.saveEntity(renamed), scope: scope, in: directory)
        XCTAssertEqual(updated.entities, [product, renamed])
        XCTAssertEqual(updated.relationships, [relationship])
        let deleted = try await reopened.apply(.deleteEntity(dependency.id), scope: scope, in: directory)
        XCTAssertEqual(deleted.entities, [product])
        XCTAssertTrue(deleted.relationships.isEmpty)
    }
}
