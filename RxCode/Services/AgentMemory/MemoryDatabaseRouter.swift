import Foundation
import RxCodeCore

nonisolated enum MemoryConflictDecision: String, Codable, Sendable {
    case keepDestination, overwriteSource
}

nonisolated struct MemoryMigrationJob: Codable, Sendable, Identifiable {
    enum Phase: String, Codable, Sendable { case pending, copying, interrupted, conflict, migrated }
    let id: UUID
    let scope: MemoryDatabaseScope
    let source: MemoryDatabase
    let destination: MemoryDatabase
    let sourceGeneration: UUID
    let destinationGeneration: UUID
    var stagingGeneration: UUID
    var sourceVersion: String?
    var destinationVersion: String?
    var phase = Phase.pending
    var copied = 0
    var total = 0
    var lastKey: String?
    var detail: String?
    var conflicts: [String: Int] = [:]
    var decision: MemoryConflictDecision?
    var awaitingPublication: Bool?
    var cloudIdentity: String?
}

nonisolated struct MemoryRouteStatus: Sendable {
    let scope: MemoryDatabaseScope
    let active: MemoryDatabase
    let requested: MemoryDatabase
    let count: Int?
    let issue: String?
    let job: MemoryMigrationJob?
}

actor MemoryDatabaseRouter {
    private struct Route: Codable {
        var active = MemoryDatabase.sqlite
        var generations: [MemoryDatabase: UUID] = [:]
        var epoch = UUID()
        var cancelledTarget: MemoryDatabase?

        mutating func generation(_ database: MemoryDatabase) -> UUID {
            if let generation = generations[database] { return generation }
            let id = UUID()
            generations[database] = id
            return id
        }
    }

    private struct State: Codable {
        var global = MemoryDatabase.sqlite
        var overrides: [String: MemoryDatabase] = [:]
        var routes: [MemoryDatabaseScope: Route] = [:]
        var jobs: [MemoryDatabaseScope: MemoryMigrationJob] = [:]
        var mappedProjects: [UUID: String]?
        var pendingCloudDiscards: [MemoryMigrationJob]?
    }

    private let directory: URL
    private let sqlite: any MemoryPhysicalStore
    private let couchbase: any MemoryPhysicalStore
    private let flowcy: FlowcyMemoryDatabase?
    private var state: State?
    private var running: Set<MemoryDatabaseScope> = []
    private var blocked: Set<MemoryDatabaseScope> = []
    private var writers: [MemoryDatabaseScope: Int] = [:]
    private var cleaning: Set<MemoryDatabaseScope> = []
    private var drains: [MemoryDatabaseScope: CheckedContinuation<Void, Never>] = [:]

    init(directory: URL, flowcy: FlowcyMemoryDatabase? = nil) {
        self.directory = directory
        self.sqlite = EmbeddedMemoryStore { try SQLiteMemoryDatabase(directory: directory) }
        self.couchbase = EmbeddedMemoryStore { try CouchbaseMemoryDatabase(directory: directory) }
        self.flowcy = flowcy
    }

    private var stateURL: URL { directory.appendingPathComponent("routes-v1.json") }

    private func load() throws -> State {
        if let state { return state }
        do {
            let loaded = try JSONDecoder().decode(State.self, from: Data(contentsOf: stateURL))
            state = loaded
            return loaded
        } catch CocoaError.fileReadNoSuchFile {
            let initial = State()
            state = initial
            return initial
        }
    }

    private func save(_ snapshot: State) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try MemoryValidation.canonical(snapshot).write(to: stateURL, options: .atomic)
        state = snapshot
    }

    private func store(_ database: MemoryDatabase) throws -> any MemoryPhysicalStore {
        switch database {
        case .sqlite: return sqlite
        case .couchbase: return couchbase
        case .flowcy:
            guard let flowcy else { throw MemoryDatabaseError(.unavailable, "Flowcy memory is unavailable in this build.") }
            return flowcy
        }
    }

    func choices() throws -> (global: MemoryDatabase, overrides: [String: MemoryDatabase]) {
        let current = try load()
        return (current.global, current.overrides)
    }

    func knownScopes() throws -> [MemoryDatabaseScope] { Array(try load().routes.keys) }

    func mappedProject(_ id: UUID) throws -> String? { try load().mappedProjects?[id] }

    func setMappedProject(_ id: UUID, to remote: String) throws {
        guard !remote.isEmpty else { throw MemoryValidation.invalid("Select a Flowcy project.") }
        var current = try load()
        guard !running.contains(where: { $0.project == id }),
              !current.jobs.values.contains(where: { $0.scope.project == id && $0.phase != .migrated }),
              !current.routes.contains(where: { $0.key.project == id && $0.value.active == .flowcy }) else {
            throw MemoryDatabaseError(.migrationInProgress, "Finish any pending switch and move this project to a local database before changing its Flowcy mapping.")
        }
        var mappings = current.mappedProjects ?? [:]
        mappings[id] = remote
        current.mappedProjects = mappings
        try save(current)
    }

    func setDefault(_ database: MemoryDatabase, scopes: [MemoryDatabaseScope]) async throws {
        var current = try load()
        current.global = database
        for scope in scopes where current.overrides[scope.agent] == nil { current.routes[scope]?.cancelledTarget = nil }
        try save(current)
        for scope in scopes where current.overrides[scope.agent] == nil { _ = try? await autoSwitch(scope) }
    }

    func setOverride(_ database: MemoryDatabase?, agent: String, scopes: [MemoryDatabaseScope]) async throws {
        var current = try load()
        current.overrides[agent] = database
        for scope in scopes where scope.agent == agent { current.routes[scope]?.cancelledTarget = nil }
        try save(current)
        for scope in scopes where scope.agent == agent { _ = try? await autoSwitch(scope) }
    }

    private func route(for scope: MemoryDatabaseScope) throws -> Route {
        var current = try load()
        if let route = current.routes[scope] { return route }
        var route = Route()
        _ = route.generation(.sqlite)
        current.routes[scope] = route
        try save(current)
        return route
    }

    private func requested(_ scope: MemoryDatabaseScope) throws -> MemoryDatabase {
        let current = try load()
        let database = current.overrides[scope.agent] ?? current.global
        if let route = current.routes[scope], route.cancelledTarget == database { return route.active }
        return database
    }

    private func access(_ scope: MemoryDatabaseScope) async throws -> (Route, any MemoryPhysicalStore, MemoryDatabaseLocation) {
        if try load().pendingCloudDiscards?.contains(where: { $0.scope == scope }) == true {
            Task { await cleanStaging(for: scope) }
        }
        var route = try route(for: scope)
        if let job = try load().jobs[scope], job.awaitingPublication == true, !running.contains(scope) {
            _ = try? await recoverPublication(job, route: route)
            route = try self.route(for: scope)
        }
        if try requested(scope) != route.active, !running.contains(scope), !blocked.contains(scope) {
            // An unavailable destination never hides the active source.
            _ = try? await autoSwitch(scope)
            route = try self.route(for: scope)
        }
        return (route, try store(route.active), .init(scope: scope, generation: route.generation(route.active)))
    }

    func status(_ scope: MemoryDatabaseScope) async throws -> MemoryRouteStatus {
        if try load().pendingCloudDiscards?.contains(where: { $0.scope == scope }) == true {
            Task { await cleanStaging(for: scope) }
        }
        var route = try route(for: scope)
        if let job = try load().jobs[scope], job.awaitingPublication == true, !running.contains(scope) {
            _ = try? await recoverPublication(job, route: route)
            route = try self.route(for: scope)
        }
        let desired = try requested(scope)
        let location = MemoryDatabaseLocation(scope: scope, generation: route.generation(route.active))
        let job = try migration(scope)
        var count: Int?
        var issue: String?
        do {
            count = try await store(route.active).status(at: location).records
            if desired != route.active {
                var current = try self.route(for: scope)
                let destination = MemoryDatabaseLocation(scope: scope, generation: current.generation(desired))
                _ = try await store(desired).status(at: destination)
            }
        } catch { issue = error.localizedDescription }
        return .init(scope: scope, active: route.active, requested: desired, count: count, issue: issue, job: job)
    }

    func retry(_ scope: MemoryDatabaseScope) async throws {
        _ = try await autoSwitch(scope)
    }

    func migration(_ scope: MemoryDatabaseScope) throws -> MemoryMigrationJob? {
        var job = try load().jobs[scope]
        if job?.phase == .migrated, try route(for: scope).active != requested(scope) { return nil }
        if job?.phase == .copying, !running.contains(scope) {
            job?.phase = .interrupted
            job?.detail = "RxCode closed before migration completed."
        }
        return job
    }

    func collections(_ scope: MemoryDatabaseScope) async throws -> [MemoryCollectionSummary] {
        let (_, store, location) = try await access(scope)
        return try await store.collections(at: location)
    }

    func search(_ request: MemorySearch, scope: MemoryDatabaseScope) async throws -> MemoryDatabasePage {
        let (route, store, location) = try await access(scope)
        let prefix = route.epoch.uuidString + "."
        var backendToken: String?
        if let token = request.pageToken {
            guard token.hasPrefix(prefix) else { throw MemoryDatabaseError.restart }
            backendToken = String(token.dropFirst(prefix.count))
        }
        let backendRequest = try MemorySearch(collection: request.collection, filter: request.filter, sort: request.sort,
                                              limit: request.limit, pageToken: backendToken)
        let result = try await store.search(backendRequest, at: location)
        guard try self.route(for: scope).epoch == route.epoch else { throw MemoryDatabaseError.restart }
        return .init(records: result.records, pageToken: result.pageToken.map { prefix + $0 })
    }

    func insert(_ request: MemoryInsert, scope: MemoryDatabaseScope) async throws -> MemoryInsertReceipt {
        let (store, location) = try await beginWrite(scope)
        defer { endWrite(scope) }
        return try await store.insert(request, at: location)
    }

    func update(_ request: MemoryUpdate, scope: MemoryDatabaseScope) async throws -> MemoryDatabaseRecord {
        let (store, location) = try await beginWrite(scope)
        defer { endWrite(scope) }
        return try await store.update(request, at: location)
    }

    func delete(_ request: MemoryDelete, scope: MemoryDatabaseScope) async throws -> MemoryInsertReceipt {
        let (store, location) = try await beginWrite(scope)
        defer { endWrite(scope) }
        return try await store.delete(request, at: location)
    }

    private func beginWrite(_ scope: MemoryDatabaseScope) async throws -> (any MemoryPhysicalStore, MemoryDatabaseLocation) {
        guard !blocked.contains(scope) else { throw MemoryDatabaseError.busy }
        let (route, store, location) = try await access(scope)
        guard !blocked.contains(scope), try self.route(for: scope).epoch == route.epoch,
              try load().jobs[scope]?.awaitingPublication != true else { throw MemoryDatabaseError.busy }
        writers[scope, default: 0] += 1
        return (store, location)
    }

    private func endWrite(_ scope: MemoryDatabaseScope) {
        writers[scope, default: 1] -= 1
        if writers[scope] == 0 {
            writers[scope] = nil
            drains.removeValue(forKey: scope)?.resume()
        }
    }

    private func drain(_ scope: MemoryDatabaseScope) async {
        blocked.insert(scope)
        if writers[scope, default: 0] > 0 {
            await withCheckedContinuation { drains[scope] = $0 }
        }
    }

    @discardableResult
    private func autoSwitch(_ scope: MemoryDatabaseScope) async throws -> Bool {
        try await switchStore(scope, requireEmpty: true)
    }

    func switchWithoutMigrating(_ scope: MemoryDatabaseScope) async throws {
        if try await !switchStore(scope, requireEmpty: false), try route(for: scope).active != requested(scope) {
            throw MemoryDatabaseError.busy
        }
    }

    private func switchStore(_ scope: MemoryDatabaseScope, requireEmpty: Bool) async throws -> Bool {
        guard !running.contains(scope), !blocked.contains(scope) else { return false }
        let target = try requested(scope)
        var route = try route(for: scope)
        guard route.active != target else { return false }
        if let job = try load().jobs[scope], job.phase != .migrated {
            if job.awaitingPublication == true { throw MemoryDatabaseError.busy }
            if requireEmpty { return false }
        }
        let source = try store(route.active)
        let destination = try store(target)
        let sourceLocation = MemoryDatabaseLocation(scope: scope, generation: route.generation(route.active))
        let targetLocation = MemoryDatabaseLocation(scope: scope, generation: route.generation(target))
        await drain(scope)
        defer { blocked.remove(scope) }
        let status = try await source.status(at: sourceLocation)
        if requireEmpty && (status.records != 0 || status.receipts != 0) { return false }
        _ = try await destination.status(at: targetLocation)
        guard try requested(scope) == target else { return false }
        // Flowcy writers on other devices join the same short empty-source fence.
        let emptySwitchID = UUID()
        if requireEmpty, route.active == .flowcy, let flowcy {
            try await flowcy.fence(scope, version: status.version, jobID: emptySwitchID)
        }
        if let job = try load().jobs[scope], job.phase != .migrated {
            let staging = MemoryDatabaseLocation(scope: scope, generation: job.stagingGeneration)
            try await store(job.destination).discard(staging)
        }
        var current = try load()
        route.active = target
        route.epoch = UUID()
        current.jobs[scope] = nil
        current.routes[scope] = route
        try save(current)
        if requireEmpty, source is FlowcyMemoryDatabase, let flowcy { try? await flowcy.release(scope, jobID: emptySwitchID) }
        return true
    }

    func cancel(_ scope: MemoryDatabaseScope) async throws {
        guard !running.contains(scope), !blocked.contains(scope) else { throw MemoryDatabaseError.busy }
        guard let job = try load().jobs[scope], job.phase != .migrated else { return }
        running.insert(scope)
        defer { running.remove(scope) }
        if job.awaitingPublication == true, try await recoverPublication(job, route: route(for: scope)) { return }
        if job.destination != .flowcy {
            try await store(job.destination).discard(.init(scope: scope, generation: job.stagingGeneration))
        }
        var current = try load()
        current.jobs[scope] = nil
        current.routes[scope]?.cancelledTarget = job.destination
        if job.destination == .flowcy, job.cloudIdentity != nil {
            current.pendingCloudDiscards = (current.pendingCloudDiscards ?? []) + [job]
        }
        try save(current)
        Task { await cleanStaging(for: scope) }
    }

    private func cleanStaging(for scope: MemoryDatabaseScope) async {
        guard let flowcy, cleaning.insert(scope).inserted else { return }
        defer { cleaning.remove(scope) }
        do {
            let jobs = try load().pendingCloudDiscards ?? []
            for job in jobs where job.scope == scope {
                try await checkCloudIdentity(job)
                try await flowcy.discard(.init(scope: scope, generation: job.stagingGeneration))
                var current = try load()
                current.pendingCloudDiscards?.removeAll { $0.id == job.id }
                try save(current)
            }
        } catch {
            // The cancellation is durable. Retry cleanup as soon as Flowcy is reachable again.
        }
    }

    func migrate(_ scope: MemoryDatabaseScope, decision: MemoryConflictDecision? = nil) async throws {
        guard !running.contains(scope), !blocked.contains(scope) else { throw MemoryDatabaseError.busy }
        let (job, route) = try prepare(scope, decision: decision)
        running.insert(scope)
        defer {
            running.remove(scope)
            blocked.remove(scope)
        }
        do {
            try await copy(job, route: route)
        } catch {
            var current = try load()
            if var job = current.jobs[scope], job.phase != .conflict && job.phase != .migrated {
                job.phase = .interrupted
                job.detail = error.localizedDescription
                current.jobs[scope] = job
                try save(current)
            }
            throw error
        }
    }

    private func prepare(_ scope: MemoryDatabaseScope, decision: MemoryConflictDecision?) throws -> (MemoryMigrationJob, Route) {
        let target = try requested(scope)
        var route = try route(for: scope)
        guard route.active != target else { throw MemoryValidation.invalid("This agent is already using the requested database.") }
        var current = try load()
        var job: MemoryMigrationJob
        if let existing = current.jobs[scope], existing.phase != .migrated {
            guard existing.destination == target else {
                throw MemoryValidation.invalid("Cancel the previous migration before changing its destination.")
            }
            job = existing
        } else {
            job = .init(id: UUID(), scope: scope, source: route.active, destination: target,
                        sourceGeneration: route.generation(route.active), destinationGeneration: route.generation(target), stagingGeneration: UUID())
        }
        if let decision { job.decision = decision }
        job.phase = .copying
        job.detail = nil
        current.jobs[scope] = job
        current.routes[scope] = route
        try save(current)
        return (job, route)
    }

    private func update(_ job: MemoryMigrationJob) throws {
        var current = try load()
        current.jobs[job.scope] = job
        try save(current)
    }

    private func copy(_ initial: MemoryMigrationJob, route: Route) async throws {
        var job = initial
        let scope = job.scope
        let source = try store(job.source)
        let target = try store(job.destination)
        let sourceLocation = MemoryDatabaseLocation(scope: scope, generation: job.sourceGeneration)
        let targetLocation = MemoryDatabaseLocation(scope: scope, generation: job.destinationGeneration)
        let staging = MemoryDatabaseLocation(scope: scope, generation: job.stagingGeneration)
        if job.awaitingPublication == true {
            if try await recoverPublication(job, route: route) { return }
            job.awaitingPublication = nil
            try update(job)
        }
        let sourceStatus = try await source.status(at: sourceLocation)
        let targetStatus = try await target.status(at: targetLocation)
        let cloudIdentity = sourceStatus.scopeIdentity ?? targetStatus.scopeIdentity
        if let pinned = job.cloudIdentity, pinned != cloudIdentity { throw Self.cloudScopeChanged }
        job.cloudIdentity = cloudIdentity
        if job.sourceVersion != sourceStatus.version || job.destinationVersion != targetStatus.version || !job.conflicts.isEmpty {
            try await target.discard(staging)
            job.lastKey = nil
            job.copied = 0
            job.conflicts = [:]
        }
        job.sourceVersion = sourceStatus.version
        job.destinationVersion = targetStatus.version
        job.total = sourceStatus.records + sourceStatus.receipts + sourceStatus.collections
            + targetStatus.records + targetStatus.receipts + targetStatus.collections
        try update(job)
        var conflicts: [String: Int] = [:]
        while let batch = try await mergedBatch(source: source, sourceLocation: sourceLocation, target: target, targetLocation: targetLocation, after: job.lastKey, decision: job.decision, conflicts: &conflicts) {
            try Task.checkCancellation()
            if conflicts.isEmpty {
                if job.destination == .flowcy, let flowcy {
                    try await flowcy.stage(batch.rows, at: staging, version: job.destinationVersion)
                } else {
                    try await target.stage(batch.rows, at: staging)
                }
                job.copied += batch.consumed
                job.lastKey = batch.key
                try update(job)
            } else if let key = batch.key {
                // Scan to the end for all conflicts. The durable checkpoint
                // stays at the last batch that was actually staged.
                var after: String? = key
                while let next = try await mergedBatch(source: source, sourceLocation: sourceLocation, target: target, targetLocation: targetLocation, after: after, decision: nil, conflicts: &conflicts) {
                    try Task.checkCancellation()
                    after = next.key
                }
                job.phase = .conflict
                job.conflicts = conflicts
                try update(job)
                return
            }
        }
        // Verify staging against a second merge of the exact versions we read.
        // Writers can continue while both passes run. The final fence checks
        // those versions after draining any in-flight writes.
        let stagingVersion = job.destination == .flowcy ? try await flowcy?.stagingVersion(at: staging) : nil
        var after: String?
        while let expected = try await mergedBatch(source: source, sourceLocation: sourceLocation, target: target, targetLocation: targetLocation, after: after, decision: job.decision, conflicts: &conflicts) {
            try Task.checkCancellation()
            let actual = try await stagedRows(job: job, target: target, after: after, limit: expected.rows.count, location: staging)
            guard try MemoryValidation.canonical(actual) == MemoryValidation.canonical(expected.rows), conflicts.isEmpty else {
                throw Self.versionsChanged
            }
            after = expected.key
        }
        guard try await stagedRows(job: job, target: target, after: after, limit: 1, location: staging).isEmpty else { throw Self.versionsChanged }
        await drain(scope)
        let usesCloud = job.source == .flowcy || job.destination == .flowcy
        do {
            if usesCloud, let flowcy {
                let version = job.source == .flowcy ? job.sourceVersion : job.destinationVersion
                try await flowcy.fence(scope, version: version, jobID: job.id)
            }
            guard try await source.status(at: sourceLocation).version == job.sourceVersion,
                  try await target.status(at: targetLocation).version == job.destinationVersion,
                  try requested(scope) == job.destination else { throw Self.versionsChanged }
            try Task.checkCancellation()
            if job.destination == .flowcy, let flowcy {
                job.awaitingPublication = true
                try update(job)
                try await flowcy.publish(staging, version: job.destinationVersion, stagingVersion: stagingVersion, jobID: job.id)
            }
            try finish(job, route: route)
        } catch {
            if usesCloud, let flowcy { try? await flowcy.release(scope, jobID: job.id) }
            throw error
        }
        if job.source == .flowcy, let flowcy { try? await flowcy.release(scope, jobID: job.id) }
    }

    private func stagedRows(job: MemoryMigrationJob, target: any MemoryPhysicalStore, after: String?, limit: Int,
                            location: MemoryDatabaseLocation) async throws -> [MemoryStoreRow] {
        if job.destination == .flowcy, let flowcy {
            return try await flowcy.stagedRows(after: after, limit: limit, at: location)
        }
        return try await target.rows(after: after, limit: limit, at: location)
    }

    private func recoverPublication(_ job: MemoryMigrationJob, route: Route) async throws -> Bool {
        guard let flowcy else { throw MemoryDatabaseError(.unavailable, "Flowcy memory is unavailable.") }
        try await checkCloudIdentity(job)
        let location = MemoryDatabaseLocation(scope: job.scope, generation: job.stagingGeneration)
        guard try await flowcy.isPublished(location, jobID: job.id) else { return false }
        guard try load().jobs[job.scope]?.awaitingPublication == true else { return true }
        try finish(job, route: route)
        return true
    }

    private func checkCloudIdentity(_ job: MemoryMigrationJob) async throws {
        guard let identity = job.cloudIdentity, let flowcy else { return }
        let location = MemoryDatabaseLocation(scope: job.scope, generation: job.stagingGeneration)
        guard try await flowcy.status(at: location).scopeIdentity == identity else { throw Self.cloudScopeChanged }
    }

    private static let cloudScopeChanged = MemoryDatabaseError(.mappingRequired, "Restore the Flowcy project mapping and account used when this migration began.")

    private func finish(_ job: MemoryMigrationJob, route: Route) throws {
        var job = job
        let scope = job.scope
        var current = try load()
        var next = route
        next.active = job.destination
        next.generations[job.destination] = job.stagingGeneration
        next.epoch = UUID()
        job.phase = .migrated
        job.awaitingPublication = nil
        current.routes[scope] = next
        current.jobs[scope] = job
        try save(current)
    }

    private static let versionsChanged = MemoryDatabaseError(.migrationConflict, "Memory changed during the copy. Resume migration to reconcile the latest records.")

    private struct Batch: Sendable {
        let rows: [MemoryStoreRow]
        let key: String?
        let consumed: Int
    }

    private func mergedBatch(source: any MemoryPhysicalStore, sourceLocation: MemoryDatabaseLocation,
                             target: any MemoryPhysicalStore, targetLocation: MemoryDatabaseLocation, after: String?,
                             decision: MemoryConflictDecision?, conflicts: inout [String: Int]) async throws -> Batch? {
        let limit = 24
        async let sourceRows = source.rows(after: after, limit: limit, at: sourceLocation)
        async let targetRows = target.rows(after: after, limit: limit, at: targetLocation)
        let (sourcePage, targetPage) = try await (sourceRows, targetRows)
        var a = sourcePage[...]
        var b = targetPage[...]
        var merged: [MemoryStoreRow] = []
        var consumed = 0
        while merged.count < limit {
            if (a.isEmpty && sourcePage.count == limit) || (b.isEmpty && targetPage.count == limit) { break }
            if let sourceRow = a.first, let targetRow = b.first, sourceRow.key == targetRow.key {
                a = a.dropFirst()
                b = b.dropFirst()
                consumed += 2
                if try MemoryValidation.canonical(sourceRow) != MemoryValidation.canonical(targetRow) {
                    guard sourceRow.kind != .receipt else {
                        throw MemoryDatabaseError(.migrationConflict, "The stores contain incompatible insert receipts for request \(sourceRow.id).")
                    }
                    if decision == nil { conflicts[sourceRow.collection, default: 0] += 1 }
                }
                merged.append(decision == .keepDestination ? targetRow : sourceRow)
            } else if let sourceRow = a.first, b.first.map({ sourceRow.key < $0.key }) ?? true {
                merged.append(sourceRow)
                a = a.dropFirst()
                consumed += 1
            } else if let targetRow = b.first {
                merged.append(targetRow)
                b = b.dropFirst()
                consumed += 1
            } else {
                break
            }
        }
        guard let last = merged.last else { return nil }
        return .init(rows: merged, key: last.key, consumed: consumed)
    }
}
