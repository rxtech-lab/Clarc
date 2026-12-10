import Foundation

/// Describes the checkpoints that an extension can configure for a specific engine.
public struct ModelAdapterDeclaration: Codable, Hashable, Sendable {
    public let models: [String]?
    public let family: String?
    public let revisions: [String]?
    public let tasks: [String]
    public let engine: String
    public let engineVersions: [String]

    public init(models: [String]? = nil, family: String? = nil, revisions: [String]? = nil,
                tasks: [String], engine: String, engineVersions: [String]) {
        self.models = models
        self.family = family
        self.revisions = revisions
        self.tasks = tasks
        self.engine = engine
        self.engineVersions = engineVersions
    }

    public func specificity(for request: ModelAdapterRequest) -> Int? {
        guard tasks.contains(request.task), engine == request.engine, engineVersions.contains(request.engineVersion),
              revisions.map({ revisions in request.revision.map(revisions.contains) == true }) ?? true else { return nil }
        if models?.contains(request.modelID) == true { return 2 }
        if let family, family == request.family { return 1 }
        return nil
    }
}

/// Adapter requests carry checkpoint metadata and scalar settings. RxCode retains
/// ownership of prompts, credentials, file paths and execution.
public struct ModelAdapterRequest: Codable, Hashable, Sendable {
    public static let currentVersion = 1

    public let version: Int
    public let modelID: String
    public let family: String?
    public let revision: String?
    public let task: String
    public let engine: String
    public let engineVersion: String
    public let settings: [String: Int]

    public init(modelID: String, family: String?, revision: String?, task: String,
                engine: String, engineVersion: String, settings: [String: Int] = [:]) {
        version = Self.currentVersion
        self.modelID = modelID
        self.family = family
        self.revision = revision
        self.task = task
        self.engine = engine
        self.engineVersion = engineVersion
        self.settings = settings
    }
}

public struct ModelAdapterResponse: Codable, Equatable, Sendable {
    public let version: Int
    /// Identifiers are interpreted by the host. They are never executable names or arguments.
    public let target: String
    public let controls: [ModelAdapterControl]
    public let requiredInputs: [String]
    /// Checkpoint-relative file names. RxCode also verifies the installed checkpoint inventory.
    public let requiredFiles: [String]
    public let requiresAllShards: Bool

    public init(target: String, controls: [ModelAdapterControl], requiredInputs: [String] = [],
                requiredFiles: [String] = [], requiresAllShards: Bool = true) {
        version = ModelAdapterRequest.currentVersion
        self.target = target
        self.controls = controls
        self.requiredInputs = requiredInputs
        self.requiredFiles = requiredFiles
        self.requiresAllShards = requiresAllShards
    }
}

public struct ModelAdapterControl: Codable, Equatable, Sendable {
    public enum Availability: String, Codable, Sendable { case adjustable, fixed, unsupported }

    public let key: String
    public let availability: Availability
    /// Host-approved parameter identifier. Fixed and unsupported controls use no binding.
    public let parameter: String?
    public let defaultValue: Int?
    public let minimum: Int?
    public let maximum: Int?
    public let increment: Int?
    public let reason: String?

    public init(key: String, availability: Availability, parameter: String? = nil,
                defaultValue: Int? = nil, minimum: Int? = nil, maximum: Int? = nil, increment: Int? = nil,
                reason: String? = nil) {
        self.key = key
        self.availability = availability
        self.parameter = parameter
        self.defaultValue = defaultValue
        self.minimum = minimum
        self.maximum = maximum
        self.increment = increment
        self.reason = reason
    }
}
