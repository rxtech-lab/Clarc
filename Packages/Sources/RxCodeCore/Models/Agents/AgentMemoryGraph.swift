import Foundation

/// Directed entity-relationship graph persisted per agent and project scope.
public struct AgentMemoryGraph: Codable, Equatable, Sendable {
    public struct Entity: Codable, Equatable, Identifiable, Sendable {
        public let id: UUID
        public var name: String

        public init(id: UUID, name: String) {
            self.id = id
            self.name = name
        }
    }

    public struct Relationship: Codable, Equatable, Identifiable, Sendable {
        public let id: UUID
        public let source: UUID
        public let target: UUID
        public var label: String

        public init(id: UUID, source: UUID, target: UUID, label: String) {
            self.id = id
            self.source = source
            self.target = target
            self.label = label
        }
    }

    public enum Change: Codable, Equatable, Sendable {
        case saveEntity(Entity)
        case saveRelationship(Relationship)
        case deleteEntity(UUID)
        case deleteRelationship(UUID)
    }

    public private(set) var entities: [Entity] = []
    public private(set) var relationships: [Relationship] = []

    public init(entities: [Entity] = [], relationships: [Relationship] = []) {
        self.entities = entities
        self.relationships = relationships
    }

    public mutating func apply(_ change: Change) throws {
        switch change {
        case .saveEntity(var entity):
            entity.name = try Self.validateLabel(entity.name)
            if let index = entities.firstIndex(where: { $0.id == entity.id }) {
                entities[index] = entity
            } else {
                guard entities.count < 500 else {
                    throw MemoryValidation.invalid("This graph has reached its 500-entity limit.")
                }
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
                guard relationships.count < 1000 else {
                    throw MemoryValidation.invalid("This graph has reached its 1,000-relationship limit.")
                }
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

public extension MemoryDatabaseScope {
    static func profile(_ id: UUID, project: UUID? = nil) -> Self {
        .init(project: project ?? id, agent: "profile:\(id.uuidString.lowercased())")
    }
}
