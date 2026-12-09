import RxCodeExtensionSDK

enum LTXVideoAdapter {
    static func resolve(_ request: ModelAdapterRequest) throws -> ModelAdapterResponse {
        guard request.engine == "mlx-video", request.engineVersion == "87db56a51758",
              let family = request.family, ["ltx-dev", "ltx-distilled"].contains(family),
              ["text-to-video", "image-to-video"].contains(request.task) else {
            throw ExtensionCallError.invalidRequest
        }
        let distilled = family == "ltx-distilled"
        return ModelAdapterResponse(
            target: distilled ? "mlx.ltx.distilled" : "mlx.ltx.dev",
            controls: [
                adjustable("width", 640, 256, 1920, distilled ? 64 : 32),
                adjustable("height", 384, 256, 1920, distilled ? 64 : 32),
                adjustable("frames", 25, 9, 241, 8),
                adjustable("fps", 24, 1, 60, 1),
                distilled
                    ? .init(key: "steps", availability: .fixed, reason: "The distilled checkpoint uses its built-in sampling schedule.")
                    : adjustable("steps", 4, 1, 100, 1),
                adjustable("seed", -1, -1, Int(Int32.max), 1)
            ],
            requiredInputs: request.task == "image-to-video" ? ["startImage"] : [],
            requiredFiles: ["transformer/config.json"]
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
        ExtensionService.configuration(scenes: [], test: { $0 }, fetchUsage: nil, modelAdapter: LTXVideoAdapter.resolve)
    }
}
#endif
