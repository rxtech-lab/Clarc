import SwiftUI

/// The platforms one notification can go to: macOS banners on this Mac and/or
/// push notifications on paired phones and tablets.
struct NotificationChannels: OptionSet, Hashable, Sendable {
    let rawValue: Int

    static let desktop = NotificationChannels(rawValue: 1 << 0)
    static let pairedDevices = NotificationChannels(rawValue: 1 << 1)
    static let all: NotificationChannels = [.desktop, .pairedDevices]
}

/// Each kind of notification RxCode sends. The user routes each one separately.
enum NotificationEvent: String, CaseIterable, Identifiable, Sendable {
    case agentMessage
    case permissionRequest
    case question
    case responseComplete
    case agentResponseComplete
    case taskUpdate
    case ciFailure
    case mcpDisconnected

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .agentMessage: "An agent sends a message"
        case .permissionRequest: "Permission is requested"
        case .question: "The assistant asks a question"
        case .responseComplete: "A response completes"
        case .agentResponseComplete: "An agent replies in the Agents tab"
        case .taskUpdate: "A task needs review"
        case .ciFailure: "CI fails"
        case .mcpDisconnected: "An MCP server disconnects"
        }
    }

    var detail: LocalizedStringKey {
        switch self {
        case .agentMessage: "An agent messages you directly, passes on a helper's approval, or can't place a call."
        case .permissionRequest: "A tool call is waiting for your approval."
        case .question: "The assistant needs your answer before it can continue."
        case .responseComplete: "A turn finishes. Desktop banners only appear while RxCode is in the background."
        case .agentResponseComplete: "Each reply bubble in an agent’s conversation sends a notification when it finishes. Desktop banners only appear while RxCode is in the background."
        case .taskUpdate: "A task board card enters review or its work is rejected."
        case .ciFailure: "GitHub Actions fails on a project's current branch."
        case .mcpDisconnected: "A connected MCP server stops responding."
        }
    }

    var systemImage: String {
        switch self {
        case .agentMessage: "bubble.left.and.text.bubble.right"
        case .permissionRequest: "hand.raised"
        case .question: "questionmark.bubble"
        case .responseComplete, .agentResponseComplete: "checkmark.bubble"
        case .taskUpdate: "checklist"
        case .ciFailure: "xmark.octagon"
        case .mcpDisconnected: "puzzlepiece.extension"
        }
    }
}

/// Per-event platform choices. Agent replies are opt-in.
struct NotificationRouting: Equatable, Sendable {
    static let defaultsKey = "notificationRouting"
    static let defaultChannels: NotificationChannels = .all

    private var channelsByEvent: [NotificationEvent: NotificationChannels] = [:]

    init(_ channelsByEvent: [NotificationEvent: NotificationChannels] = [:]) {
        self.channelsByEvent = channelsByEvent
    }

    subscript(event: NotificationEvent) -> NotificationChannels {
        get { channelsByEvent[event] ?? (event == .agentResponseComplete ? [] : Self.defaultChannels) }
        set { channelsByEvent[event] = newValue }
    }

    func isEnabled(_ event: NotificationEvent) -> Bool { !self[event].isEmpty }

    /// Stored as `[eventRawValue: channelsRawValue]` so unknown events written
    /// by a newer version are ignored rather than failing to decode.
    var storageValue: [String: String] {
        Dictionary(uniqueKeysWithValues: NotificationEvent.allCases.map { ($0.rawValue, String(self[$0].rawValue)) })
    }

    init(storageValue: [String: String]) {
        for (key, value) in storageValue {
            guard let event = NotificationEvent(rawValue: key), let raw = Int(value) else { continue }
            channelsByEvent[event] = NotificationChannels(rawValue: raw).intersection(.all)
        }
    }

    func hasStoredValue(for event: NotificationEvent) -> Bool { channelsByEvent[event] != nil }
}
