import Foundation
import RxCodeCore
import RxCodeExtensionSDK

nonisolated enum VideoModelAdapterHost {
    static let ltxPluginID = "ltx-video-adapter"
    static let wanPluginID = "wan-video-adapter"
    static let bundledReleaseIDs = Set([ltxPluginID, wanPluginID].map { "app.rxlab.extensions." + $0 })

    private static var testsSignedAdapters: Bool {
        ProcessInfo.processInfo.environment["RXCODE_SIGNED_VIDEO_ADAPTERS"] == "1"
    }

    static func target(for model: LocalModelInfo) -> VideoEngineTarget? {
        if model.format == .gguf { return LocalVideoRecipe.supports(model) ? .stableDiffusion : nil }
        switch MLXStudioMedia.videoFamily(model) {
        case .ltx: return model.repoID.lowercased().contains("distilled") ? .ltxDistilled : .ltxDev
        case .wan: return .wan
        case nil: return nil
        }
    }

    static func rules(
        for model: LocalModelInfo, settings: VideoGenerationSettings = .load(),
        modelConfig: StudioModelConfig? = nil
    ) async throws -> VideoModelRules {
        guard let target = target(for: model) else {
            throw MLXStudioMedia.Failure("This checkpoint does not have a supported video engine. Choose another model.")
        }
        let sourceRevision = model.huggingFaceMetadata?.revision
        let revision = sourceRevision ?? "installed-\(model.downloadedAt.timeIntervalSince1970)"
        let version = target == .stableDiffusion ? (StableDiffusionRuntimeInstaller.locate(appSupport: AppSupport.bundleScopedURL)?.version ?? "not-installed") : MLXMediaPackage.video.version
        let task = model.huggingFaceMetadata?.pipelineTag ?? "text-to-video"
        let inputsRequired = task == "image-to-video"
        if target == .stableDiffusion, inputsRequired {
            throw MLXStudioMedia.Failure("This video engine does not accept a start image for this checkpoint. Choose a supported MLX image-to-video model.")
        }
        let files: [String] = switch target {
        case .ltxDev, .ltxDistilled: ["transformer/config.json"]
        case .wan: ["t5_encoder.safetensors", "vae.safetensors"]
        case .stableDiffusion: []
        }
        let prefix = "\(model.id)|\(revision)|\(version)|\(task)"
        let builtIn = VideoModelRules.builtIn(target, requiresStartImage: inputsRequired, requiredFiles: files,
                                             setupKey: prefix + "|built-in-1")
        guard testsSignedAdapters, target != .stableDiffusion else { return builtIn }

        let family: String = switch target {
        case .ltxDev: "ltx-dev"
        case .ltxDistilled: "ltx-distilled"
        case .wan: "wan"
        case .stableDiffusion: "minimax-h3"
        }
        let explicitValues = builtIn.controls.reduce(into: [String: Int]()) { values, control in
            guard control.availability == .adjustable, let key = StudioParameterKey(rawValue: control.key) else { return }
            let configured = (modelConfig?.values[key]?.number).flatMap { Int(exactly: $0) }
            if let number = configured ?? settings.explicitValue(for: key) {
                values[key.rawValue] = number
            }
        }
        let request = ModelAdapterRequest(modelID: model.repoID, family: family, revision: sourceRevision, task: task,
                                          engine: "mlx-video", engineVersion: version, settings: explicitValues)
        let resolved = try await ExtensionCatalogController.shared.modelAdapter(
            for: request, bundledPluginID: target == .wan ? wanPluginID : ltxPluginID
        )
        return try builtIn.accepting(resolved.response, setupKey: prefix + "|" + resolved.release)
    }

    static func checkpointFrameRate(for model: LocalModelInfo, modelsRoot: URL) -> Int? {
        guard target(for: model) == .wan,
              let data = try? Data(contentsOf: model.directory(in: modelsRoot).appending(path: "config.json")),
              let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if config["in_dim"] as? Int == 48, config["vae_z_dim"] as? Int != 48 { return 24 }
        return config["sample_fps"] as? Int
    }
}
