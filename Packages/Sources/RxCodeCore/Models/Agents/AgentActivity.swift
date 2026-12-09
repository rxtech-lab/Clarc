import Foundation

public enum AgentActivity: String, Codable, Sendable {
    case idle
    /// One of its threads is streaming.
    case working
    /// Waiting on a subagent, background task or teammate.
    case waiting
    /// A job just succeeded.
    case celebrating
    /// A job just failed.
    case failed
}

/// A completed job briefly changes the pet's motion, even if no further updates arrive.
public struct AgentActivitySnapshot: Codable, Equatable, Sendable {
    public let activity: AgentActivity
    public let expiresAt: Date?

    public init(activity: AgentActivity = .idle, expiresAt: Date? = nil) {
        self.activity = activity
        self.expiresAt = expiresAt
    }

    public init(agentId: UUID, isBusy: Bool, jobs: [AgentJob]) {
        if isBusy || jobs.contains(where: { $0.targetAgentId == agentId && $0.status == .running }) {
            self.init(activity: .working)
        } else if jobs.contains(where: { $0.agentId == agentId && $0.status.isActive }) {
            self.init(activity: .waiting)
        } else if let latest = jobs.filter({ $0.agentId == agentId && $0.finishedAt != nil })
            .max(by: { ($0.finishedAt ?? .distantPast) < ($1.finishedAt ?? .distantPast) }),
            let end = latest.finishedAt, latest.status == .succeeded || latest.status == .failed {
            self.init(activity: latest.status == .succeeded ? .celebrating : .failed, expiresAt: end.addingTimeInterval(90))
        } else {
            self.init()
        }
    }

    public func current(at date: Date = .now) -> AgentActivity {
        if let expiresAt, date >= expiresAt { return .idle }
        return activity
    }
}
