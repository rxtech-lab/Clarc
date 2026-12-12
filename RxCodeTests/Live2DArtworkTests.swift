import CoreGraphics
import Foundation
import ImageIO
import RxCodeCore
import Testing
import UniformTypeIdentifiers
@testable import RxCode

struct Live2DArtworkTests {
    // All shapes use top-left coordinates on the same 384 × 512 canvas.
    private func fixture(_ layers: [String], matte: Bool = false, offset: CGFloat = 0) throws -> Data {
        let context = try #require(CGContext(data: nil, width: 384, height: 512, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: 512)
        context.scaleBy(x: 1, y: -1)
        if matte {
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 384, height: 512))
        }
        for layer in layers {
            func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ gray: CGFloat) {
                context.setFillColor(gray: gray, alpha: 1)
                context.fill(CGRect(x: x, y: y + offset, width: w, height: h))
            }
            switch layer {
            case "backHair": box(92, 45, 200, 194, 0.1)
            case "face": box(100, 54, 184, 179, 0.7)
            case "body":
                box(130, 218, 124, 238, 0.12)
                box(150, 270, 84, 84, 1) // enclosed white patch
            case "frontHair": box(96, 45, 192, 50, 0.2)
            case "mouth": box(173, 204, 38, 5, 0.2)
            case "openMouth": box(176, 199, 32, 27, 0)
            default:
                for x in [125, 213] as [CGFloat] {
                    switch layer {
                    case "eyeWhites": box(x, 135, 46, 46, 1)
                    case "irises": box(x + 10, 145, 26, 26, 0.2)
                    case "lashes": box(x, 132, 46, 4, 0.05)
                    case "closedEyes": box(x, 157, 46, 6, 0.05)
                    case "brows": box(x, 115, 46, 6, 0.2)
                    default: break
                    }
                }
            }
        }
        let data = NSMutableData()
        let sink = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(sink, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(sink))
        return data as Data
    }

    @Test("The transparent canvas preserves the original placement and an enclosed white detail")
    func matte() throws {
        let result = try Live2DArtwork.prepare(fixture(["body"], matte: true), layer: "body")
        let image = try Live2DAvatar.previewTexture(result, pixels: 2048)
        #expect(image.width == 1536)
        #expect(image.height == 2048)
        let context = try #require(CGContext(data: nil, width: 384, height: 512, bitsPerComponent: 8,
            bytesPerRow: 384 * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 384, height: 512))
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        withExtendedLifetime(context) {
            #expect(pixels[3] == 0)
            #expect(pixels[(300 * 384 + 180) * 4 + 3] == 255)
            #expect(pixels[(100 * 384 + 180) * 4 + 3] == 0)
        }
    }

    @Test("Reject invalid, empty and misplaced artwork before saving it")
    func invalid() throws {
        for bytes in [Data(), try fixture([]), try fixture(["body"])] {
            let error = #expect(throws: Live2DArtwork.Issue.self) {
                try Live2DArtwork.prepare(bytes, layer: "frontHair")
            }
            #expect(error?.layers == ["frontHair"])
        }
    }

    @Test("The bundled rig, eight motions and local textures form one complete upload")
    func bundledTemplate() throws {
        let layers = try Dictionary(uniqueKeysWithValues: Live2DAvatar.layers.map { ($0, try fixture([$0])) })
        let files = try Live2DTemplate.files(textures: layers)
        #expect(Set(files.keys) == Set(Live2DAvatar.files))
        for (key, bytes) in layers {
            #expect(files["textures/\(key).png"] == bytes)
        }
        var incomplete = layers
        incomplete["body"] = nil
        #expect(throws: CocoaError.self) { try Live2DTemplate.files(textures: incomplete) }
    }

    @Test("Check the neutral and expression previews and report only the broken layer")
    func assembly() throws {
        let still = try fixture(Live2DAvatar.layers.filter { $0 != "closedEyes" && $0 != "openMouth" }, matte: true)
        var layers = try Dictionary(uniqueKeysWithValues: Live2DAvatar.layers.map { ($0, try fixture([$0])) })
        let neutral = try Live2DArtwork.compose(layers, design: still)
        let expression = try Live2DArtwork.expressionPreview(layers)
        #expect(neutral != expression)
        #expect(try Live2DAvatar.previewTexture(neutral, pixels: 1024).height == 1024)
        layers["irises"] = try fixture(["irises"], offset: -48)
        let gaze = #expect(throws: Live2DArtwork.Issue.self) { try Live2DArtwork.compose(layers, design: still) }
        #expect(gaze?.layers == ["irises"])
        #expect(gaze?.preview != nil)
        layers["irises"] = try fixture(["irises"])
        layers["body"] = try fixture(["body"], offset: 140)
        let outline = #expect(throws: Live2DArtwork.Issue.self) { try Live2DArtwork.compose(layers, design: still) }
        #expect(outline?.layers == ["body"])
        #expect(outline?.preview != nil)
    }
}
