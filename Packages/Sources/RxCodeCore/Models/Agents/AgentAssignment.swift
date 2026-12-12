import CryptoKit
import Foundation

// MARK: - Deliveries, reports and approvals of an assigned job

extension AgentJob {
    /// One message RxCode owes the job's worker thread: the assignment itself, a
    /// correction to it, or a requested check. It is saved before it is sent.
    ///
    /// `id` is the one identifier of that message everywhere: its row in the
    /// thread's queue, the message in the thread, the turn that handles it, and
    /// the report that turn produces. Seeing the same id twice is a repeat.
    public struct Delivery: Identifiable, Codable, Sendable, Hashable {
        public enum Kind: String, Codable, Sendable, Hashable {
            case assignment
            /// A correction or follow-up the main agent passed on.
            case followUp
            /// A check the worker asked for, or a background command's outcome.
            case check

            public init(from decoder: Decoder) throws {
                self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .followUp
            }
        }

        public enum State: String, Codable, Sendable, Hashable {
            /// Recorded, not handed to the thread yet.
            case saved
            /// Waiting in the thread's message queue behind other work.
            case queued
            /// Handed to the provider, which hasn't shown that it accepted it.
            case sending
            /// The provider started on it.
            case accepted
            case finished
            case failed
            case cancelled
            /// RxCode quit between handing it over and hearing back. It may have
            /// run, so it is only sent again when the user asks.
            case unconfirmed

            public init(from decoder: Decoder) throws {
                self = State(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unconfirmed
            }

            /// Whether the delivery still has work ahead of it.
            public var isOpen: Bool {
                switch self {
                case .saved, .queued, .sending, .accepted: true
                case .finished, .failed, .cancelled, .unconfirmed: false
                }
            }
        }

        public let id: UUID
        public var kind: Kind
        public var text: String
        public var state: State
        public var createdAt: Date
        public var acceptedAt: Date?
        public var finishedAt: Date?
        /// One call or calendar fallback per scheduled delivery, including continuations.
        public var callAttemptedAt: Date?
        /// Turns that worked on this delivery. Starts as `id`; automatic
        /// continuations add theirs, and a correction taken by a running turn
        /// names that turn.
        public var turnIDs: [UUID]

        public init(id: UUID = UUID(), kind: Kind, text: String, createdAt: Date = .now) {
            self.id = id
            self.kind = kind
            self.text = text
            self.state = .saved
            self.createdAt = createdAt
            self.turnIDs = [id]
        }
    }

    /// Something the worker told its main agent. Saved before it is delivered.
    public struct Report: Identifiable, Codable, Sendable, Hashable {
        public enum Kind: String, Codable, Sendable, Hashable {
            case update
            case question
            case approval
            case result
            case failure

            public init(from decoder: Decoder) throws {
                self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .update
            }
        }

        public let id: UUID
        public var kind: Kind
        public var text: String
        public var createdAt: Date
        /// The delivery whose turn produced it.
        public var deliveryID: UUID?
        /// The approval an `.approval` or `.question` report is about.
        public var approvalID: String?
        /// Legacy combined flag kept in sync with `isReplySaved || isClosed`.
        public var isDelivered: Bool
        /// Whether the main agent accepted or queued this report notice.
        public var isAccepted: Bool
        /// Whether the visible reply for this report was saved in the originating chat.
        public var isReplySaved: Bool
        /// Whether delivery was permanently closed (e.g. deleted thread, cancelled job, resolved approval).
        public var isClosed: Bool

        /// Stable visible assistant message ID derived from this report's ID so
        /// retries never save a duplicate reply in the originating chat.
        public var replyMessageID: UUID {
            Self.deterministicReplyMessageID(for: id)
        }

        /// Whether this report still needs delivery/reply saving.
        public var isPendingDelivery: Bool {
            !isReplySaved && !isClosed
        }

        public static func deterministicReplyMessageID(for reportID: UUID) -> UUID {
            var input = Data("rxcode.agent.report.reply:".utf8)
            input.append(Data(reportID.uuidString.utf8))
            var bytes = Array(SHA256.hash(data: input).prefix(16))
            bytes[6] = (bytes[6] & 0x0F) | 0x50
            bytes[8] = (bytes[8] & 0x3F) | 0x80
            return UUID(uuid: (
                bytes[0], bytes[1], bytes[2], bytes[3],
                bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11],
                bytes[12], bytes[13], bytes[14], bytes[15]
            ))
        }

        public init(
            id: UUID = UUID(), kind: Kind, text: String, createdAt: Date = .now,
            deliveryID: UUID? = nil, approvalID: String? = nil,
            isDelivered: Bool = false, isAccepted: Bool? = nil,
            isReplySaved: Bool? = nil, isClosed: Bool = false
        ) {
            self.id = id
            self.kind = kind
            self.text = AgentJob.trimmed(text)
            self.createdAt = createdAt
            self.deliveryID = deliveryID
            self.approvalID = approvalID
            let saved = isReplySaved ?? isDelivered
            self.isReplySaved = saved
            self.isAccepted = isAccepted ?? (saved || isDelivered)
            self.isClosed = isClosed
            self.isDelivered = saved || isClosed
        }

        private enum CodingKeys: String, CodingKey {
            case id, kind, text, createdAt, deliveryID, approvalID
            case isDelivered, isAccepted, isReplySaved, isClosed
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(UUID.self, forKey: .id)
            kind = try c.decode(Kind.self, forKey: .kind)
            text = try c.decode(String.self, forKey: .text)
            createdAt = try c.decode(Date.self, forKey: .createdAt)
            deliveryID = try c.decodeIfPresent(UUID.self, forKey: .deliveryID)
            approvalID = try c.decodeIfPresent(String.self, forKey: .approvalID)
            let legacyDelivered = try c.decodeIfPresent(Bool.self, forKey: .isDelivered) ?? false
            isAccepted = try c.decodeIfPresent(Bool.self, forKey: .isAccepted) ?? legacyDelivered
            isReplySaved = try c.decodeIfPresent(Bool.self, forKey: .isReplySaved) ?? legacyDelivered
            isClosed = try c.decodeIfPresent(Bool.self, forKey: .isClosed) ?? false
            isDelivered = isReplySaved || isClosed
        }
    }

    /// A decision in the worker thread that only the user can make.
    public struct Approval: Identifiable, Codable, Sendable, Hashable {
        /// The permission request or confirmation it stands for.
        public let id: String
        public var title: String
        public var isQuestion: Bool
        public var requestedAt: Date
        /// When the user was told about it. Set once, whoever told them.
        public var alertedAt: Date?

        public init(id: String, title: String, isQuestion: Bool, requestedAt: Date = .now) {
            self.id = id
            self.title = title
            self.isQuestion = isQuestion
            self.requestedAt = requestedAt
        }
    }

    /// Where an assignment stands, for the Subagents list.
    public enum Phase: String, Codable, Sendable, Hashable {
        /// Behind other work in its thread.
        case waiting
        case working
        /// Idle until its next check.
        case monitoring
        case needsApproval
        case needsAnswer
        case deliveryUnconfirmed
        case ended

        public init(from decoder: Decoder) throws {
            self = Phase(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .working
        }

        public var displayName: LocalizedStringResource {
            switch self {
            case .waiting: "Waiting"
            case .working: "Working"
            case .monitoring: "Checking Later"
            case .needsApproval: "Needs Your Approval"
            case .needsAnswer: "Needs Your Answer"
            case .deliveryUnconfirmed: "Delivery Unconfirmed"
            case .ended: "Ended"
            }
        }

        public var systemImage: String {
            switch self {
            case .waiting: "clock"
            case .working: "arrow.triangle.2.circlepath"
            case .monitoring: "timer"
            case .needsApproval: "hand.raised.fill"
            case .needsAnswer: "questionmark.bubble.fill"
            case .deliveryUnconfirmed: "exclamationmark.triangle.fill"
            case .ended: "checkmark.circle"
            }
        }

        /// The user has to do something before the job moves on.
        public var needsUser: Bool {
            self == .needsApproval || self == .needsAnswer || self == .deliveryUnconfirmed
        }
    }

    /// What the Subagents list shows about an assignment beyond the stored
    /// record. The Mac works it out and sends it to phones.
    public struct Presentation: Codable, Sendable, Hashable {
        public var phase: Phase
        /// The agent the work belongs to.
        public var ownerName: String
        public var projectName: String?
        public var threadTitle: String?
        /// The work ahead of a waiting assignment.
        public var waitingFor: String?
        public var nextCheckAt: Date?
        public var checkReason: String?

        public init(
            phase: Phase, ownerName: String, projectName: String? = nil, threadTitle: String? = nil,
            waitingFor: String? = nil, nextCheckAt: Date? = nil, checkReason: String? = nil
        ) {
            self.phase = phase
            self.ownerName = ownerName
            self.projectName = projectName
            self.threadTitle = threadTitle
            self.waitingFor = waitingFor
            self.nextCheckAt = nextCheckAt
            self.checkReason = checkReason
        }

        /// One sentence about what the assignment is waiting for, if anything.
        public func statusLine(title: String, relativeTo now: Date = .now) -> String? {
            switch phase {
            case .waiting:
                guard let waitingFor else { return nil }
                return threadTitle.map { String(localized: "\(title) is waiting for \(waitingFor) in the \($0) thread.") }
                    ?? String(localized: "\(title) is waiting for \(waitingFor).")
            case .deliveryUnconfirmed:
                return String(localized: "RxCode quit before the helper confirmed this message. It may already have run.")
            default:
                guard let nextCheckAt else { return nil }
                let time = nextCheckAt.formatted(date: Calendar.current.isDate(nextCheckAt, inSameDayAs: now) ? .omitted : .abbreviated, time: .shortened)
                guard let reason = checkReason, !reason.isEmpty else { return String(localized: "Next check at \(time)") }
                return String(localized: "Next check at \(time): \(reason)")
            }
        }
    }

    /// Deliveries kept once they have ended.
    static let deliveryHistoryLimit = 40
    /// Reports kept once the main agent has them.
    static let reportHistoryLimit = 40
}

// MARK: - Assignment state

extension AgentJob {
    /// Whether this is work a main agent gave to a worker thread.
    public var isAssignment: Bool { kind == .subagent || kind == .scheduled }

    /// The assignment as its helper reads it.
    public var assignmentText: String {
        let condition = completionCondition?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return condition.isEmpty ? prompt : "\(prompt)\n\nDone when: \(condition)"
    }

    public var openDeliveries: [Delivery] { deliveries.filter { $0.state.isOpen } }

    public var unconfirmedDelivery: Delivery? { deliveries.last { $0.state == .unconfirmed } }

    public var pendingApproval: Approval? { approvals.first }

    public var undeliveredReports: [Report] { reports.filter(\.isPendingDelivery) }

    /// The saved closing report (`.result` or `.failure`), reused across retries.
    public var closingReport: Report? {
        reports.last { $0.kind == .result || $0.kind == .failure }
    }

    /// The delivery a turn is working on, if this job owns the turn.
    public func delivery(forTurn turnID: UUID) -> Delivery? {
        deliveries.last { $0.turnIDs.contains(turnID) }
    }

    public mutating func updateDelivery(_ id: UUID, _ change: (inout Delivery) -> Void) {
        guard let index = deliveries.firstIndex(where: { $0.id == id }) else { return }
        change(&deliveries[index])
    }

    /// Adds a delivery unless it was already recorded. Returns whether it is new.
    @discardableResult
    public mutating func record(_ delivery: Delivery) -> Bool {
        guard !deliveries.contains(where: { $0.id == delivery.id }) else { return false }
        deliveries.append(delivery)
        let extra = deliveries.count - Self.deliveryHistoryLimit
        if extra > 0 {
            let dropped = Set(deliveries.filter { !$0.state.isOpen && $0.state != .unconfirmed }.prefix(extra).map(\.id))
            deliveries.removeAll { dropped.contains($0.id) }
        }
        return true
    }

    /// Adds a report. Ignores duplicate IDs, duplicate approval reports, and
    /// repeated unchanged `.update` status reports.
    @discardableResult
    public mutating func record(_ report: Report) -> Bool {
        if reports.contains(where: { $0.id == report.id }) { return false }
        if let approvalID = report.approvalID, reports.contains(where: { $0.approvalID == approvalID }) { return false }
        if report.kind == .update {
            let normalized = report.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let previous = reports.last(where: { $0.kind == .update }),
               previous.text.trimmingCharacters(in: .whitespacesAndNewlines) == normalized {
                return false
            }
        }
        reports.append(report)
        let extra = reports.count - Self.reportHistoryLimit
        if extra > 0 {
            let dropped = Set(reports.filter { !$0.isPendingDelivery }.prefix(extra).map(\.id))
            reports.removeAll { dropped.contains($0.id) }
        }
        return true
    }

    /// The record as phones receive it: without message texts and reports, which
    /// the worker thread and the main conversation already show.
    public func syncCopy(presentation: Presentation?) -> AgentJob {
        var copy = self
        copy.deliveries = deliveries.suffix(1).map { delivery in
            var light = delivery
            light.text = ""
            return light
        }
        copy.reports = []
        copy.presentation = presentation
        return copy
    }

    /// A report as the main agent reads it.
    public func reportText(_ report: Report) -> String {
        let heading: String = switch report.kind {
        case .update: "[Helper update]"
        case .question: report.approvalID == nil ? "[Helper question]" : "[Helper needs an answer from the user]"
        case .approval: "[Helper needs the user's approval]"
        case .result: "[Helper finished]"
        case .failure: "[Helper failed]"
        }
        var lines = ["\(heading) \"\(displayTitle)\" (job_id: \(id.uuidString))"]
        if let sessionKey { lines.append("Thread: \(sessionKey)") }
        if let approvalID = report.approvalID { lines.append("approval_id: \(approvalID)") }
        if let errorMessage, report.kind == .failure, !errorMessage.isEmpty { lines.append("Error: \(errorMessage)") }
        lines.append(report.text.isEmpty ? "(no details)" : report.text)
        return lines.joined(separator: "\n")
    }
}
