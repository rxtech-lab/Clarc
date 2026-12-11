import CryptoKit
import Foundation
import RxCodeCore

nonisolated struct MemoryStoredReceipt: Codable, Equatable, Sendable {
    let fingerprint: String
    let receipt: MemoryInsertReceipt
}

nonisolated struct MemoryStoreRow: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case collection, record, receipt, version }

    let kind: Kind
    let collection: String
    let id: String
    let record: MemoryDatabaseRecord?
    let receipt: MemoryStoredReceipt?
    let version: String?
    var key: String { "\(kind.rawValue):\(collection):\(id)" }

    init(record: MemoryDatabaseRecord, collection: String) {
        self.kind = .record
        self.collection = collection
        self.id = record.id
        self.record = record
        self.receipt = nil
        self.version = nil
    }

    init(receipt: MemoryStoredReceipt, requestID: String) {
        self.kind = .receipt
        self.collection = ""
        self.id = requestID
        self.record = nil
        self.receipt = receipt
        self.version = nil
    }

    init(collection: String) {
        self.kind = .collection
        self.collection = collection
        self.id = ""
        self.record = nil
        self.receipt = nil
        self.version = nil
    }

    init(versionFor collection: String) {
        self.kind = .version
        self.collection = collection
        self.id = ""
        self.record = nil
        self.receipt = nil
        self.version = UUID().uuidString
    }
}

nonisolated struct MemoryStoreStatus: Codable, Sendable {
    let records: Int
    let receipts: Int
    let version: String?
    var scopeIdentity: String? = nil
    var collections = 0
}

nonisolated protocol MemoryPhysicalStore: MemoryDocumentStore {
    func status(at location: MemoryDatabaseLocation) async throws -> MemoryStoreStatus
    func rows(after key: String?, limit: Int, at location: MemoryDatabaseLocation) async throws -> [MemoryStoreRow]
    func stage(_ rows: [MemoryStoreRow], at location: MemoryDatabaseLocation) async throws
    func discard(_ location: MemoryDatabaseLocation) async throws
}

nonisolated struct MemorySQLQuery {
    enum Dialect {
        case sqlite, couchbase

        func field(_ name: String) -> String {
            let key = MemoryFieldIndex.key(name)
            switch self {
            case .sqlite: return "json_extract(fields, '$.\(key)')"
            case .couchbase: return "fields.\(key)"
            }
        }
    }

    var bindings: [String] = []
    let dialect: Dialect

    mutating func bind(_ value: String) -> String {
        bindings.append(value)
        return dialect == .sqlite ? "?\(bindings.count)" : "$p\(bindings.count)"
    }

    func sortKey(_ field: String) -> String {
        let expression = dialect.field(field)
        let coalesce = dialect == .sqlite ? "COALESCE" : "IFMISSINGORNULL"
        return "CASE WHEN \(expression) = '4' THEN '0' ELSE \(coalesce)(\(expression), '0') END"
    }

    mutating func predicate(_ condition: MemorySearch.Condition) -> String {
        let field = dialect.field(condition.field)
        let coalesce = dialect == .sqlite ? "COALESCE" : "IFMISSINGORNULL"
        let present = dialect == .sqlite ? "\(field) IS NOT NULL" : "\(field) IS NOT MISSING"
        let normalized = "\(coalesce)(\(field), '0')"
        switch condition.operation {
        case .exists: return condition.value.boolValue == true ? present : "NOT (\(present))"
        case .eq: return "\(normalized) = \(bind(MemoryFieldIndex.scalar(condition.value)))"
        case .ne: return "\(normalized) <> \(bind(MemoryFieldIndex.scalar(condition.value)))"
        case .oneOf:
            let candidates = condition.value.arrayValue ?? []
            if candidates.isEmpty { return "1 = 0" }
            return "\(normalized) IN (\(candidates.map { bind(MemoryFieldIndex.scalar($0)) }.joined(separator: ", ")))"
        case .gt, .gte, .lt, .lte:
            let comparisons: [MemorySearch.Operator: String] = [.gt: ">", .gte: ">=", .lt: "<", .lte: "<="]
            let `operator` = comparisons[condition.operation, default: "="]
            return "(\(normalized) >= '2' AND \(normalized) < '3' AND \(normalized) \(`operator`) \(bind(MemoryFieldIndex.scalar(condition.value))))"
        }
    }
}

// An engine transaction owns the revision check, document, receipt and version
// changes. Both adapters use the same operations inside their native transaction.
nonisolated protocol MemoryRowTransaction: AnyObject {
    func row(_ key: String, at location: MemoryDatabaseLocation) throws -> MemoryStoreRow?
    func put(_ row: MemoryStoreRow, at location: MemoryDatabaseLocation) throws
    func remove(_ key: String, at location: MemoryDatabaseLocation) throws
    func scan(_ query: MemorySQLQuery, suffix: String) throws -> [MemoryStoreRow]
    func collections(at location: MemoryDatabaseLocation) throws -> [MemoryCollectionSummary]
    func status(at location: MemoryDatabaseLocation) throws -> MemoryStoreStatus
}

nonisolated protocol MemoryRowDatabase: MemoryRowTransaction, Sendable {
    var dialect: MemorySQLQuery.Dialect { get }
    func transaction<T>(_ work: (any MemoryRowTransaction) throws -> T) throws -> T
}

actor EmbeddedMemoryStore: MemoryPhysicalStore {
    private struct Cursor: Codable {
        let signature: Data
        let lastID: String
    }

    private let open: @Sendable () throws -> any MemoryRowDatabase
    private var connection: (any MemoryRowDatabase)?

    init(open: @escaping @Sendable () throws -> any MemoryRowDatabase) {
        self.open = open
    }

    private func database() throws -> any MemoryRowDatabase {
        if let connection { return connection }
        let database = try open()
        connection = database
        return database
    }

    func collections(at location: MemoryDatabaseLocation) throws -> [MemoryCollectionSummary] {
        try database().collections(at: location)
    }

    func status(at location: MemoryDatabaseLocation) throws -> MemoryStoreStatus {
        try database().transaction { try $0.status(at: location) }
    }

    func search(_ request: MemorySearch, at location: MemoryDatabaseLocation) throws -> MemoryDatabasePage {
        let db = try database()
        return try db.transaction { tx in
            let version = try tx.row("version:\(request.collection):", at: location)?.version ?? "empty"
            let filterHash = try MemoryValidation.digest(request.filter)
            let signature = try MemoryValidation.digest([location.key, version, request.collection, filterHash, request.sort.field, String(request.sort.descending)])
            let key = SymmetricKey(data: Data(location.generation.uuidString.utf8))
            func mac(_ id: String) -> Data {
                Data(HMAC<SHA256>.authenticationCode(for: Data((signature + id).utf8), using: key))
            }
            var query = MemorySQLQuery(dialect: db.dialect)
            var conditions = ["location = \(query.bind(location.key))", "kind = 'record'", "col_name = \(query.bind(request.collection))"]
            for condition in try request.conditions() { conditions.append(query.predicate(condition)) }
            let sort = query.sortKey(request.sort.field)
            if let token = request.pageToken {
                guard let data = Data(base64Encoded: token), let cursor = try? JSONDecoder().decode(Cursor.self, from: data),
                      HMAC<SHA256>.isValidAuthenticationCode(cursor.signature, authenticating: Data((signature + cursor.lastID).utf8), using: key),
                      let last = try tx.row("record:\(request.collection):\(cursor.lastID)", at: location)?.record else {
                    throw MemoryDatabaseError.restart
                }
                let fieldKey = MemoryFieldIndex.key(request.sort.field)
                let value = MemoryFieldIndex.fields(for: last)[fieldKey] ?? MemoryFieldIndex.null
                let boundSort = query.bind(value == MemoryFieldIndex.container ? MemoryFieldIndex.null : value)
                let boundID = query.bind(last.id)
                let comparison = request.sort.descending ? "<" : ">"
                conditions.append("(\(sort) \(comparison) \(boundSort) OR (\(sort) = \(boundSort) AND record_id > \(boundID)))")
            }
            let suffix = "WHERE \(conditions.joined(separator: " AND ")) ORDER BY \(sort) \(request.sort.descending ? "DESC" : "ASC"), record_id ASC LIMIT \(request.limit + 1)"
            let rows = try tx.scan(query, suffix: suffix)
            var records: [MemoryDatabaseRecord] = []
            var bytes = 1024
            for record in rows.compactMap(\.record).prefix(request.limit) {
                bytes += try MemoryValidation.canonical(record).count + 1
                if bytes > MemoryValidation.responseBytes { break }
                records.append(record)
            }
            let pageToken = try records.last.flatMap { last in
                records.count < rows.count
                    ? try MemoryValidation.canonical(Cursor(signature: mac(last.id), lastID: last.id)).base64EncodedString() : nil
            }
            return .init(records: records, pageToken: pageToken)
        }
    }

    func insert(_ request: MemoryInsert, at location: MemoryDatabaseLocation) throws -> MemoryInsertReceipt {
        let fingerprint = MemoryFieldIndex.fingerprint(.object([
            "collection": .string(request.collection), "id": request.id.map(JSONValue.string) ?? .null, "document": .object(request.document),
        ]))
        return try database().transaction { tx in
            if let stored = try tx.row("receipt::\(request.requestID)", at: location)?.receipt {
                guard stored.fingerprint == fingerprint else {
                    throw MemoryDatabaseError(.requestConflict, "This request ID was already used with different input.")
                }
                return stored.receipt
            }
            let id = request.id ?? UUID().uuidString
            guard try tx.row("record:\(request.collection):\(id)", at: location) == nil else {
                throw MemoryDatabaseError(.duplicateID, "This ID is already live in the collection.")
            }
            if try tx.row("collection:\(request.collection):", at: location) == nil {
                let summaries = try tx.collections(at: location)
                guard summaries.count < MemoryValidation.maxCollections || summaries.contains(where: { $0.name == request.collection }) else {
                    throw MemoryValidation.invalid("The database exceeds 200 memory collections.")
                }
                try tx.put(.init(collection: request.collection), at: location)
            }
            let record = MemoryDatabaseRecord(id: id, revision: UUID().uuidString, document: request.document)
            let receipt = MemoryInsertReceipt(id: record.id, revision: record.revision)
            try tx.put(.init(record: record, collection: request.collection), at: location)
            try tx.put(.init(receipt: .init(fingerprint: fingerprint, receipt: receipt), requestID: request.requestID), at: location)
            try Self.advance(request.collection, tx: tx, location: location)
            return receipt
        }
    }

    func update(_ request: MemoryUpdate, at location: MemoryDatabaseLocation) throws -> MemoryDatabaseRecord {
        try database().transaction { tx in
            guard let current = try tx.row("record:\(request.collection):\(request.id)", at: location)?.record else { throw MemoryDatabaseError.missing }
            guard current.revision == request.revision else { throw MemoryDatabaseError.conflict(current.revision) }
            let record = MemoryDatabaseRecord(id: request.id, revision: UUID().uuidString, document: try request.applying(to: current.document))
            try tx.put(.init(record: record, collection: request.collection), at: location)
            try Self.advance(request.collection, tx: tx, location: location)
            return record
        }
    }

    func delete(_ request: MemoryDelete, at location: MemoryDatabaseLocation) throws -> MemoryInsertReceipt {
        try database().transaction { tx in
            let key = "record:\(request.collection):\(request.id)"
            guard let record = try tx.row(key, at: location)?.record else { throw MemoryDatabaseError.missing }
            guard record.revision == request.revision else { throw MemoryDatabaseError.conflict(record.revision) }
            try tx.remove(key, at: location)
            try Self.advance(request.collection, tx: tx, location: location)
            return .init(id: record.id, revision: record.revision)
        }
    }

    private static func advance(_ collection: String, tx: any MemoryRowTransaction, location: MemoryDatabaseLocation) throws {
        try tx.put(.init(versionFor: collection), at: location)
        try tx.put(.init(versionFor: ""), at: location)
    }

    func rows(after key: String?, limit: Int, at location: MemoryDatabaseLocation) throws -> [MemoryStoreRow] {
        let db = try database()
        var query = MemorySQLQuery(dialect: db.dialect)
        let scope = query.bind(location.key)
        let after = query.bind(key ?? "")
        return try db.scan(query, suffix: "WHERE location = \(scope) AND kind <> 'version' AND store_key > \(after) ORDER BY store_key LIMIT \(limit)")
    }

    func stage(_ rows: [MemoryStoreRow], at location: MemoryDatabaseLocation) throws {
        try database().transaction { tx in
            let summaries = try tx.collections(at: location)
            let names = Set(summaries.map(\.name)).union(rows.filter { $0.kind == .record || $0.kind == .collection }.map(\.collection))
            guard names.count <= MemoryValidation.maxCollections else { throw MemoryValidation.invalid("The destination exceeds 200 memory collections.") }
            for row in rows { try tx.put(row, at: location) }
            for name in Set(rows.filter { $0.kind == .record }.map(\.collection)) {
                try tx.put(.init(versionFor: name), at: location)
            }
            if !rows.isEmpty { try tx.put(.init(versionFor: ""), at: location) }
        }
    }

    func discard(_ location: MemoryDatabaseLocation) throws {
        let db = try database()
        var query = MemorySQLQuery(dialect: db.dialect)
        let scope = query.bind(location.key)
        while try db.transaction({ tx in
            let rows = try tx.scan(query, suffix: "WHERE location = \(scope) ORDER BY store_key LIMIT 100")
            for row in rows { try tx.remove(row.key, at: location) }
            return !rows.isEmpty
        }) {}
    }
}
