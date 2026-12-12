import Foundation
import RxCodeCore

public struct PermissionRequestPayload: Codable, Sendable {
    public let requestID: String
    public let toolName: String
    public let toolInputJSON: String
    public let sessionID: String?
    public init(requestID: String, toolName: String, toolInputJSON: String, sessionID: String?) {
        self.requestID = requestID
        self.toolName = toolName
        self.toolInputJSON = toolInputJSON
        self.sessionID = sessionID
    }
}

public struct PermissionResponsePayload: Codable, Sendable {
    public let requestID: String
    public let allow: Bool
    public let denyReason: String?
    public init(requestID: String, allow: Bool, denyReason: String? = nil) {
        self.requestID = requestID
        self.allow = allow
        self.denyReason = denyReason
    }
}

/// One `AskUserQuestion` tool call awaiting the user's answer, mirrored to
/// mobile so it can render the question sheet. `toolInputJSON` is the raw,
/// JSON-encoded `input` of the tool call — it decodes to `[String: JSONValue]`,
/// the same shape `AskUserQuestion(input:)` parses on either platform.
public struct PendingQuestionPayload: Codable, Sendable, Identifiable, Equatable {
    public var id: String { toolUseID }
    public let toolUseID: String
    public let sessionID: String
    public let toolInputJSON: String
    public init(toolUseID: String, sessionID: String, toolInputJSON: String) {
        self.toolUseID = toolUseID
        self.sessionID = sessionID
        self.toolInputJSON = toolInputJSON
    }
}

/// Desktop → mobile: the complete set of `AskUserQuestion` calls currently
/// awaiting an answer across every session. The desktop is authoritative and
/// re-broadcasts the full set whenever a question is queued or resolved, so
/// mobile mirrors the desktop's question queue exactly (additions and
/// retractions alike).
public struct QuestionQueuePayload: Codable, Sendable {
    public let questions: [PendingQuestionPayload]
    public init(questions: [PendingQuestionPayload]) {
        self.questions = questions
    }
}

/// One answered question inside a `QuestionAnswerPayload`. `values` holds the
/// chosen option labels (or free-form "Other: …" text); a single-select answer
/// has exactly one value, a multi-select answer has zero or more. `multiSelect`
/// mirrors the original question so the desktop rebuilds `.single` vs `.multi`.
public struct QuestionAnswerEntry: Codable, Sendable {
    public let questionIndex: Int
    public let values: [String]
    public let multiSelect: Bool
    public init(questionIndex: Int, values: [String], multiSelect: Bool) {
        self.questionIndex = questionIndex
        self.values = values
        self.multiSelect = multiSelect
    }
}

/// Mobile → desktop: the user's answers for one `AskUserQuestion` call. An
/// empty `answers` array means the user chose "Skip All Questions" — the
/// desktop then resolves the tool call as denied instead of injecting answers.
public struct QuestionAnswerPayload: Codable, Sendable {
    public let toolUseID: String
    public let answers: [QuestionAnswerEntry]
    public init(toolUseID: String, answers: [QuestionAnswerEntry]) {
        self.toolUseID = toolUseID
        self.answers = answers
    }
}

/// What a tool permission request wants to run. Set on confirmations that come
/// from the agent's permission flow, which mobile shows as a card in the thread.
public struct PermissionDetailPayload: Codable, Sendable, Equatable {
    public let toolName: String
    /// The shell command or file path, when the tool input has one.
    public let summary: String?
    /// The tool input as readable JSON, possibly shortened for the relay.
    public let inputJSON: String
    /// True when `summary` or `inputJSON` was shortened.
    public let isTruncated: Bool
    /// Why Auto review left the decision to the user.
    public let reviewNote: String?
    /// Title of the button that also allows later matching calls. `nil` when
    /// the request can only be allowed once.
    public let alwaysAllowLabel: String?
    public init(
        toolName: String,
        summary: String?,
        inputJSON: String,
        isTruncated: Bool = false,
        reviewNote: String? = nil,
        alwaysAllowLabel: String? = nil
    ) {
        self.toolName = toolName
        self.summary = summary
        self.inputJSON = inputJSON
        self.isTruncated = isTruncated
        self.reviewNote = reviewNote
        self.alwaysAllowLabel = alwaysAllowLabel
    }
}

/// An IDE, tool permission or computer-use confirmation awaiting the user's decision.
public struct PendingConfirmationPayload: Codable, Sendable, Identifiable, Equatable {
    /// The desktop's prompt id; echoed back in `ConfirmationDecisionPayload`.
    public let id: String
    public let sessionID: String
    public let projectID: UUID?
    public let title: String
    public let message: String?
    public let confirmLabel: String
    public let cancelLabel: String
    public let isDestructive: Bool
    /// Set for tool permission requests. Older phones ignore it and show the
    /// title and message in an alert.
    public let permission: PermissionDetailPayload?
    public init(
        id: String,
        sessionID: String,
        projectID: UUID?,
        title: String,
        message: String?,
        confirmLabel: String,
        cancelLabel: String,
        isDestructive: Bool,
        permission: PermissionDetailPayload? = nil
    ) {
        self.id = id
        self.sessionID = sessionID
        self.projectID = projectID
        self.title = title
        self.message = message
        self.confirmLabel = confirmLabel
        self.cancelLabel = cancelLabel
        self.isDestructive = isDestructive
        self.permission = permission
    }
}

/// Desktop → mobile: every confirmation prompt currently awaiting
/// a decision. The desktop re-broadcasts the full set whenever a prompt is
/// queued or settled, so mobile mirrors it exactly.
public struct ConfirmationQueuePayload: Codable, Sendable {
    public let confirmations: [PendingConfirmationPayload]
    public init(confirmations: [PendingConfirmationPayload]) {
        self.confirmations = confirmations
    }
}

/// Mobile → desktop: the user confirmed or rejected prompt `id`.
public struct ConfirmationDecisionPayload: Codable, Sendable {
    public let id: String
    public let confirmed: Bool
    /// The user also allowed later matching calls (`alwaysAllowLabel`).
    public let always: Bool?
    public init(id: String, confirmed: Bool, always: Bool? = nil) {
        self.id = id
        self.confirmed = confirmed
        self.always = always
    }
}

/// Mobile → desktop: the user's decision on a Claude `ExitPlanMode` plan card.
/// Uses a flat wire shape (string action + optional reason) because
/// `PlanDecisionAction` carries an associated value (`rejectWithFeedback`).
public struct PlanDecisionPayload: Codable, Sendable {
    public enum Action: String, Codable, Sendable {
        case acceptAsk
        case acceptWithEdits
        case acceptAutoApprove
        case reject
        case rejectWithFeedback
    }
    public let toolUseID: String
    public let sessionID: String
    public let action: Action
    /// Free-form revision feedback; only meaningful for `.rejectWithFeedback`.
    public let reason: String?

    public init(toolUseID: String, sessionID: String, action: Action, reason: String? = nil) {
        self.toolUseID = toolUseID
        self.sessionID = sessionID
        self.action = action
        self.reason = reason
    }

    /// Build the wire payload from the shared `PlanDecisionAction` enum.
    public init(toolUseID: String, sessionID: String, decision: PlanDecisionAction) {
        self.toolUseID = toolUseID
        self.sessionID = sessionID
        switch decision {
        case .acceptAsk:
            action = .acceptAsk
            reason = nil
        case .acceptWithEdits:
            action = .acceptWithEdits
            reason = nil
        case .acceptAutoApprove:
            action = .acceptAutoApprove
            reason = nil
        case .reject:
            action = .reject
            reason = nil
        case .rejectWithFeedback(let feedback):
            action = .rejectWithFeedback
            reason = feedback
        }
    }

    /// Map back to the shared `PlanDecisionAction` the desktop's
    /// `respondToPlanDecision` consumes. An empty reason is normalized there.
    public func toDecisionAction() -> PlanDecisionAction {
        switch action {
        case .acceptAsk: return .acceptAsk
        case .acceptWithEdits: return .acceptWithEdits
        case .acceptAutoApprove: return .acceptAutoApprove
        case .reject: return .reject
        case .rejectWithFeedback: return .rejectWithFeedback(reason: reason ?? "")
        }
    }
}
