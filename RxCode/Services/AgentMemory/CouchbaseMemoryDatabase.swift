import CouchbaseLiteSwift
import Foundation
import RxCodeCore

// The SDK connection is used synchronously by one EmbeddedMemoryStore actor.
nonisolated final class CouchbaseMemoryDatabase: MemoryRowDatabase, @unchecked Sendable {
    private let database: Database
    private let records: CouchbaseLiteSwift.Collection
    let dialect = MemorySQLQuery.Dialect.couchbase

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var configuration = DatabaseConfiguration()
        configuration.directory = directory.path
        database = try Database(name: "memory-v1", config: configuration)
        records = try database.defaultCollection()
        try records.createIndex(withName: "memory_rows", config: ValueIndexConfiguration(["location", "kind", "col_name", "store_key"]))
    }

    deinit { try? database.close() }

    func transaction<T>(_ work: (any MemoryRowTransaction) throws -> T) throws -> T {
        var result: T?
        var workError: Error?
        do {
            try database.inBatch {
                do { result = try work(self) }
                catch {
                    workError = error
                    throw error
                }
            }
        } catch { throw workError ?? error }
        guard let result else { throw MemoryDatabaseError(.unavailable, "Couchbase Lite did not finish its transaction.") }
        return result
    }

    func row(_ key: String, at location: MemoryDatabaseLocation) throws -> MemoryStoreRow? {
        guard let doc = try records.document(id: documentID(key, at: location)) else { return nil }
        return try decode(doc.string(forKey: "payload"))
    }

    func put(_ row: MemoryStoreRow, at location: MemoryDatabaseLocation) throws {
        let id = try documentID(row.key, at: location)
        let doc = try records.document(id: id)?.toMutable() ?? MutableDocument(id: id)
        doc.setString(location.key, forKey: "location")
        doc.setString(row.key, forKey: "store_key")
        doc.setString(row.kind.rawValue, forKey: "kind")
        doc.setString(row.collection, forKey: "col_name")
        doc.setString(row.id, forKey: "record_id")
        doc.setValue(row.record.map(MemoryFieldIndex.fields(for:)) ?? [:], forKey: "fields")
        doc.setString(String(decoding: try MemoryValidation.canonical(row), as: UTF8.self), forKey: "payload")
        guard try records.save(document: doc, concurrencyControl: .failOnConflict) else { throw MemoryDatabaseError.busy }
    }

    func remove(_ key: String, at location: MemoryDatabaseLocation) throws {
        if let doc = try records.document(id: documentID(key, at: location)),
           try !records.delete(document: doc, concurrencyControl: .failOnConflict) {
            throw MemoryDatabaseError.busy
        }
    }

    func scan(_ query: MemorySQLQuery, suffix: String) throws -> [MemoryStoreRow] {
        try select("SELECT payload FROM _ \(suffix)", query.bindings) { try decode($0.string(forKey: "payload")) }
    }

    func collections(at location: MemoryDatabaseLocation) throws -> [MemoryCollectionSummary] {
        try select("SELECT col_name, SUM(CASE WHEN kind = 'record' THEN 1 ELSE 0 END) AS total FROM _ WHERE location = $p1 AND kind IN ('record', 'collection') GROUP BY col_name ORDER BY col_name", [location.key]) {
            .init(name: $0.string(forKey: "col_name") ?? "", count: $0.int(forKey: "total"))
        }
    }

    func status(at location: MemoryDatabaseLocation) throws -> MemoryStoreStatus {
        let counts = try select("SELECT kind, COUNT(*) AS total FROM _ WHERE location = $p1 GROUP BY kind", [location.key]) {
            ($0.string(forKey: "kind") ?? "", $0.int(forKey: "total"))
        }
        let version = try row("version::", at: location)?.version
        return .init(records: counts.first(where: { $0.0 == "record" })?.1 ?? 0,
                     receipts: counts.first(where: { $0.0 == "receipt" })?.1 ?? 0, version: version, collections: try collections(at: location).count)
    }

    private func documentID(_ key: String, at location: MemoryDatabaseLocation) throws -> String {
        try MemoryValidation.digest([location.key, key])
    }

    private func select<T>(_ sql: String, _ bindings: [String], _ map: (CouchbaseLiteSwift.Result) throws -> T) throws -> [T] {
        let query = try database.createQuery(sql)
        let params = Parameters()
        for (index, value) in bindings.enumerated() { params.setString(value, forName: "p\(index + 1)") }
        query.parameters = params
        return try query.execute().map(map)
    }

    private func decode(_ payload: String?) throws -> MemoryStoreRow {
        guard let payload else { throw MemoryDatabaseError(.unavailable, "Couchbase Lite returned a memory row without its payload.") }
        return try JSONDecoder().decode(MemoryStoreRow.self, from: Data(payload.utf8))
    }
}
