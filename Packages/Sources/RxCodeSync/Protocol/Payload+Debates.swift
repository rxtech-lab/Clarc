import Foundation
import RxCodeCore

public enum DebateRequest: Codable, Sendable {
    case models
    case create(id: UUID, projectID: UUID, goal: String, planner: AgentModel, host: AgentModel?, reviewers: [DebateReviewer])
    case read(sessionID: String, knownRevision: UUID?)
    case image(sessionID: String, imageID: UUID)
    case updateHost(sessionID: String, host: AgentModel?)
    case updateReviewer(sessionID: String, reviewer: DebateReviewer)
    case message(sessionID: String, id: UUID, text: String)
    /// Stops the speaker who is responding. Older Macs reject this request.
    case stop(sessionID: String)
    /// Continues an interrupted debate. Older Macs reject this request.
    case resume(sessionID: String)
    /// Approves a plan version and starts its implementation in a new thread.
    /// Replies with the new thread's `SessionSummary`. Older Macs reject this request.
    case implement(sessionID: String, versionID: UUID, model: AgentModel, effort: String?)
}

public typealias DebateReviewer = PlanReviewer

public struct DebateMessage: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let speaker: String
    public let model: String?
    /// The contribution as recorded. A plan-writing turn contains the whole plan.
    public let text: String
    /// Markdown shown in the debate: briefings instead of full plans, and review
    /// commentary with unapplied suggestions. Absent from older Macs.
    public let display: String?
    /// The plan version this contribution produced.
    public let versionID: UUID?
    public let tools: [ToolCall]?

    public var isUser: Bool { model == nil }

    public init(id: UUID, speaker: String, model: String?, text: String, display: String? = nil,
                versionID: UUID? = nil, tools: [ToolCall]? = nil) {
        self.id = id
        self.speaker = speaker
        self.model = model
        self.text = text
        self.display = display
        self.versionID = versionID
        self.tools = tools
    }
}

public struct DebatePlanVersion: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let title: String
    public let markdown: String
    /// Scene pictures as Markdown, shown in place of the plan's storyboard block. Nil until they are drawn.
    public let storyboard: String?

    public init(id: UUID, title: String, markdown: String, storyboard: String? = nil) {
        self.id = id
        self.title = title
        self.markdown = markdown
        self.storyboard = storyboard
    }
}

public struct DebateSnapshot: Codable, Sendable {
    public let goal: String
    public let revision: UUID
    public let messages: [DebateMessage]?
    public let speaker: String?
    public let liveText: String?
    public let error: String?
    public let approved: Bool
    /// Sent with `messages` when the revision changed. Absent from older Macs.
    public let versions: [DebatePlanVersion]?
    public let approvedVersionID: UUID?
    public let speakerModel: String?
    /// Debate Markdown for the live turn. `liveText` is the plan while it is written.
    public let liveDisplay: String?
    public let liveTools: [ToolCall]?
    public let liveWritesPlan: Bool?
    public let canResume: Bool?
    /// True once the debate has finished a plan that can be implemented.
    public let canImplement: Bool?
    /// The planner model, suggested for the implementation.
    public let planner: AgentModel?
    public let hostOverride: AgentModel?
    /// Absent on Macs that predate host editing.
    public let canEditHost: Bool?
    /// Editable reviewer seats. Absent for closed debates and older Macs.
    public let reviewers: [DebateReviewer]?
    /// Threads implementing this plan, newest first.
    public let implementationThreadIDs: [String]?

    public init(goal: String, revision: UUID, messages: [DebateMessage]?, speaker: String?,
                liveText: String?, error: String?, approved: Bool, versions: [DebatePlanVersion]? = nil,
                approvedVersionID: UUID? = nil, speakerModel: String? = nil, liveDisplay: String? = nil,
                liveTools: [ToolCall]? = nil, liveWritesPlan: Bool? = nil, canResume: Bool? = nil,
                canImplement: Bool? = nil, planner: AgentModel? = nil, implementationThreadIDs: [String]? = nil,
                reviewers: [DebateReviewer]? = nil, hostOverride: AgentModel? = nil, canEditHost: Bool? = nil) {
        self.hostOverride = hostOverride
        self.canEditHost = canEditHost
        self.reviewers = reviewers
        self.goal = goal
        self.revision = revision
        self.messages = messages
        self.speaker = speaker
        self.liveText = liveText
        self.error = error
        self.approved = approved
        self.versions = versions
        self.approvedVersionID = approvedVersionID
        self.speakerModel = speakerModel
        self.liveDisplay = liveDisplay
        self.liveTools = liveTools
        self.liveWritesPlan = liveWritesPlan
        self.canResume = canResume
        self.canImplement = canImplement
        self.planner = planner
        self.implementationThreadIDs = implementationThreadIDs
    }
}
