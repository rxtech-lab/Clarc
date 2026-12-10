import Foundation
import RxCodeCore
import SQLite3

// The connection belongs to one EmbeddedMemoryStore actor. FULLMUTEX also
// protects SQLite cleanup when the store is released on another executor.
nonisolated final class SQLiteMemoryDatabase: MemoryRowDatabase, @unchecked Sendable {
    private let connection: OpaquePointer
    let dialect = MemorySQLQuery.Dialect.sqlite

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let path = directory.appendingPathComponent("documents-v1.sqlite3").path
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw MemoryDatabaseError(.unavailable, "Could not open the SQLite memory database.")
        }
        self.connection = handle
        sqlite3_busy_timeout(handle, 5000)
        try execute("PRAGMA journal_mode = WAL")
        try execute("""
            CREATE TABLE IF NOT EXISTS memory (
                location TEXT NOT NULL,
                store_key TEXT NOT NULL,
                kind TEXT NOT NULL,
                col_name TEXT NOT NULL,
                record_id TEXT NOT NULL,
                fields TEXT NOT NULL,
                payload TEXT NOT NULL,
                PRIMARY KEY (location, store_key)
            ) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS memory_collection ON memory(location, kind, col_name, record_id);
            """)
    }

    deinit { sqlite3_close(connection) }

    func transaction<T>(_ work: (any MemoryRowTransaction) throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try work(self)
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func row(_ key: String, at location: MemoryDatabaseLocation) throws -> MemoryStoreRow? {
        try select("SELECT payload FROM memory WHERE location = ? AND store_key = ?", [location.key, key], decode).first
    }

    func put(_ row: MemoryStoreRow, at location: MemoryDatabaseLocation) throws {
        let fields = row.record.map(MemoryFieldIndex.fields(for:)) ?? [:]
        let bindings = [location.key, row.key, row.kind.rawValue, row.collection, row.id,
                        String(decoding: try MemoryValidation.canonical(fields), as: UTF8.self),
                        String(decoding: try MemoryValidation.canonical(row), as: UTF8.self)]
        try statement("""
            INSERT INTO memory VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(location, store_key) DO UPDATE SET fields = excluded.fields, payload = excluded.payload
            """, bindings) { statement in
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure() }
        }
    }

    func remove(_ key: String, at location: MemoryDatabaseLocation) throws {
        try statement("DELETE FROM memory WHERE location = ? AND store_key = ?", [location.key, key]) { statement in
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure() }
        }
    }

    func scan(_ query: MemorySQLQuery, suffix: String) throws -> [MemoryStoreRow] {
        try select("SELECT payload FROM memory \(suffix)", query.bindings, decode)
    }

    func collections(at location: MemoryDatabaseLocation) throws -> [MemoryCollectionSummary] {
        try select("SELECT col_name, COUNT(*) FILTER (WHERE kind = 'record') FROM memory WHERE location = ? AND kind IN ('record', 'collection') GROUP BY col_name ORDER BY col_name", [location.key]) {
            .init(name: String(cString: sqlite3_column_text($0, 0)), count: Int(sqlite3_column_int64($0, 1)))
        }
    }

    func status(at location: MemoryDatabaseLocation) throws -> MemoryStoreStatus {
        let counts = try select("SELECT COUNT(*) FILTER (WHERE kind = 'record'), COUNT(*) FILTER (WHERE kind = 'receipt') FROM memory WHERE location = ?", [location.key]) {
            (Int(sqlite3_column_int64($0, 0)), Int(sqlite3_column_int64($0, 1)))
        }
        let version = try row("version::", at: location)?.version
        return .init(records: counts.first?.0 ?? 0, receipts: counts.first?.1 ?? 0, version: version, collections: try collections(at: location).count)
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }

    private func statement<T>(_ sql: String, _ bindings: [String], _ work: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &handle, nil) == SQLITE_OK, let handle else { throw failure() }
        defer { sqlite3_finalize(handle) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in bindings.enumerated() {
            guard sqlite3_bind_text(handle, Int32(index + 1), value, -1, transient) == SQLITE_OK else { throw failure() }
        }
        return try work(handle)
    }

    private func select<T>(_ sql: String, _ bindings: [String], _ map: (OpaquePointer) throws -> T) throws -> [T] {
        try statement(sql, bindings) { handle in
            var rows: [T] = []
            while true {
                switch sqlite3_step(handle) {
                case SQLITE_ROW: rows.append(try map(handle))
                case SQLITE_DONE: return rows
                default: throw failure()
                }
            }
        }
    }

    private func decode(_ statement: OpaquePointer) throws -> MemoryStoreRow {
        let count = Int(sqlite3_column_bytes(statement, 0))
        guard let bytes = sqlite3_column_blob(statement, 0) else { throw failure() }
        return try JSONDecoder().decode(MemoryStoreRow.self, from: Data(bytes: bytes, count: count))
    }

    private func failure() -> MemoryDatabaseError {
        .init(.unavailable, "SQLite memory database error (\(sqlite3_extended_errcode(connection))).")
    }
}
