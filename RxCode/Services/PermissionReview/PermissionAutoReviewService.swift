import Foundation
import RxCodeCore
import os

/// Runs Auto review for ACP agents without an auto mode of their own: approves
/// read-only work outright, asks the configured reviewer about the rest, and
/// sends anything it can't vouch for to the permission sheet.
@MainActor
final class PermissionAutoReviewService {
    private let store: LocalModelStore
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.rxlab.RxCode", category: "PermissionAutoReview")

    init(store: LocalModelStore) {
        self.store = store
    }

    /// The reviewer the settings pick, or why there is none.
    func reviewer(settings: PermissionReviewSettings = .load()) -> Result<any PermissionReviewer, PermissionReviewError> {
        switch settings.reviewer {
        case .threadModel:
            return .failure(.unavailable(String(localized: "The thread model is unavailable for Auto Review.")))
        case .appleIntelligence:
            if let reason = FoundationModelSummarizationService.unavailabilityReason {
                return .failure(.unavailable(reason))
            }
            return .success(AppleIntelligencePermissionReviewer())
        case .decisionModel(let id):
            guard let job = LocalAgentBackendFactory.decisionJob(store: store, modelID: id) else {
                return .failure(.unavailable(String(localized: "The Auto review decision model isn't installed. Install it in Settings → Agent → RxCode Agent → Runtimes.")))
            }
            return .success(DecisionModelPermissionReviewer(
                displayName: job.model.displayName,
                lowRiskThreshold: settings.lowRiskThreshold
            ) { state, request in
                let (scores, readout) = try await job.scores(state: state, request: request, status: { _ in })
                return readout.probabilities(scores)
            })
        }
    }

    /// Never throws: a reviewer that can't decide yields a high-risk review whose
    /// reason tells the user why they are being asked.
    func review(_ request: PermissionReviewRequest) async -> PermissionReview {
        let settings = PermissionReviewSettings.load()
        let immediateReview = if settings.reviewer == .appleIntelligence {
            AppleIntelligencePermissionReviewer.preflight(request)
        } else {
            PermissionReviewRules.readOnlyReview(for: request)
        }
        if let immediateReview { return immediateReview }
        switch reviewer(settings: settings) {
        case .failure(let error):
            logger.info("auto review unavailable: \(error.localizedDescription, privacy: .public)")
            return PermissionReview(risk: .high, reason: error.localizedDescription, lowRiskProbability: nil, reviewer: "RxCode")
        case .success(let reviewer):
            do {
                let review = try await Self.run(reviewer, request)
                logger.info("auto review \(reviewer.displayName, privacy: .public) → \(review.risk.rawValue, privacy: .public) for \(request.toolTitle, privacy: .public)")
                return review
            } catch is CancellationError {
                return PermissionReview(risk: .high, reason: String(localized: "Auto review was cancelled."), lowRiskProbability: nil, reviewer: reviewer.displayName)
            } catch {
                logger.error("auto review failed: \(error.localizedDescription, privacy: .public)")
                return PermissionReview(
                    risk: .high,
                    reason: String(localized: "Auto review couldn't check this action: \(error.localizedDescription)"),
                    lowRiskProbability: nil,
                    reviewer: reviewer.displayName
                )
            }
        }
    }

    /// Off the main actor: decision models tokenize and score on this task.
    @concurrent
    private nonisolated static func run(_ reviewer: any PermissionReviewer, _ request: PermissionReviewRequest) async throws -> PermissionReview {
        try await reviewer.review(request)
    }
}
