import Foundation
import RxCodeCore
import RxCodeSync

/// Deterministic test data served by `MockRelayServer`.
///
/// Two projects, two threads each, one branch briefing per project, and a few
/// plain-text messages per thread — enough to drive the briefing and projects
/// navigation flows the UI tests exercise.
nonisolated struct MockFixtures: Sendable {

    let projects: [Project]
    let sessions: [SessionSummary]
    let branchBriefings: [MobileBranchBriefing]
    let briefingPlans: [CodingPlanActivity]
    let briefingDocuments: [MobileBriefingDocument]
    let threadSummaries: [MobileThreadSummary]
    /// Full message list keyed by session id.
    let messagesBySession: [String: [ChatMessage]]
    var voiceCalls: VoiceCallCapabilities?
    var agentHub: AgentHubSnapshot?

    /// Builds a `snapshot` payload for whichever session the app is asking
    /// about. When `activeSessionID` has fixture messages they are embedded as
    /// the active page; otherwise the app just gets the project/thread lists.
    func snapshot(activeSessionID: String?) -> SnapshotPayload {
        let messages = activeSessionID.flatMap { messagesBySession[$0] }
        return SnapshotPayload(
            projects: projects,
            sessions: sessions,
            branchBriefings: branchBriefings,
            briefingPlans: briefingPlans,
            briefingDocuments: briefingDocuments,
            threadSummaries: threadSummaries,
            settings: nil,
            activeSessionID: activeSessionID,
            activeSessionMessages: messages,
            activeSessionHasMore: false,
            projectBranches: nil,
            usage: nil,
            hostMetrics: nil,
            runProfiles: nil,
            runTasks: nil,
            webProxy: nil
        )
    }

    /// The standard fixture set used by every UI test.
    static func standard(includeToolActivity: Bool = false, includePlan: Bool = false, supportsCalls: Bool = false) -> MockFixtures {
        let projectAlpha = UUID(uuidString: "A0000000-0000-0000-0000-000000000001")!
        let projectBeta = UUID(uuidString: "B0000000-0000-0000-0000-000000000002")!
        let branch = "main"
        // Fixed timestamp keeps every encoded payload byte-stable across runs.
        let now = Date(timeIntervalSince1970: 1_716_000_000)

        let projects = [
            Project(id: projectAlpha, name: "Project Alpha", path: "/tmp/project-alpha"),
            Project(id: projectBeta, name: "Project Beta", path: "/tmp/project-beta"),
        ]

        struct ThreadSpec {
            let sessionId: String
            let projectId: UUID
            let title: String
        }
        let specs = [
            ThreadSpec(sessionId: "sess-alpha-1", projectId: projectAlpha, title: "Alpha Thread One"),
            ThreadSpec(sessionId: "sess-alpha-2", projectId: projectAlpha, title: "Alpha Thread Two"),
            ThreadSpec(sessionId: "sess-beta-1", projectId: projectBeta, title: "Beta Thread One"),
            ThreadSpec(sessionId: "sess-beta-2", projectId: projectBeta, title: "Beta Thread Two"),
        ]

        let sessions = specs.map { spec in
            SessionSummary(
                id: spec.sessionId,
                projectId: spec.projectId,
                title: spec.title,
                updatedAt: now,
                isPinned: false,
                isArchived: false, voiceProvider: supportsCalls ? .codex : nil
            )
        }

        let threadSummaries = specs.map { spec in
            MobileThreadSummary(
                sessionId: spec.sessionId,
                projectId: spec.projectId,
                branch: branch,
                title: spec.title,
                summary: "Summary of \(spec.title).",
                updatedAt: now
            )
        }

        let branchBriefings = [
            MobileBranchBriefing(
                projectId: projectAlpha,
                branch: branch,
                briefing: "Briefing for Project Alpha on main.",
                updatedAt: now
            ),
            MobileBranchBriefing(
                projectId: projectBeta,
                branch: branch,
                briefing: "Briefing for Project Beta on main.",
                updatedAt: now
            ),
        ]

        let briefingDocuments = [
            MobileBriefingDocument(
                id: UUID(uuidString: "C0000000-0000-0000-0000-000000000003")!,
                title: "Published Weekly Briefing",
                format: "markdown",
                projectId: nil,
                createdAt: now,
                updatedAt: now
            ),
        ]

        var messagesBySession: [String: [ChatMessage]] = [:]
        for spec in specs {
            messagesBySession[spec.sessionId] = [
                ChatMessage(
                    role: .user,
                    content: "Hello from \(spec.title).",
                    timestamp: now
                ),
                ChatMessage(
                    role: .assistant,
                    content: "Assistant reply inside \(spec.title).",
                    isResponseComplete: true,
                    timestamp: now
                ),
                ChatMessage(
                    role: .user,
                    content: "Follow-up question in \(spec.title).",
                    timestamp: now
                ),
            ]
        }

        if includeToolActivity {
            let records = (1...100).map { index in
                ["title": "Task \(index): verified readable tool output.",
                 "status": index == 100 ? "END OF TOOL RESULT" : "backlog"]
            }
            let longResult = String(decoding: try! JSONEncoder().encode(records), as: UTF8.self)
            // Keep the shell output distinct from the paginated structured input.
            let longInput = try! JSONDecoder().decode(JSONValue.self, from: Data(longResult.utf8))
            for spec in specs {
                messagesBySession[spec.sessionId]?.append(ChatMessage(role: .assistant, blocks: [
                    .toolCall(ToolCall(id: "fixture-read", name: "Read", input: ["path": .string("README.md")], result: "# Project\n\nRead successfully.")),
                    .toolCall(ToolCall(id: "fixture-bash", name: "Bash", input: ["command": .string("build"), "records": longInput], result: "Build finished successfully.")),
                    .toolCall(ToolCall(id: "fixture-error", name: "Search", result: "The requested file was not found.", isError: true))
                ]))
            }
        }

        let briefingPlans = includePlan ? [CodingPlanActivity(
            id: UUID(uuidString: "C0000000-0000-0000-0000-000000000003")!,
            threadID: "sess-alpha-1", projectID: projectAlpha, title: "Plugin discovery plan", goal: "",
            branch: "main", createdAt: now, updatedAt: now, planningStatus: "ready",
            implementationStatus: "unimplemented", implementationEvidence: "Implementation has not started.",
            implementationThreadID: nil, currentVersionID: nil, currentVersionTitle: "Plugin manifest",
            approvedVersionID: nil, versionCount: 3, featureExcerpt: "- Discover installed plugins"
        )] : []

        return MockFixtures(
            projects: projects,
            sessions: sessions,
            branchBriefings: branchBriefings,
            briefingPlans: briefingPlans,
            briefingDocuments: briefingDocuments,
            threadSummaries: threadSummaries,
            messagesBySession: messagesBySession, voiceCalls: supportsCalls ? .init(outgoing: true, incoming: false) : nil
        )
    }
}
