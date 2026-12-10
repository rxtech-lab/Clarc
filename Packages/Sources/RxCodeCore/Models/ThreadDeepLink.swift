import Foundation

/// A conversation on the workspace that supplied the link.
public struct ThreadDeepLink: Equatable, Sendable {
    public let sessionID: String
    public let projectID: UUID

    public init(sessionID: String, projectID: UUID) {
        self.sessionID = sessionID
        self.projectID = projectID
    }

    public var url: URL {
        var components = URLComponents()
        components.scheme = "rxcode"
        components.host = "thread"
        components.path = "/open"
        components.queryItems = [
            URLQueryItem(name: "sessionId", value: sessionID),
            URLQueryItem(name: "projectId", value: projectID.uuidString),
        ]
        // Parentheses delimit Markdown link destinations.
        components.percentEncodedQuery = components.percentEncodedQuery?
            .replacingOccurrences(of: "(", with: "%28")
            .replacingOccurrences(of: ")", with: "%29")
        return components.url!
    }

    public init?(_ url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "rxcode", components.host == "thread", components.path == "/open",
              let items = components.queryItems else { return nil }
        let sessions = items.filter { $0.name == "sessionId" }
        let projects = items.filter { $0.name == "projectId" }
        guard sessions.count == 1, projects.count == 1,
              let sessionID = sessions.first?.value, !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let project = projects.first?.value, let projectID = UUID(uuidString: project) else { return nil }
        self.init(sessionID: sessionID, projectID: projectID)
    }
}
