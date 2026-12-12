import Foundation

extension CloudAgentClient {
    public struct GroupResult: Decodable, Sendable {
        public let group: ProjectGroup
        public let granted: Bool
    }

    public func projectGroups() async throws -> [ProjectGroup] {
        struct Response: Decodable { let groups: [ProjectGroup] }
        return try await request(["conversations", "projects"], as: Response.self).groups
    }

    public func projectCommand(_ command: GroupCommand, hostKey: String? = nil,
                               workerAction: String? = nil, phase: GroupPhase? = nil) async throws -> GroupResult {
        var values = try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(command))
        if let workerAction { values["action"] = .string(workerAction) }
        if let phase { values["phase"] = .string(phase.rawValue) }
        return try await request(["conversations", "projects"], method: "POST",
                                 body: ["command": .object(values), "hostKey": hostKey.map(JSONValue.string)],
                                 as: GroupResult.self)
    }
}

/// Every patch is atomic with its queue change. An omitted group has been revoked.
struct GroupCatchUp: Decodable, Sendable {
    struct Revision: Decodable, Sendable {
        let id: UUID
        let revision: Int
        let defaultID: String
        let members: [GroupMember]
        let notes: String?
        let assignments: [GroupAssignment]
    }
    let authorized: [UUID]
    let groups: [ProjectGroup]
    let revisions: [Revision]

    func merging(_ cached: [UUID: ProjectGroup]) throws -> [UUID: ProjectGroup] {
        let allowed = Set(authorized)
        var next = cached.filter { allowed.contains($0.key) }
        for group in groups where allowed.contains(group.id) {
            next[group.id] = group
        }
        for change in revisions where allowed.contains(change.id) {
            guard var group = next[change.id] else { throw CloudAgentClientError.invalidResponse }
            guard change.revision > group.revision else { continue }
            guard change.revision == group.revision + 1 else { throw CloudAgentClientError.invalidResponse }
            group.members = change.members
            group.defaultID = change.defaultID
            group.revision = change.revision
            if let notes = change.notes { group.notes = notes }
            for item in change.assignments {
                if let index = group.assignments.firstIndex(where: { $0.id == item.id }) {
                    group.assignments[index] = item
                } else { group.assignments.append(item) }
            }
            next[group.id] = group
        }
        guard next.count == allowed.count else { throw CloudAgentClientError.invalidResponse }
        return next
    }
}

extension CloudAgentClient {
    func projectUpdates(_ previous: [UUID: ProjectGroup]) async throws -> [UUID: ProjectGroup] {
        let checkpoints = Dictionary(uniqueKeysWithValues: previous.map {
            ($0.key.uuidString, JSONValue.number(Double($0.value.revision)))
        })
        let result = try await request(["conversations", "projects"], method: "POST",
                                       body: ["checkpoints": .object(checkpoints)], as: GroupCatchUp.self)
        return try result.merging(previous)
    }
}
