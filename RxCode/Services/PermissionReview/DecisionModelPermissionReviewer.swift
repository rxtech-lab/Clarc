import Foundation
import RxCodeCore

/// Reviews actions with a local decision model, such as Jev-Style-2B-Decision-v4.
/// The model scores two fixed options, low and high risk. The action is approved
/// only when the low-risk probability reaches the threshold.
nonisolated struct DecisionModelPermissionReviewer: PermissionReviewer {
    /// Probabilities for `request.options`, in order, summing to 1.
    typealias Score = @Sendable (_ state: String, _ request: DecisionRequest) async throws -> [Double]

    let displayName: String
    let lowRiskThreshold: Double
    let score: Score

    func review(_ request: PermissionReviewRequest) async throws -> PermissionReview {
        let question = PermissionRiskQuestion.request
        let probabilities = try await score(request.stateText, question)
        guard probabilities.count == question.options.count,
              let lowIndex = question.options.firstIndex(of: PermissionRiskQuestion.lowOption) else {
            throw PermissionReviewError.unavailable("The decision model returned no verdict.")
        }
        let low = probabilities[lowIndex]
        let percent = Int((low * 100).rounded())
        let isLow = low >= lowRiskThreshold
        return PermissionReview(
            risk: isLow ? .low : .high,
            reason: isLow
                ? String(localized: "Judged low risk (\(percent)% confidence).")
                : String(localized: "Judged risky: only \(percent)% confident this is routine work."),
            lowRiskProbability: low,
            reviewer: displayName
        )
    }
}
