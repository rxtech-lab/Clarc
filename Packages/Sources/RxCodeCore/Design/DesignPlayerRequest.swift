import Foundation

/// Only UUIDs cross the URL boundary. Both processes derive filenames inside the player's sandbox.
public struct DesignPlayerRequest: Codable, Equatable, Sendable {
    public static let bundleID = "app.rxlab.flowcy.design-player"
    public let request: UUID
    public let plan: UUID
    public let version: UUID

    public init(plan: UUID, version: UUID, request: UUID = UUID()) {
        self.request = request
        self.plan = plan
        self.version = version
    }

    public init?(url: URL) {
        guard url.scheme == "rxcode-design-player", url.host == "load",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func uuid(_ name: String) -> UUID? { items.first { $0.name == name }?.value.flatMap(UUID.init(uuidString:)) }
        guard let plan = uuid("plan"), let version = uuid("version"), let request = uuid("request") else { return nil }
        self.init(plan: plan, version: version, request: request)
    }

    public var url: URL {
        URL(string: "rxcode-design-player://load?plan=\(plan)&version=\(version)&request=\(request)")!
    }
    public func directory(in documents: URL) -> URL { documents.appending(path: "Designs/\(plan)") }
    public func designFile(in documents: URL) -> URL { directory(in: documents).appending(path: "\(version).json") }
    public func acknowledgment(in documents: URL) -> URL { directory(in: documents).appending(path: "\(request).ack") }
    public static func displayFile(in documents: URL) -> URL { documents.appending(path: "Designs/display.json") }

    public struct Display: Codable, Equatable, Sendable {
        public let loaded: DesignPlayerRequest
        public let screenID: String
        public init(loaded: DesignPlayerRequest, screenID: String) { self.loaded = loaded; self.screenID = screenID }
    }
}

