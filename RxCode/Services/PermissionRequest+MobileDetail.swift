import Foundation
import RxCodeChatKit
import RxCodeCore
import RxCodeSync

extension PermissionRequest {
    /// Questions and plans have their own mobile queues and cards.
    var needsMobileConfirmation: Bool { toolName != "AskUserQuestion" }

    /// Longest command or tool input sent to the phone. A whole-file write would
    /// otherwise be repeated in every queue broadcast.
    static let mobileDetailLimit = 12_000

    var mobilePermissionDetail: PermissionDetailPayload {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let input = (try? encoder.encode(toolInput)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        // Other tools show their whole input, so no argument is hidden.
        let summaryKeys = switch ToolCategory(toolName: toolName) {
        case .execution: ["command"]
        case .fileModification, .readOnly: ["file_path", "path"]
        case .mcp, .unknown: [String]()
        }
        let summary = summaryKeys.lazy.compactMap { toolInput[$0]?.stringValue }.first { !$0.isEmpty }
        let isComputerUse = ComputerUsePresentation.recognizes(toolName)
        return PermissionDetailPayload(
            toolName: toolName,
            summary: summary.map { String($0.prefix(Self.mobileDetailLimit)) },
            inputJSON: String(input.prefix(Self.mobileDetailLimit)),
            isTruncated: input.count > Self.mobileDetailLimit || (summary?.count ?? 0) > Self.mobileDetailLimit,
            reviewNote: reviewNote,
            // Confirming computer use already covers the whole session.
            alwaysAllowLabel: isComputerUse || broadScopeDecision == nil ? nil
                : bashCommand != nil ? String(localized: "Always allow this command")
                : String(localized: "Allow this tool for the session")
        )
    }
}
