import Foundation
import Testing
import RxCodeCore
import RxCodeExtensionSDK
@testable import LTXVideoAdapter
@testable import WanVideoAdapter

struct VideoAdapterTests {
    private let version = "87db56a51758"

    @Test(arguments: [VideoEngineTarget.ltxDev, .ltxDistilled, .wan])
    func builtInAndExtensionRulesResolveTheSameEngineValues(target: VideoEngineTarget) throws {
        let family = target == .wan ? "wan" : target == .ltxDev ? "ltx-dev" : "ltx-distilled"
        let request = ModelAdapterRequest(modelID: "fixture/model", family: family, revision: "r1", task: "image-to-video",
                                          engine: "mlx-video", engineVersion: version, settings: ["frames": 21, "steps": 18])
        let response = try target == .wan ? WanVideoAdapter.resolve(request) : LTXVideoAdapter.resolve(request)
        let builtIn = VideoModelRules.builtIn(target, requiresStartImage: true)
        let approved = try builtIn.accepting(response, setupKey: "r1/1.0.0/\(version)")
        var settings = VideoGenerationSettings()
        settings.frames = 21
        settings.fps = 32
        settings.steps = 18
        settings.width = 672
        #expect(try approved.resolve(settings, hasStartImage: true) == builtIn.resolve(settings, hasStartImage: true))
        #expect(throws: VideoModelRules.RuleError.self) { try approved.resolve(settings, hasStartImage: false) }
    }

    @Test func exactCheckpointAndRevisionOutrankFamily() {
        let request = ModelAdapterRequest(modelID: "fixture/model", family: "wan", revision: "r1", task: "text-to-video",
                                          engine: "mlx-video", engineVersion: version)
        let exact = ModelAdapterDeclaration(models: ["fixture/model"], revisions: ["r1"], tasks: ["text-to-video"],
                                            engine: "mlx-video", engineVersions: [version])
        let family = ModelAdapterDeclaration(family: "wan", tasks: ["text-to-video"], engine: "mlx-video", engineVersions: [version])
        let wrongRevision = ModelAdapterDeclaration(models: ["fixture/model"], revisions: ["r2"], tasks: ["text-to-video"],
                                                    engine: "mlx-video", engineVersions: [version])
        #expect(exact.specificity(for: request) == 2)
        #expect(family.specificity(for: request) == 1)
        #expect(wrongRevision.specificity(for: request) == nil)
    }

    @Test func rejectsUnapprovedBindingsAndPaths() throws {
        let baseline = VideoModelRules.builtIn(.wan)
        let unapproved = ModelAdapterResponse(
            target: VideoEngineTarget.wan.rawValue,
            controls: baseline.controls.map {
                $0.key == "frames" ? .init(key: "frames", availability: .adjustable, parameter: "--output-path",
                                           defaultValue: 21, minimum: 5, maximum: 241, increment: 4) : $0
            }
        )
        #expect(throws: VideoModelRules.RuleError.self) { try baseline.accepting(unapproved, setupKey: "fixture") }
        let outside = ModelAdapterResponse(target: VideoEngineTarget.wan.rawValue, controls: baseline.controls,
                                           requiredFiles: ["../../outside"])
        #expect(throws: VideoModelRules.RuleError.self) { try baseline.accepting(outside, setupKey: "fixture") }
    }
}
