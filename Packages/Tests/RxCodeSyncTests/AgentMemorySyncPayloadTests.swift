import Foundation
import RxCodeCore
import Testing
@testable import RxCodeSync

@Suite("Agent memory database and graph sync payloads")
struct AgentMemorySyncPayloadTests {
    private func roundTrip(_ payload: Payload) throws -> Payload {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try encoder.encode(payload)
        return try decoder.decode(Payload.self, from: data)
    }

    @Test("graph and document memory requests and results round trip")
    func memoryRequestsAndResultsRoundTrip() throws {
        let agentID = UUID()
        let projectID = UUID()
        let entity = AgentMemoryGraph.Entity(id: UUID(), name: "Release Pipeline")
        let target = AgentMemoryGraph.Entity(id: UUID(), name: "Test Suite")
        let link = AgentMemoryGraph.Relationship(id: UUID(), source: entity.id, target: target.id, label: "requires")

        let request = AgentRequestPayload(
            operation: .memoryApplyGraph,
            agentID: agentID,
            memoryProjectID: projectID,
            graphChange: .saveEntity(entity)
        )
        guard case .agentRequest(let decodedRequest) = try roundTrip(.agentRequest(request)) else {
            Issue.record("Expected agent_request")
            return
        }
        #expect(decodedRequest.operation == .memoryApplyGraph)
        #expect(decodedRequest.agentID == agentID)
        #expect(decodedRequest.memoryProjectID == projectID)
        #expect(decodedRequest.graphChange == .saveEntity(entity))

        var graph = AgentMemoryGraph()
        try graph.apply(.saveEntity(entity))
        try graph.apply(.saveEntity(target))
        try graph.apply(.saveRelationship(link))

        var result = AgentResultPayload(clientRequestID: request.clientRequestID, ok: true, agentID: agentID)
        result.memoryScopes = [.init(id: agentID, name: "Agent Memory"), .init(id: projectID, name: "RxCode")]
        result.memoryCatalog = .init(activeStore: "SQLite", collections: [.init(name: "notes", count: 3)])
        result.memoryPage = .init(
            records: [.init(id: "doc-1", revision: "rev-1", document: ["title": .string("Spec")])],
            pageToken: "next-page"
        )
        result.memoryGraph = graph

        guard case .agentResult(let decodedResult) = try roundTrip(.agentResult(result)) else {
            Issue.record("Expected agent_result")
            return
        }
        #expect(decodedResult.memoryScopes?.count == 2)
        #expect(decodedResult.memoryCatalog?.activeStore == "SQLite")
        #expect(decodedResult.memoryCatalog?.collections.first?.name == "notes")
        #expect(decodedResult.memoryPage?.records.first?.id == "doc-1")
        #expect(decodedResult.memoryPage?.pageToken == "next-page")
        #expect(decodedResult.memoryGraph == graph)
    }

    @Test("older desktop agent result without memory fields decodes cleanly")
    func legacyResultDecodesWithNilMemoryFields() throws {
        let id = UUID()
        let legacy = Data(#"{"clientRequestID":"\#(id.uuidString)","ok":true}"#.utf8)
        let decoded = try JSONDecoder().decode(AgentResultPayload.self, from: legacy)
        #expect(decoded.ok)
        #expect(decoded.memoryScopes == nil)
        #expect(decoded.memoryCatalog == nil)
        #expect(decoded.memoryPage == nil)
        #expect(decoded.memoryGraph == nil)
    }
}
