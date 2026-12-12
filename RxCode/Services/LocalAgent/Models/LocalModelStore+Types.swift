import Foundation

extension LocalModelStore {
    struct Download: Identifiable, Equatable {
        let id: String
        let title: String
        var receivedBytes: Int64
        var totalBytes: Int64
        var fraction: Double { totalBytes > 0 ? Double(receivedBytes) / Double(totalBytes) : 0 }
    }

    enum RuntimeUpdateState: Equatable {
        case unknown
        case checking
        case upToDate
        case available(version: String)
        case failed(String)
    }

    struct Settings: Codable, Equatable {
        /// Minutes without a request before the model is unloaded. 0 = never.
        var idleMinutes: Int = 15
        /// Overrides the hardware-based default when set.
        var contextSize: Int?
        var defaultModelID: String?
        /// The user uninstalled the MLX engine. MLX is linked into RxCode, so
        /// this switches it off rather than deleting files.
        var mlxDisabled = false

        init() {}

        // Tolerant: index files written before a field existed still load.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            idleMinutes = try container.decodeIfPresent(Int.self, forKey: .idleMinutes) ?? 15
            contextSize = try container.decodeIfPresent(Int.self, forKey: .contextSize)
            defaultModelID = try container.decodeIfPresent(String.self, forKey: .defaultModelID)
            mlxDisabled = try container.decodeIfPresent(Bool.self, forKey: .mlxDisabled) ?? false
        }
    }
}
