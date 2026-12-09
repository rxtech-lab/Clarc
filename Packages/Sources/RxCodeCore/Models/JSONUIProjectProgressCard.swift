import Foundation

/// Builds a structured `JSONUISpec` and plain-text summary for a project progress card from actual
/// project and thread records. Task counts and progress bars are shown only when the records
/// contain a supported positive total.
public struct ProjectProgressCardRecord: Sendable, Hashable {
    public struct ThreadRecord: Sendable, Hashable {
        public let id: String
        public let title: String
        public let status: String
        public let tone: String

        public init(id: String, title: String, status: String, tone: String = "info") {
            self.id = id
            self.title = title
            self.status = status
            self.tone = tone
        }
    }

    public let projectID: String
    public let projectName: String
    public let subtitle: String?
    public let completedTasks: Int?
    public let totalTasks: Int?
    public let activeThread: ThreadRecord?
    public let note: String?

    public init(
        projectID: String,
        projectName: String,
        subtitle: String? = nil,
        completedTasks: Int? = nil,
        totalTasks: Int? = nil,
        activeThread: ThreadRecord? = nil,
        note: String? = nil
    ) {
        self.projectID = projectID
        self.projectName = projectName
        self.subtitle = subtitle
        self.completedTasks = completedTasks
        self.totalTasks = totalTasks
        self.activeThread = activeThread
        self.note = note
    }

    /// True only when both completed and total counts are present and `total > 0`.
    public var hasSupportedCounts: Bool {
        guard let completed = completedTasks, let total = totalTasks else { return false }
        return total > 0 && completed >= 0 && completed <= total
    }

    /// Builds a valid `JSONUISpec` and an ordinary plain-text fallback summary for older clients.
    public func build() -> (title: String, spec: JSONUISpec, summary: String) {
        var elements: [String: JSONUIElement] = [:]
        var rootChildren: [String] = []
        var summaryLines: [String] = []

        if let subtitle, !subtitle.isEmpty {
            elements["subtitle"] = JSONUIElement(type: "Text", props: [
                "text": .string(subtitle),
                "tone": .string("muted"),
                "size": .string("small"),
            ])
            rootChildren.append("subtitle")
            summaryLines.append("\(projectName) — \(subtitle)")
        } else {
            summaryLines.append(projectName)
        }

        if hasSupportedCounts, let completed = completedTasks, let total = totalTasks {
            elements["progress"] = JSONUIElement(type: "Progress", props: [
                "label": .string("Tasks"),
                "value": .number(Double(completed)),
                "total": .number(Double(total)),
                "detail": .string("\(completed) of \(total) completed"),
                "tone": .string(completed == total ? "positive" : "accent"),
            ])
            rootChildren.append("progress")
            summaryLines.append("Tasks: \(completed) of \(total) completed.")
        } else if let note, !note.isEmpty {
            elements["status-note"] = JSONUIElement(type: "Text", props: [
                "text": .string(note),
            ])
            rootChildren.append("status-note")
            summaryLines.append(note)
        }

        if hasSupportedCounts, let note, !note.isEmpty {
            elements["status-note"] = JSONUIElement(type: "Text", props: [
                "text": .string(note),
            ])
            rootChildren.append("status-note")
            summaryLines.append(note)
        }

        if let thread = activeThread {
            elements["thread-title"] = JSONUIElement(type: "Text", props: [
                "text": .string(thread.title),
                "weight": .string("semibold"),
            ])
            elements["thread-status"] = JSONUIElement(type: "Badge", props: [
                "text": .string(thread.status),
                "tone": .string(thread.tone),
            ])
            elements["thread-row"] = JSONUIElement(
                type: "Stack",
                props: ["direction": .string("horizontal"), "gap": .string("small")],
                children: ["thread-title", "thread-status"]
            )
            elements["thread-card"] = JSONUIElement(
                type: "Card",
                props: ["title": .string("Active thread")],
                children: ["thread-row"]
            )
            rootChildren.append("thread-card")
            summaryLines.append("Active thread: \(thread.title) (\(thread.status)).")
        }

        var actionChildren: [String] = []
        elements["view-project"] = JSONUIElement(type: "Button", props: [
            "label": .string("View project"),
            "action": .object([
                "type": .string("view_project"),
                "projectId": .string(projectID),
                "title": .string(projectName),
            ]),
        ])
        actionChildren.append("view-project")

        if let thread = activeThread {
            elements["view-thread"] = JSONUIElement(type: "Button", props: [
                "label": .string("View thread"),
                "action": .object([
                    "type": .string("view_thread"),
                    "threadId": .string(thread.id),
                    "projectId": .string(projectID),
                    "title": .string(thread.title),
                ]),
            ])
            actionChildren.append("view-thread")
        }

        elements["actions"] = JSONUIElement(
            type: "Stack",
            props: ["direction": .string("horizontal"), "gap": .string("small")],
            children: actionChildren
        )
        rootChildren.append("actions")

        elements["root"] = JSONUIElement(
            type: "Stack",
            props: ["direction": .string("vertical"), "gap": .string("medium")],
            children: rootChildren
        )

        let spec = JSONUISpec(root: "root", elements: elements)
        return (title: projectName, spec: spec, summary: summaryLines.joined(separator: "\n"))
    }
}
