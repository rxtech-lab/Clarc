import CryptoKit
import Foundation

public enum MemoryDatabase: String, Codable, Sendable, CaseIterable, Identifiable {
    case sqlite, couchbase, flowcy

    public var id: Self { self }
    public var title: String {
        switch self {
        case .sqlite: "SQLite"
        case .couchbase: "Couchbase Lite"
        case .flowcy: "Flowcy"
        }
    }
}

public struct MemoryDatabaseScope: Codable, Hashable, Sendable {
    public let project: UUID
    public let agent: String

    public init(project: UUID, agent: String) {
        self.project = project
        self.agent = agent
    }

    public var key: String { "\(project.uuidString.lowercased()):\(agent)" }
}

public struct MemoryDatabaseLocation: Codable, Hashable, Sendable {
    public let scope: MemoryDatabaseScope
    public let generation: UUID

    public init(scope: MemoryDatabaseScope, generation: UUID) {
        self.scope = scope
        self.generation = generation
    }

    public var key: String { "\(scope.key):\(generation.uuidString.lowercased())" }
}

public struct MemoryDatabaseError: Error, LocalizedError, Codable, Equatable, Sendable {
    public enum Code: String, Codable, Sendable {
        case invalid, missing, revisionConflict, duplicateID, requestConflict, restartSearch
        case projectRequired, unavailable, signInRequired, mappingRequired, migrationInProgress
        case migrationConflict, unknownOutcome
    }

    public let code: Code
    public let message: String
    public let currentRevision: String?
    public var errorDescription: String? { message }

    public init(_ code: Code, _ message: String, currentRevision: String? = nil) {
        self.code = code
        self.message = message
        self.currentRevision = currentRevision
    }

    public static let restart = Self(.restartSearch, "The collection or its active database changed. Restart the search without a page token.")
    public static let missing = Self(.missing, "The memory record does not exist.")
    public static let busy = Self(.migrationInProgress, "Memory migration is verifying the destination. Retry this write shortly.")
    public static func conflict(_ revision: String) -> Self {
        Self(.revisionConflict, "The record has changed. Reread it before retrying. Current revision: \(revision).", currentRevision: revision)
    }
}

public struct MemoryDatabaseRecord: Codable, Equatable, Sendable {
    public let id: String
    public let revision: String
    public let document: [String: JSONValue]

    public init(id: String, revision: String, document: [String: JSONValue]) {
        self.id = id
        self.revision = revision
        self.document = document
    }
}

public struct MemoryInsertReceipt: Codable, Equatable, Sendable {
    public let id: String
    public let revision: String

    public init(id: String, revision: String) {
        self.id = id
        self.revision = revision
    }
}

public struct MemoryDatabasePage: Codable, Sendable {
    public let records: [MemoryDatabaseRecord]
    public let pageToken: String?

    public init(records: [MemoryDatabaseRecord], pageToken: String?) {
        self.records = records
        self.pageToken = pageToken
    }
}

public struct MemoryCollectionSummary: Codable, Sendable {
    public let name: String
    public let count: Int

    public init(name: String, count: Int) {
        self.name = name
        self.count = count
    }
}

public protocol MemoryDocumentStore: Sendable {
    func collections(at location: MemoryDatabaseLocation) async throws -> [MemoryCollectionSummary]
    func search(_ query: MemorySearch, at location: MemoryDatabaseLocation) async throws -> MemoryDatabasePage
    func insert(_ request: MemoryInsert, at location: MemoryDatabaseLocation) async throws -> MemoryInsertReceipt
    func update(_ request: MemoryUpdate, at location: MemoryDatabaseLocation) async throws -> MemoryDatabaseRecord
    func delete(_ request: MemoryDelete, at location: MemoryDatabaseLocation) async throws -> MemoryInsertReceipt
}

public struct MemoryInsert: Codable, Sendable {
    public let collection: String
    public let requestID: String
    public let id: String?
    public let document: [String: JSONValue]

    public init(collection: String, requestID: String, id: String?, document: [String: JSONValue]) throws {
        try MemoryValidation.name(collection)
        try MemoryValidation.name(requestID)
        if let id { try MemoryValidation.name(id) }
        try MemoryValidation.document(document)
        self.collection = collection
        self.requestID = requestID
        self.id = id
        self.document = document
    }
}

public struct MemoryUpdate: Codable, Sendable {
    public let collection: String
    public let id: String
    public let revision: String
    public let set: [String: JSONValue]
    public let unset: [String]

    public init(collection: String, id: String, revision: String, set: [String: JSONValue], unset: [String]) throws {
        try MemoryValidation.name(collection)
        try MemoryValidation.name(id)
        try MemoryValidation.name(revision)
        let paths = (Array(set.keys) + unset).sorted()
        guard (1...32).contains(paths.count) else { throw MemoryValidation.invalid("Provide between 1 and 32 edit paths.") }
        for (index, path) in paths.enumerated() {
            try MemoryValidation.path(path, canUseID: false)
            if paths.dropFirst(index + 1).contains(where: { $0 == path || $0.hasPrefix(path + ".") }) {
                throw MemoryValidation.invalid("Edit paths overlap.")
            }
        }
        try MemoryValidation.document(set, editPaths: true)
        self.collection = collection
        self.id = id
        self.revision = revision
        self.set = set
        self.unset = unset
    }

    public func applying(to document: [String: JSONValue]) throws -> [String: JSONValue] {
        var result = document
        for (path, value) in set { try Self.apply(value, to: &result, path: path.split(separator: ".")[...]) }
        for path in unset { try Self.apply(nil, to: &result, path: path.split(separator: ".")[...]) }
        try MemoryValidation.document(result)
        return result
    }

    private static func apply(_ value: JSONValue?, to document: inout [String: JSONValue], path: ArraySlice<Substring>) throws {
        guard let segment = path.first else { return }
        let key = String(segment)
        if path.count == 1 {
            document[key] = value
        } else if document[key] == nil && value == nil {
            return
        } else {
            guard var nested = document[key]?.objectValue ?? (document[key] == nil ? [:] : nil) else {
                throw MemoryValidation.invalid("An edit path crosses a field that is not an object.")
            }
            try apply(value, to: &nested, path: path.dropFirst())
            document[key] = .object(nested)
        }
    }
}

public struct MemoryDelete: Codable, Sendable {
    public let collection: String
    public let id: String
    public let revision: String

    public init(collection: String, id: String, revision: String) throws {
        try MemoryValidation.name(collection)
        try MemoryValidation.name(id)
        try MemoryValidation.name(revision)
        self.collection = collection
        self.id = id
        self.revision = revision
    }
}

public enum MemoryValidation {
    public static let documentBytes = 16 * 1024
    public static let responseBytes = 96 * 1024
    public static let maxCollections = 200

    public static func invalid(_ message: String) -> MemoryDatabaseError { .init(.invalid, message) }

    public static func name(_ value: String) throws {
        guard (1...100).contains(value.utf8.count), value.utf8.allSatisfy({
            (48...57).contains($0) || letter($0) || $0 == 45 || $0 == 95
        }) else { throw invalid("Collection names, IDs and revisions must use 1–100 ASCII letters, digits, underscores or hyphens.") }
    }

    public static func path(_ value: String, canUseID: Bool = true) throws {
        let segments = value.split(separator: ".", omittingEmptySubsequences: false)
        if canUseID && value == "_id" { return }
        guard (1...8).contains(segments.count), segments.first != "_id", segments.allSatisfy({ field(String($0)) }) else {
            throw invalid("Invalid field path. Use named object fields and up to eight path segments.")
        }
    }

    private static func letter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) }

    private static func field(_ value: String) -> Bool {
        let bytes = value.utf8
        guard (1...64).contains(bytes.count), let first = bytes.first, letter(first) || first == 95 else { return false }
        return bytes.allSatisfy { letter($0) || (48...57).contains($0) || $0 == 95 || $0 == 45 }
    }

    public static func document(_ document: [String: JSONValue], editPaths: Bool = false) throws {
        guard document["_id"] == nil else { throw invalid("Pass _id separately. A record ID cannot be edited.") }
        if editPaths {
            for (key, value) in document {
                try validate(value, depth: key.split(separator: ".").count)
            }
        } else {
            try validate(.object(document), depth: 0)
        }
        guard try canonical(document).count <= documentBytes else { throw invalid("Memory documents can contain at most 16 KiB of JSON.") }
    }

    private static func validate(_ value: JSONValue, depth: Int) throws {
        guard depth <= 8 else { throw invalid("Memory documents can have at most eight levels of nesting.") }
        switch value {
        case .object(let object):
            for (key, value) in object {
                guard field(key) else { throw invalid("Invalid document field name: \(key).") }
                try validate(value, depth: depth + 1)
            }
        case .array(let array):
            for value in array { try validate(value, depth: depth + 1) }
        case .string(let string):
            guard !string.utf8.contains(0) else { throw invalid("A memory string cannot contain a null character.") }
        case .number(let number):
            guard number.isFinite else { throw invalid("Memory numbers must be finite.") }
        default: break
        }
    }

    public static func canonical(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    public static func digest(_ value: some Encodable) throws -> String {
        digestBytes(try canonical(value))
    }

    static func digestBytes(_ data: Data) -> String { hex(SHA256.hash(data: data)) }

    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        let digits = Array("0123456789abcdef".utf8)
        return String(decoding: bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
    }
}
