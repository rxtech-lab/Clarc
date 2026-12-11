import Foundation

public struct MemorySearch: Codable, Sendable {
    public struct Sort: Codable, Sendable {
        public let field: String
        public let descending: Bool

        public init(field: String, descending: Bool = false) {
            self.field = field
            self.descending = descending
        }
    }

    public enum Operator: String, Sendable {
        case eq = "$eq", ne = "$ne", oneOf = "$in", exists = "$exists"
        case gt = "$gt", gte = "$gte", lt = "$lt", lte = "$lte"
    }

    public struct Condition: Sendable {
        public let field: String
        public let operation: Operator
        public let value: JSONValue
    }

    public let collection: String
    public let filter: [String: JSONValue]
    public let sort: Sort
    public let limit: Int
    public let pageToken: String?

    public init(collection: String, filter: [String: JSONValue] = [:], sort: Sort = .init(field: "_id"), limit: Int = 20, pageToken: String? = nil) throws {
        self.collection = collection
        self.filter = filter
        self.sort = sort
        self.limit = limit
        self.pageToken = pageToken
        try MemoryValidation.name(collection)
        try MemoryValidation.path(sort.field)
        guard (1...100).contains(limit) else { throw MemoryValidation.invalid("Page size must be between 1 and 100.") }
        if let pageToken, pageToken.utf8.count > 512 { throw MemoryDatabaseError.restart }
        _ = try conditions()
    }

    public func conditions() throws -> [Condition] {
        guard filter.count <= 24, try MemoryValidation.canonical(filter).count <= 8 * 1024 else {
            throw MemoryValidation.invalid("The filter exceeds 24 fields or 8 KiB.")
        }
        var result: [Condition] = []
        for (path, value) in filter.sorted(by: { $0.key < $1.key }) {
            try MemoryValidation.path(path)
            let operators = value.objectValue ?? ["$eq": value]
            guard !operators.isEmpty else { throw MemoryValidation.invalid("Whole-object comparisons are unsupported.") }
            for (key, argument) in operators.sorted(by: { $0.key < $1.key }) {
                guard let operation = Operator(rawValue: key) else { throw MemoryValidation.invalid("Unsupported memory operator: \(key).") }
                let valid: Bool = switch operation {
                case .eq, .ne: Self.isScalar(argument)
                case .exists: argument.boolValue != nil
                case .oneOf: argument.arrayValue.map { $0.count <= 32 && $0.allSatisfy(Self.isScalar) } ?? false
                case .gt, .gte, .lt, .lte: argument.numberValue?.isFinite == true
                }
                guard valid else { throw MemoryValidation.invalid("Invalid operand for \(key). Use scalar values for equality and numbers for ranges.") }
                result.append(.init(field: path, operation: operation, value: argument))
            }
        }
        guard result.count <= 32 else { throw MemoryValidation.invalid("Use at most 32 filter conditions.") }
        return result
    }

    private static func isScalar(_ value: JSONValue) -> Bool {
        switch value {
        case .object, .array: false
        case .number(let number): number.isFinite
        default: true
        }
    }
}

/// Portable ASCII keys make binary ordering, scalar types and missing fields
/// behave identically across database collation and JSON implementations.
public enum MemoryFieldIndex {
    public static let null = "0"
    public static let container = "4"

    public static func key(_ path: String) -> String { "f" + MemoryValidation.hex(path.utf8) }

    public static func scalar(_ value: JSONValue) -> String {
        switch value {
        case .null: return null
        case .bool(let value): return value ? "11" : "10"
        case .number(let value):
            let bits = value == 0 ? UInt64(0) : value.bitPattern
            let ordered = bits & (1 << 63) == 0 ? bits ^ (1 << 63) : ~bits
            return "2" + MemoryValidation.hex(withUnsafeBytes(of: ordered.bigEndian, Array.init))
        case .string(let value): return "3" + MemoryValidation.hex(value.utf8)
        case .object, .array: return container
        }
    }

    public static func fields(for record: MemoryDatabaseRecord) -> [String: String] {
        var result = [key("_id"): scalar(.string(record.id))]
        func add(_ object: [String: JSONValue], prefix: String) {
            for (name, value) in object {
                let path = prefix + name
                result[key(path)] = scalar(value)
                if let nested = value.objectValue { add(nested, prefix: path + ".") }
            }
        }
        add(record.document, prefix: "")
        return result
    }
}

public extension MemoryFieldIndex {
    static func fingerprint(_ value: JSONValue) -> String {
        MemoryValidation.digestBytes(Data(canonical(value).utf8))
    }

    private static func canonical(_ value: JSONValue) -> String {
        switch value {
        case .array(let items):
            return "a\(items.count):" + items.map(canonical).joined()
        case .object(let fields):
            return "o\(fields.count):" + fields.keys.sorted().map { key in
                canonical(.string(key)) + canonical(fields[key] ?? .null)
            }.joined()
        default:
            let key = scalar(value)
            return "s\(key.utf8.count):" + key
        }
    }
}

