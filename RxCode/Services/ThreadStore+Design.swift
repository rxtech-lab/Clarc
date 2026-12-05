import Foundation
import RxCodeCore
import SwiftData

extension ThreadStore {
    private func versionRows(_ planID: UUID) throws -> [DesignVersionRecord] {
        try context.fetch(FetchDescriptor(predicate: #Predicate<DesignVersionRecord> { $0.planID == planID },
                                         sortBy: [SortDescriptor(\.number)]))
    }

    func designVersions(planID: UUID) throws -> [DesignVersion] { try versionRows(planID).map { try $0.version() } }

    func designVersion(id: UUID) throws -> DesignVersion? {
        var query = FetchDescriptor(predicate: #Predicate<DesignVersionRecord> { $0.id == id })
        query.fetchLimit = 1
        return try context.fetch(query).first?.version()
    }

    private func commentRows(_ planID: UUID) throws -> [DesignCommentRecord] {
        try context.fetch(FetchDescriptor(predicate: #Predicate<DesignCommentRecord> { $0.planID == planID },
                                         sortBy: [SortDescriptor(\.id)]))
    }

    func designComments(planID: UUID) throws -> [DesignComment] { try commentRows(planID).map(\.comment) }

    /// Publish the entire validated version, feedback transitions and stale approval in one save.
    @discardableResult
    func saveDesignVersion(_ mock: DesignMock, planID: UUID, sending: Set<UUID> = []) throws -> DesignVersion {
        guard let origin = fetch(id: planID.uuidString), var plan = codingPlan(for: origin.id) else {
            throw DesignFormatError("The planning thread has been deleted.")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(mock)
        let validated = try DesignMock.load(data)
        let number = (try versionRows(planID).last?.number ?? 0) + 1
        let version = DesignVersion(id: UUID(), planID: planID, number: number, createdAt: .now, mock: validated, data: data)
        let rows = try commentRows(planID)
        try context.transaction {
            context.insert(DesignVersionRecord(version))
            for row in rows {
                let carried = DesignMock.carryForward(comments: [row.comment], to: mock)[0]
                row.status = (carried.status == .orphaned ? .orphaned : sending.contains(row.id) ? .sent : carried.status).rawValue
            }
            if plan.approvedDesignVersionID != nil {
                plan.approvedDesignVersionID = nil
                origin.codingPlanData = try JSONEncoder().encode(plan)
            }
        }
        return version
    }

    func saveDesignComment(_ comment: DesignComment) throws {
        let text = comment.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let version = try designVersion(id: comment.versionID), version.planID == comment.planID,
              let screen = version.mock.screen(comment.screenID), let node = screen.root.node(id: comment.nodeID) else {
            throw DesignFormatError("Select an element in a saved version and enter a comment.")
        }
        var stored = comment
        stored.text = text
        stored.nodeLabel = node.label
        if let latest = try versionRows(comment.planID).last, latest.id != version.id {
            stored.status = DesignMock.carryForward(comments: [stored], to: try latest.version().mock)[0].status
        }
        try context.transaction { context.insert(DesignCommentRecord(stored)) }
    }

    func deleteDesignComment(_ id: UUID) throws {
        let rows = try context.fetch(FetchDescriptor(predicate: #Predicate<DesignCommentRecord> { $0.id == id }))
        try context.transaction { for row in rows { context.delete(row) } }
    }

    /// Keep versions referenced by surviving implementation threads. Once the last owner is deleted they can be collected.
    func deleteDesignRecords(for rows: [ChatThread]) throws {
        let deleting = Set(rows.map(\.id))
        let plans = Set(rows.compactMap { row in
            row.implementationPlanID ?? (row.readableCodingPlanData != nil ? UUID(uuidString: row.id) : nil)
        })
        for id in plans where deleting.contains(id.uuidString) || fetch(id: id.uuidString) == nil {
            let children = try context.fetch(FetchDescriptor(predicate: #Predicate<ChatThread> { $0.implementationPlanID == id }))
            let protected = Set(try children.filter { !deleting.contains($0.id) }.compactMap { child -> UUID? in
                guard let data = child.readableCodingPlanData else { return nil }
                return try JSONDecoder().decode(CodingPlan.self, from: data).approvedDesignVersionID
            })
            for row in try versionRows(id) where !protected.contains(row.id) { context.delete(row) }
            for row in try commentRows(id) { context.delete(row) }
        }
    }
}

nonisolated extension ThreadStoreReader {
    func designHandoff(threadID: String) async -> String? {
        await read { context in
            var threads = FetchDescriptor(predicate: #Predicate<ChatThread> { $0.id == threadID })
            threads.fetchLimit = 1
            guard let child = try? context.fetch(threads).first, child.implementationPlanID != nil,
                  let data = child.readableCodingPlanData,
                  let plan = try? JSONDecoder().decode(CodingPlan.self, from: data),
                  let id = plan.approvedDesignVersionID,
                  let index = plan.versions.firstIndex(where: { $0.id == plan.approvedVersionID }) else { return nil }
            var versions = FetchDescriptor(predicate: #Predicate<DesignVersionRecord> { $0.id == id })
            versions.propertiesToFetch = [\.number]
            versions.fetchLimit = 1
            guard let version = try? context.fetch(versions).first else { return nil }
            return CodingPlan.designHandoff(planNumber: index + 1, designNumber: version.number)
        }
    }
}
