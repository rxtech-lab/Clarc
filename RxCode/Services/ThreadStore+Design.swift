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

    /// Publish the entire validated native version, feedback transitions and stale approval in one save.
    @discardableResult
    func saveDesignVersion(
        _ mock: DesignMock,
        planID: UUID,
        platform: DesignPlatform? = nil,
        sending: Set<UUID> = []
    ) throws -> DesignVersion {
        guard let origin = fetch(id: planID.uuidString), var plan = codingPlan(for: origin.id) else {
            throw DesignFormatError("The planning thread has been deleted.")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(mock)
        let validated = try DesignMock.load(data)
        let number = (try versionRows(planID).last?.number ?? 0) + 1
        let resolvedPlatform = platform ?? plan.designPlatform ?? .iOS
        let version = DesignVersion(
            id: UUID(),
            planID: planID,
            number: number,
            createdAt: .now,
            platform: resolvedPlatform,
            mock: validated,
            data: data,
            web: nil
        )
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

    /// Publish an immutable verified Web design version, carrying forward Web comments and clearing stale approval atomically.
    @discardableResult
    func saveWebDesignVersion(
        id: UUID = UUID(),
        metadata: WebDesignVersionMetadata,
        planID: UUID,
        sending: Set<UUID> = []
    ) throws -> DesignVersion {
        guard let origin = fetch(id: planID.uuidString), var plan = codingPlan(for: origin.id) else {
            throw DesignFormatError("The planning thread has been deleted.")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let metadataData = try encoder.encode(metadata)
        let number = (try versionRows(planID).last?.number ?? 0) + 1
        let version = DesignVersion(
            id: id,
            planID: planID,
            number: number,
            createdAt: .now,
            platform: .web,
            mock: nil,
            data: metadataData,
            web: metadata
        )
        let rows = try commentRows(planID)
        try context.transaction {
            context.insert(DesignVersionRecord(version))
            for row in rows {
                let carried = WebDesignVersionMetadata.carryForward(comments: [row.comment], to: metadata)[0]
                row.screenID = carried.screenID
                row.nodeLabel = carried.nodeLabel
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
        guard !text.isEmpty, let version = try designVersion(id: comment.versionID), version.planID == comment.planID else {
            throw DesignFormatError("Select an element in a saved version and enter a comment.")
        }

        var stored = comment
        stored.text = text

        if let web = version.web {
            let normalizedPage = WebDesignRoute.normalizePath(comment.originPagePath ?? comment.screenID)
            guard !comment.nodeID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DesignFormatError("Select an element or page in a saved version and enter a comment.")
            }
            stored.source = .web
            stored.screenID = normalizedPage
            stored.originVersionNumber = comment.originVersionNumber ?? version.number
            stored.originPagePath = comment.originPagePath ?? normalizedPage
            stored.originPageName = comment.originPageName ?? web.route(for: normalizedPage)?.name ?? normalizedPage
            if stored.nodeLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                stored.nodeLabel = web.elementLabels[stored.nodeID] ?? stored.originPageName ?? stored.nodeID
            }
            if let latest = try versionRows(comment.planID).last, latest.id != version.id, let latestWeb = try latest.version().web {
                stored.status = WebDesignVersionMetadata.carryForward(comments: [stored], to: latestWeb)[0].status
            }
            try context.transaction { context.insert(DesignCommentRecord(stored)) }
            return
        }

        guard let mock = version.mock,
              let screen = mock.screen(comment.screenID),
              let node = screen.root.node(id: comment.nodeID) else {
            throw DesignFormatError("Select an element in a saved version and enter a comment.")
        }
        stored.nodeLabel = node.label
        if let latest = try versionRows(comment.planID).last, latest.id != version.id, let latestMock = try latest.version().mock {
            stored.status = DesignMock.carryForward(comments: [stored], to: latestMock)[0].status
        }
        try context.transaction { context.insert(DesignCommentRecord(stored)) }
    }

    func deleteDesignComment(_ id: UUID) throws {
        let rows = try context.fetch(FetchDescriptor(predicate: #Predicate<DesignCommentRecord> { $0.id == id }))
        try context.transaction { for row in rows { context.delete(row) } }
    }

    /// Keep versions (and their permanent Web source folders & snapshots) referenced by surviving implementation threads.
    /// Once the last owner is deleted they are collected cleanly.
    func deleteDesignRecords(for rows: [ChatThread]) throws {
        let deleting = Set(rows.map(\.id))
        let plans = Set(rows.compactMap { row in
            row.implementationPlanID ?? (row.readableCodingPlanData != nil ? UUID(uuidString: row.id) : nil)
        })
        var webPathsToDelete: [String] = []
        for id in plans where deleting.contains(id.uuidString) || fetch(id: id.uuidString) == nil {
            let children = try context.fetch(FetchDescriptor(predicate: #Predicate<ChatThread> { $0.implementationPlanID == id }))
            let protected = Set(try children.filter { !deleting.contains($0.id) }.compactMap { child -> UUID? in
                guard let data = child.readableCodingPlanData else { return nil }
                return try JSONDecoder().decode(CodingPlan.self, from: data).approvedDesignVersionID
            })
            for row in try versionRows(id) where !protected.contains(row.id) {
                if let web = row.decodedWebMetadata {
                    webPathsToDelete.append(web.sourceFolderPath)
                }
                context.delete(row)
            }
            if protected.isEmpty {
                for row in try commentRows(id) { context.delete(row) }
            }
        }
        for path in webPathsToDelete {
            WebDesignStorage.deleteVersionArtifacts(sourceFolderPath: path)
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
