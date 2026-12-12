import CoreGraphics
import Foundation

/// Native player for Flowcy's aligned texture rig and linear Cubism motion3 curves.
/// Arbitrary third-party Cubism meshes are not evaluated by this preview.
public struct Live2DPreview: Sendable {
    private let layers: [String: CGImage]
    private let curves: [String: [Double]]
    public let duration: Double

    public init(layers: [String: CGImage], motion: Data) throws {
        struct Motion: Decodable {
            struct Header: Decodable { let Duration: Double }
            struct Curve: Decodable { let Target, Id: String; let Segments: [Double] }
            let Version: Int
            let Meta: Header
            let Curves: [Curve]
        }
        guard motion.count <= 512 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        let spec = try JSONDecoder().decode(Motion.self, from: motion)
        guard spec.Version == 3, (0.1...60).contains(spec.Meta.Duration), spec.Curves.count <= 128 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var curves = [String: [Double]]()
        for curve in spec.Curves where curve.Target == "Parameter" {
            let s = curve.Segments
            guard s.count >= 2, s.count % 3 == 2, s.allSatisfy(\.isFinite),
                  stride(from: 2, to: s.count, by: 3).allSatisfy({ s[$0] == 0 && s[$0 + 1] > s[$0 - 2] })
            else { throw CocoaError(.fileReadCorruptFile) }
            curves[curve.Id] = s
        }
        guard !curves.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        self.layers = layers
        self.curves = curves
        duration = spec.Meta.Duration
    }

    func parameter(_ name: String, at seconds: Double, fallback: Double = 0) -> Double {
        guard let keys = curves[name] else { return fallback }
        let t = max(0, seconds).truncatingRemainder(dividingBy: duration)
        for i in stride(from: 3, to: keys.count, by: 3) where t <= keys[i] {
            let weight = max(0, t - keys[i - 3]) / (keys[i] - keys[i - 3])
            return keys[i - 2] + weight * (keys[i + 1] - keys[i - 2])
        }
        return keys.last ?? fallback
    }

    /// CGContext in bottom-left coordinates. All layers share the 3:4 design canvas.
    public func draw(in context: CGContext, rect: CGRect, seconds: Double) {
        func value(_ key: String, _ fallback: Double = 0, limit: Double = 1) -> Double {
            min(limit, max(-limit, parameter(key, at: seconds, fallback: fallback)))
        }
        let height = min(rect.height, rect.width * 4 / 3)
        let width = height * 0.75
        let stage = CGRect(x: 0, y: 0, width: width, height: height)
        func draw(_ name: String, dx: Double = 0, dy: Double = 0) {
            if let image = layers[name] { context.draw(image, in: stage.offsetBy(dx: dx * width, dy: dy * height)) }
        }
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: rect.midX - width / 2, y: rect.midY - height / 2)
        context.scaleBy(x: 1, y: 0.99 + 0.01 * value("ParamBreath"))
        let x = value("ParamAngleX", limit: 30) / 30 * 0.019
        let y = value("ParamAngleY", limit: 30) / 30 * 0.013
        draw("backHair", dx: x, dy: y)
        draw("body")
        context.translateBy(x: width * (0.5 + x), y: height * (0.60 + y))
        context.rotate(by: value("ParamAngleZ", limit: 30) * .pi / 360)
        context.translateBy(x: -width * 0.5, y: -height * 0.60)
        draw("face")
        func drawEyes(open: Bool) {
            guard open else { draw("closedEyes"); return }
            guard let whites = layers["eyeWhites"] else { return }
            draw("eyeWhites")
            context.saveGState()
            context.clip(to: stage, mask: whites)
            draw("irises", dx: value("ParamEyeBallX") * 0.014, dy: value("ParamEyeBallY") * 0.009)
            context.restoreGState()
            draw("lashes")
        }
        let leftOpen = value("ParamEyeLOpen", 1) >= 0.5
        let rightOpen = value("ParamEyeROpen", 1) >= 0.5
        if leftOpen == rightOpen {
            drawEyes(open: leftOpen)
        } else {
            // Flowcy's two eye meshes split at the vertical centerline of the design.
            let (left, right) = stage.divided(atDistance: width / 2, from: .minXEdge)
            for (clip, open) in [(left, leftOpen), (right, rightOpen)] {
                context.saveGState()
                context.clip(to: clip)
                drawEyes(open: open)
                context.restoreGState()
            }
        }
        draw("brows")
        context.saveGState()
        context.translateBy(x: width * 0.5, y: height * 0.60)
        context.scaleBy(x: 1 + 0.16 * value("ParamMouthForm"), y: 1)
        context.translateBy(x: -width * 0.5, y: -height * 0.60)
        draw(value("ParamMouthOpenY") >= 0.3 ? "openMouth" : "mouth")
        context.restoreGState()
        draw("frontHair", dx: value("ParamHairFront") * 0.009)
    }
}

public extension AvatarPose {
    var live2DPose: String {
        switch self {
        case .waiting: "thinking"
        case .celebrating: "happy"
        case .failed: "surprised"
        default: rawValue
        }
    }
}
