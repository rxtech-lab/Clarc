import Foundation
import RxCodeCore

/// A comment on selected plan text, held with the debate draft until the
/// user sends them together. Mobile shares the same message format.
typealias CodingPlanQueuedComment = PlanSelectionComment

extension PlanSelectionComment {
    /// "Line 4", "Lines 4–6", or "Selection" when the source line is unknown.
    var location: String {
        guard let lines else { return String(localized: "Selection") }
        return lines.count == 1
            ? String(localized: "Line \(lines.lowerBound)")
            : String(localized: "Lines \(lines.lowerBound)–\(lines.upperBound)")
    }
}
