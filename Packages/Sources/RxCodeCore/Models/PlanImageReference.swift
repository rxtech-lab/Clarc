import Foundation

public nonisolated struct PlanImageReference: Sendable, Hashable {
    public let url: URL
    public let id: UUID

    /// The mobile client requests only a plan and image ID. A path from
    /// Markdown is never used to select a file on the paired Mac.
    public static func images(in markdown: String, planID: UUID) -> Set<Self> {
        guard markdown.contains("/RxCode/PlanImages/") else { return [] }
        let links = markdown.matches(of: #/!\[[^\]\n]*\]\((file:///[^\s()]+/RxCode/PlanImages/([\da-fA-F-]+)/([\da-fA-F-]+)\.jpg)\)/#)
        return Set(links.compactMap { link in
            guard UUID(uuidString: String(link.2)) == planID,
                  let id = UUID(uuidString: String(link.3)), let url = URL(string: String(link.1)) else { return nil }
            return Self(url: url, id: id)
        })
    }
}
