import CryptoKit
import Foundation
import RxCodeCore

nonisolated struct AgentMemoryGraph: Codable, Equatable, Sendable {
    struct Entity: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        var name: String
    }

    struct Relationship: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let source: UUID
        let target: UUID
        var label: String
    }

    enum Change: Sendable {
        case saveEntity(Entity)
        case saveRelationship(Relationship)
        case deleteEntity(UUID)
        case deleteRelationship(UUID)
    }

    private(set) var entities: [Entity] = []
    private(set) var relationships: [Relationship] = []

    mutating func apply(_ change: Change) throws {
        switch change {
        case .saveEntity(var entity):
            entity.name = try Self.validateLabel(entity.name)
            if let index = entities.firstIndex(where: { $0.id == entity.id }) {
                entities[index] = entity
            } else {
                guard entities.count < 500 else { throw MemoryValidation.invalid("This graph has reached its 500-entity limit.") }
                entities.append(entity)
            }
        case .saveRelationship(var relationship):
            relationship.label = try Self.validateLabel(relationship.label)
            guard entities.contains(where: { $0.id == relationship.source }),
                  entities.contains(where: { $0.id == relationship.target }) else {
                throw MemoryValidation.invalid("Both ends of the relationship must exist in this graph.")
            }
            if let index = relationships.firstIndex(where: { $0.id == relationship.id }) {
                relationships[index] = relationship
            } else {
                guard relationships.count < 1000 else { throw MemoryValidation.invalid("This graph has reached its 1,000-relationship limit.") }
                relationships.append(relationship)
            }
        case .deleteEntity(let id):
            entities.removeAll { $0.id == id }
            relationships.removeAll { $0.source == id || $0.target == id }
        case .deleteRelationship(let id):
            relationships.removeAll { $0.id == id }
        }
    }

    private static func validateLabel(_ text: String) throws -> String {
        let label = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.utf8.count <= 256 else {
            throw MemoryValidation.invalid("Use a name or relationship label between 1 and 256 UTF-8 bytes.")
        }
        return label
    }
}

/// Serializes read-modify-write transactions across views and agent calls. A
/// separate versioned file for each scope keeps notes and documents independent.
actor AgentGraphMemoryStore {
    static let shared = AgentGraphMemoryStore()

    func read(scope: MemoryDatabaseScope, in workspace: URL) throws -> AgentMemoryGraph {
        let file = fileURL(scope: scope, workspace: workspace)
        do {
            return try JSONDecoder().decode(AgentMemoryGraph.self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return AgentMemoryGraph()
        }
    }

    func apply(_ change: AgentMemoryGraph.Change, scope: MemoryDatabaseScope, in workspace: URL) throws -> AgentMemoryGraph {
        var graph = try read(scope: scope, in: workspace)
        try graph.apply(change)
        let file = fileURL(scope: scope, workspace: workspace)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(graph).write(to: file, options: .atomic)
        return graph
    }

    private func fileURL(scope: MemoryDatabaseScope, workspace: URL) -> URL {
        let agent = SHA256.hash(data: Data(scope.agent.utf8)).map { String(format: "%02x", $0) }.joined()
        return workspace.appending(path: "AgentGraphMemory/v1", directoryHint: .isDirectory)
            .appending(path: agent, directoryHint: .isDirectory)
            .appending(path: scope.project.uuidString.lowercased() + ".json")
    }
}

extension MemoryDatabaseScope {
    nonisolated static func profile(_ id: UUID, project: UUID) -> Self {
        .init(project: project, agent: "profile:\(id.uuidString.lowercased())")
    }
}
