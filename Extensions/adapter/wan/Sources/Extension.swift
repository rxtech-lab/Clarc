import RxCodeExtensionSDK

enum WanVideoAdapter {
    static func resolve(_ request: ModelAdapterRequest) throws -> ModelAdapterResponse {
        guard request.engine == "mlx-video", request.engineVersion == "87db56a51758",
              request.family == "wan", ["text-to-video", "image-to-video"].contains(request.task) else {
            throw ExtensionCallError.invalidRequest
        }
        return ModelAdapterResponse(
            target: "mlx.wan",
            controls: [
                adjustable("width", 640, 256, 1920, 32),
                adjustable("height", 384, 256, 1920, 32),
                adjustable("frames", 25, 5, 241, 4),
                .init(key: "fps", availability: .fixed, reason: "This checkpoint sets the frame rate."),
                adjustable("steps", 4, 1, 100, 1),
                adjustable("seed", -1, -1, Int(Int32.max), 1)
            ],
            requiredInputs: request.task == "image-to-video" ? ["startImage"] : [],
            requiredFiles: ["t5_encoder.safetensors", "vae.safetensors"]
        )
    }

    private static func adjustable(_ key: String, _ value: Int, _ minimum: Int, _ maximum: Int,
                                   _ increment: Int) -> ModelAdapterControl {
        .init(key: key, availability: .adjustable, parameter: key, defaultValue: value,
              minimum: minimum, maximum: maximum, increment: increment)
    }
}

#if !SWIFT_PACKAGE
import ExtensionFoundation

@main
struct Contributor: AppExtension {
    var configuration: some AppExtensionConfiguration {
        ExtensionService.configuration(scenes: [], test: { $0 }, fetchUsage: nil, modelAdapter: WanVideoAdapter.resolve)
    }
}
#endif
