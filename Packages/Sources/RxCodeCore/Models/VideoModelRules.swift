import Foundation
import RxCodeExtensionSDK

public enum VideoEngineTarget: String, Codable, Equatable, Sendable {
    case ltxDev = "mlx.ltx.dev"
    case ltxDistilled = "mlx.ltx.distilled"
    case wan = "mlx.wan"
    case stableDiffusion = "sd.video"
}

public struct VideoModelRules: Equatable, Sendable {
    public enum RuleError: LocalizedError {
        case invalidAdapter
        case invalidFrameRate(Int, ClosedRange<Int>)
        case missingStartImage

        public var errorDescription: String? {
            switch self {
            case .invalidAdapter:
                String(localized: "The adapter supplied rules this engine cannot use. Update the adapter in Settings → Extensions, then try again.")
            case .invalidFrameRate(let fps, let range):
                String(localized: "Set the frame rate to \(range.lowerBound)–\(range.upperBound) fps before generating. The saved value is \(fps) fps.")
            case .missingStartImage:
                String(localized: "Attach a start image before generating with this image-to-video model.")
            }
        }
    }

    public let target: VideoEngineTarget
    public let controls: [ModelAdapterControl]
    public let requiresStartImage: Bool
    public let requiredFiles: [String]
    public let setupKey: String?

    public static func builtIn(
        _ target: VideoEngineTarget, requiresStartImage: Bool = false, requiredFiles: [String] = [], setupKey: String? = nil
    ) -> Self {
        let frameIncrement = target == .wan ? 4 : 8
        let spatialIncrement = target == .ltxDistilled ? 64 : 32
        let controls: [ModelAdapterControl] = [
            adjustable(.width, 640, 256, 1920, spatialIncrement),
            adjustable(.height, 384, 256, 1920, spatialIncrement),
            adjustable(.frames, 25, frameIncrement + 1, 241, frameIncrement),
            target == .wan
                ? .init(key: "fps", availability: .fixed, reason: "This checkpoint sets the frame rate.")
                : adjustable(.fps, 24, 1, 60, 1),
            target == .ltxDistilled
                ? .init(key: "steps", availability: .fixed, reason: "The distilled checkpoint uses its built-in sampling schedule.")
                : adjustable(.steps, 4, 1, 100, 1),
            adjustable(.seed, -1, -1, Int(Int32.max), 1)
        ]
        return Self(target: target, controls: controls, requiresStartImage: requiresStartImage,
                    requiredFiles: requiredFiles, setupKey: setupKey)
    }

    public func accepting(_ response: ModelAdapterResponse, setupKey: String) throws -> Self {
        let approvedInputs = requiresStartImage ? ["startImage"] : []
        guard response.version == ModelAdapterRequest.currentVersion, response.target == target.rawValue,
              response.requiresAllShards, response.requiredInputs == approvedInputs,
              response.requiredFiles.count <= 256, response.requiredFiles.allSatisfy(Self.isCheckpointPath),
              Set(requiredFiles).isSubset(of: Set(response.requiredFiles)),
              response.controls.count == controls.count else { throw RuleError.invalidAdapter }
        var checked: [ModelAdapterControl] = []
        for expected in controls {
            let candidates = response.controls.filter { $0.key == expected.key }
            guard candidates.count == 1, let candidate = candidates.first,
                  candidate.availability == expected.availability, candidate.parameter == expected.parameter,
                  candidate.reason?.utf8.count ?? 0 <= 512 else { throw RuleError.invalidAdapter }
            if expected.availability == .adjustable {
                guard let low = candidate.minimum, let high = candidate.maximum, let step = candidate.increment,
                      let value = candidate.defaultValue, let expectedLow = expected.minimum,
                      let expectedHigh = expected.maximum, let expectedStep = expected.increment,
                      expectedLow <= low, low <= high, high <= expectedHigh,
                      step > 0, step <= expectedHigh - expectedLow + 1, step.isMultiple(of: expectedStep),
                      (low - expectedLow).isMultiple(of: expectedStep), (high - low).isMultiple(of: step),
                      (low...high).contains(value), (value - low).isMultiple(of: step) else { throw RuleError.invalidAdapter }
            } else {
                guard candidate.minimum == nil, candidate.maximum == nil, candidate.increment == nil,
                      candidate.defaultValue == expected.defaultValue,
                      candidate.reason?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                    throw RuleError.invalidAdapter
                }
            }
            checked.append(candidate)
        }
        return Self(target: target, controls: checked, requiresStartImage: requiresStartImage,
                    requiredFiles: response.requiredFiles, setupKey: setupKey)
    }

    public static func isCheckpointPath(_ path: String) -> Bool {
        !path.isEmpty && path.utf8.count <= 512 && !path.contains("\\") && !path.contains("\0")
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".."
            }
    }

    public func control(_ key: StudioParameterKey) -> ModelAdapterControl? {
        controls.first { $0.key == key.rawValue }
    }

    public func effectiveValue(
        _ key: StudioParameterKey, settings: VideoGenerationSettings,
        modelValues: [StudioParameterKey: StudioValue] = [:], automatic: [StudioParameterKey: StudioValue] = [:]
    ) throws -> Int? {
        guard let rule = control(key), rule.availability == .adjustable,
              let minimum = rule.minimum, let maximum = rule.maximum,
              let increment = rule.increment, let fallback = rule.defaultValue else { return nil }
        let saved = Self.integer(modelValues[key]) ?? settings.explicitValue(for: key)
        let selected = saved ?? Self.integer(automatic[key]) ?? fallback
        let range = minimum...maximum
        if key == .fps, saved != nil, !range.contains(selected) || !(selected - minimum).isMultiple(of: increment) {
            throw RuleError.invalidFrameRate(selected, range)
        }
        let bounded = min(maximum, max(minimum, selected))
        return minimum + (bounded - minimum) / increment * increment
    }

    public func resolve(
        _ settings: VideoGenerationSettings, modelValues: [StudioParameterKey: StudioValue] = [:],
        automatic: [StudioParameterKey: StudioValue] = [:], hasStartImage: Bool
    ) throws -> ResolvedVideoSettings {
        if requiresStartImage, !hasStartImage { throw RuleError.missingStartImage }
        var values: [StudioParameterKey: Int] = [:]
        for key in StudioParameterKey.supported(for: .video) {
            values[key] = try effectiveValue(key, settings: settings, modelValues: modelValues, automatic: automatic)
        }
        guard let width = values[.width], let height = values[.height], let frames = values[.frames],
              let seed = values[.seed] else { throw RuleError.invalidAdapter }
        return ResolvedVideoSettings(width: width, height: height, frames: frames, fps: values[.fps],
                                     steps: values[.steps], seed: seed)
    }

    public func studioConfig(modelID: String, previous: StudioModelConfig? = nil) -> StudioModelConfig {
        let parameters = controls.compactMap { control -> StudioParameter? in
            guard control.availability == .adjustable, let key = StudioParameterKey(rawValue: control.key),
                  let value = control.defaultValue else { return nil }
            return StudioParameter(key: key, label: control.key, help: control.reason, control: .stepper,
                                   minimum: control.minimum.map(Double.init), maximum: control.maximum.map(Double.init),
                                   step: control.increment.map(Double.init), defaultValue: .number(Double(value)))
        }
        var config = StudioModelConfig(modelID: modelID, kind: .video, parameters: parameters)
        config.mode = previous?.mode ?? .manual
        config.values = previous?.values ?? [:]
        config.setupKey = setupKey
        return config
    }

    private static func integer(_ value: StudioValue?) -> Int? {
        guard let number = value?.number, number.isFinite else { return nil }
        return Int(exactly: number)
    }

    private static func adjustable(_ key: StudioParameterKey, _ value: Int, _ minimum: Int, _ maximum: Int,
                                   _ increment: Int) -> ModelAdapterControl {
        .init(key: key.rawValue, availability: .adjustable, parameter: key.rawValue,
              defaultValue: value, minimum: minimum, maximum: maximum, increment: increment)
    }
}

public struct ResolvedVideoSettings: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let frames: Int
    public let fps: Int?
    public let steps: Int?
    public let seed: Int
}
