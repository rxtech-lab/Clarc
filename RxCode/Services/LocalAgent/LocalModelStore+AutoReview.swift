import Foundation
import RxCodeCore

/// The Auto review decision model, offered as a downloadable component in
/// Settings → Agent → RxCode Agent → Runtimes.
extension LocalModelStore {
    enum AutoReviewModelError: LocalizedError {
        case variantMissing(String)

        var errorDescription: String? {
            switch self {
            case .variantMissing(let file): "\(file) is no longer published on Hugging Face."
            }
        }
    }

    /// The installed Auto review model, if any.
    var autoReviewModel: LocalModelInfo? {
        installed.first { $0.id == PermissionReviewSettings.defaultDecisionModelID }
    }

    /// The Auto review model's download in progress, if any.
    var autoReviewDownload: Download? {
        downloads.values.first { $0.id.hasPrefix(PermissionReviewSettings.defaultDecisionRepoID + "/") }
    }

    /// Installed decision models a user can pick as the Auto reviewer.
    var decisionModels: [LocalModelInfo] {
        installed.filter { $0.studioKind == .decision }
    }

    /// Downloads Jev-Style-2B-Decision-v4 (Q4_K_M). llama.cpp is installed on
    /// first use, like for any decision model.
    func installAutoReviewModel() async throws {
        guard autoReviewModel == nil else { return }
        let file = PermissionReviewSettings.defaultDecisionFile
        let summary = try await HuggingFaceClient.model(PermissionReviewSettings.defaultDecisionRepoID, format: .gguf)
        let variants = try await HuggingFaceClient.variants(of: summary)
        guard let variant = variants.first(where: { $0.files.contains { ($0 as NSString).lastPathComponent == file } }) else {
            throw AutoReviewModelError.variantMissing(file)
        }
        // A decision model must not become the default chat model.
        let previousDefault = settings.defaultModelID
        try await download(summary: summary, variant: variant)
        let chatDefault = previousDefault ?? installed.first { $0.studioKind == .chat }?.id
        if settings.defaultModelID != chatDefault { settings.defaultModelID = chatDefault }
    }

    func removeAutoReviewModel() async throws {
        guard let model = autoReviewModel else { return }
        try await delete(model)
    }
}
