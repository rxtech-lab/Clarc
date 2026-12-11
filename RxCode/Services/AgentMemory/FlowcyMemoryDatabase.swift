import Foundation
import RxCodeCore

nonisolated struct FlowcyMemoryDatabase: MemoryPhysicalStore {
    private struct Request<Payload: Encodable>: Encodable {
        let project: String
        let agent: String
        let operation: String
        let input: Payload
    }

    private struct Status: Decodable {
        let records: Int
        let receipts: Int
        let version: String
        let protocolVersion: Int
        let scopeIdentity: String
        let collections: Int
    }

    private struct Empty: Codable {}
    private struct Batch: Encodable {
        var generation: UUID?
        var after: String?
        var limit: Int?
        var rows: [MemoryStoreRow]?
        var version: String?
        var jobID: UUID?
        var stagingVersion: String?
    }
    private struct Publication: Decodable { let published: Bool }
    private struct StageStatus: Decodable { let revision: String }

    let baseURL: URL
    let token: @MainActor @Sendable (Bool) async -> String?
    let project: @MainActor @Sendable (UUID) async -> String?

    func collections(at location: MemoryDatabaseLocation) async throws -> [MemoryCollectionSummary] {
        try await send("collections", Empty(), scope: location.scope)
    }

    func search(_ query: MemorySearch, at location: MemoryDatabaseLocation) async throws -> MemoryDatabasePage {
        try await send("search", query, scope: location.scope)
    }

    func insert(_ request: MemoryInsert, at location: MemoryDatabaseLocation) async throws -> MemoryInsertReceipt {
        try await send("insert", request, scope: location.scope, writesRecord: true)
    }

    func update(_ request: MemoryUpdate, at location: MemoryDatabaseLocation) async throws -> MemoryDatabaseRecord {
        try await send("update", request, scope: location.scope, writesRecord: true)
    }

    func delete(_ request: MemoryDelete, at location: MemoryDatabaseLocation) async throws -> MemoryInsertReceipt {
        try await send("delete", request, scope: location.scope, writesRecord: true)
    }

    func status(at location: MemoryDatabaseLocation) async throws -> MemoryStoreStatus {
        let response: Status = try await send("status", Empty(), scope: location.scope)
        guard response.protocolVersion == 1 else { throw MemoryDatabaseError(.unavailable, "Flowcy memory migration is unavailable on this server.") }
        return .init(records: response.records, receipts: response.receipts, version: response.version, scopeIdentity: response.scopeIdentity, collections: response.collections)
    }

    func rows(after key: String?, limit: Int, at location: MemoryDatabaseLocation) async throws -> [MemoryStoreRow] {
        try await send("rows", Batch(after: key, limit: limit), scope: location.scope)
    }

    func stagedRows(after key: String?, limit: Int, at location: MemoryDatabaseLocation) async throws -> [MemoryStoreRow] {
        try await send("stagedRows", Batch(generation: location.generation, after: key, limit: limit), scope: location.scope)
    }

    func stage(_ rows: [MemoryStoreRow], at location: MemoryDatabaseLocation) async throws {
        let _: Empty = try await send("stage", Batch(generation: location.generation, rows: rows), scope: location.scope)
    }

    func stage(_ rows: [MemoryStoreRow], at location: MemoryDatabaseLocation, version: String?) async throws {
        let _: Empty = try await send("stage", Batch(generation: location.generation, rows: rows, version: version), scope: location.scope)
    }

    func discard(_ location: MemoryDatabaseLocation) async throws {
        let _: Empty = try await send("discard", Batch(generation: location.generation), scope: location.scope)
    }

    func fence(_ scope: MemoryDatabaseScope, version: String?, jobID: UUID) async throws {
        let _: Empty = try await send("fence", Batch(version: version, jobID: jobID), scope: scope)
    }

    func release(_ scope: MemoryDatabaseScope, jobID: UUID) async throws {
        let _: Empty = try await send("release", Batch(jobID: jobID), scope: scope)
    }

    func stagingVersion(at location: MemoryDatabaseLocation) async throws -> String {
        let status: StageStatus = try await send("stageStatus", Batch(generation: location.generation), scope: location.scope)
        return status.revision
    }

    func publish(_ location: MemoryDatabaseLocation, version: String?, stagingVersion: String?, jobID: UUID) async throws {
        let result: Publication = try await send("publish", Batch(generation: location.generation, version: version, jobID: jobID, stagingVersion: stagingVersion), scope: location.scope)
        guard result.published else { throw MemoryDatabaseError(.migrationConflict, "Flowcy did not publish the verified migration.") }
    }

    func isPublished(_ location: MemoryDatabaseLocation, jobID: UUID) async throws -> Bool {
        let result: Publication = try await send("publication", Batch(generation: location.generation, jobID: jobID), scope: location.scope)
        return result.published
    }

    private func send<T: Decodable>(_ operation: String, _ payload: some Encodable, scope: MemoryDatabaseScope,
                                    writesRecord: Bool = false) async throws -> T {
        guard var bearer = await token(false) else {
            throw MemoryDatabaseError(.signInRequired, "Sign in to Flowcy to access this memory database.")
        }
        guard let mapped = await project(scope.project) else {
            throw MemoryDatabaseError(.mappingRequired, "Link this agent's memory to a Flowcy project to access cloud memory.")
        }
        let body = try MemoryValidation.canonical(Request(project: mapped, agent: scope.agent, operation: operation, input: payload))
        let url = baseURL.appendingPathComponent("api/v1/rxcode/memory")
        let unknown = MemoryDatabaseError(.unknownOutcome, operation == "insert"
            ? "Flowcy did not confirm the insert. Retry with the original request ID."
            : "Flowcy did not confirm the write. Reread the record before retrying.")
        for attempt in 0...1 {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 20
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
            let data: Data
            let response: URLResponse
            do { (data, response) = try await URLSession.shared.data(for: request) }
            catch {
                if writesRecord { throw unknown }
                throw MemoryDatabaseError(.unavailable, "Could not reach the Flowcy memory database. Retry when the connection is available.")
            }
            guard let status = (response as? HTTPURLResponse)?.statusCode else {
                throw writesRecord ? unknown : MemoryDatabaseError(.unavailable, "Flowcy returned an invalid response.")
            }
            if status == 401 {
                if attempt == 0, let refreshed = await token(true) { bearer = refreshed; continue }
                throw MemoryDatabaseError(.signInRequired, "Sign in to Flowcy to access this memory database.")
            }
            if (200..<300).contains(status), let value = try? JSONDecoder().decode(T.self, from: data) { return value }
            if status >= 500, writesRecord { throw unknown }
            if let error = try? JSONDecoder().decode(MemoryDatabaseError.self, from: data) { throw error }
            if (200..<300).contains(status), writesRecord { throw unknown }
            throw MemoryDatabaseError(.unavailable, "The Flowcy memory API is unavailable for this agent (HTTP \(status)).")
        }
        throw MemoryDatabaseError(.signInRequired, "Sign in to Flowcy to access this memory database.")
    }
}
