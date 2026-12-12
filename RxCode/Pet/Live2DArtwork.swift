import CoreGraphics
import Foundation
import ImageIO
import RxCodeCore
import UniformTypeIdentifiers

/// The Mac designer works on the same registered 3:4 canvas as the Flowcy rig.
/// Keep coordinate calculations in top-to-bottom RGBA raster order.
nonisolated enum Live2DArtwork {
    struct Issue: LocalizedError {
        let layers: [String]
        let message: String
        let preview: Data?
        var errorDescription: String? { message }

        init(_ layers: [String], _ message: String, preview: Data? = nil) {
            self.layers = layers
            self.message = message
            self.preview = preview
        }
    }

    /// Never trim a transparent margin. Its size determines the placement on the mesh.
    static func prepare(_ image: Data, layer: String) throws -> Data {
        guard Live2DAvatar.layers.contains(layer) else { throw Issue([layer], "Unknown Live2D layer.") }
        let full = try Canvas(height: 2048)
        full.draw(try decode(image, layer: layer, height: full.height))
        full.withPixels { clearMatte($0, width: full.width) }
        let texture = try full.image()
        let sample = try Canvas(height: 512)
        sample.draw(texture)
        try validate(sample, layer: layer)
        return try png(texture)
    }

    static func compose(_ textures: [String: Data], design: Data) throws -> Data {
        let neutral = try render(textures, expression: false)
        let approved = try Canvas(height: neutral.height)
        approved.draw(try decode(design, layer: "design", height: approved.height))
        let preview = try png(neutral.image())
        try compare(approved, neutral, preview: preview)
        return preview
    }

    /// Include both replacement patches in the designer's visual inspection.
    static func expressionPreview(_ textures: [String: Data]) throws -> Data {
        try png(render(textures, expression: true).image())
    }

    private static func render(_ textures: [String: Data], expression: Bool) throws -> Canvas {
        let result = try Canvas(height: 1024)
        var whites: Canvas?
        for layer in Live2DAvatar.layers {
            try Task.checkCancellation()
            guard let bytes = textures[layer] else { throw Issue([layer], "Missing \(layer) artwork.") }
            if expression && ["eyeWhites", "irises", "lashes", "mouth"].contains(layer) { continue }
            let image = try decode(bytes, layer: layer, height: result.height)
            // The neutral pass validates all saved layers, including both expression patches.
            if expression {
                result.draw(image)
                continue
            }
            let part = try Canvas(height: 512)
            part.draw(image)
            try validate(part, layer: layer)
            if layer == "closedEyes" || layer == "openMouth" { continue }
            if layer == "eyeWhites" { whites = part }
            if layer == "irises", let whites {
                guard eyesAlign(whites, part) else {
                    result.draw(image)
                    throw Issue(["irises"], "Align both irises with the eye whites throughout the gaze range.",
                                preview: try png(result.image()))
                }
                result.context.saveGState()
                result.context.clip(to: result.frame, mask: try whites.image())
                result.draw(image)
                result.context.restoreGState()
            } else {
                result.draw(image)
            }
        }
        return result
    }

    private static func decode(_ data: Data, layer: String, height: Int) throws -> CGImage {
        guard data.count <= 24 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int,
              let h = info[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 16_000_000 / h,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: height,
              ] as CFDictionary),
              abs(Double(image.width) / Double(image.height) - 0.75) <= 0.025 else {
            throw Issue([layer], "Return \(layer) as one untrimmed 3:4 portrait in the original coordinates.")
        }
        return image
    }

    private static func png(_ image: CGImage) throws -> Data {
        let result = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(result, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return result as Data
    }

    private struct Canvas {
        let context: CGContext
        let width: Int
        let height: Int
        var frame: CGRect { CGRect(x: 0, y: 0, width: width, height: height) }

        init(height: Int) throws {
            self.height = height
            width = height * 3 / 4
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                    CGBitmapInfo.byteOrder32Big.rawValue), bitmap.data != nil else { throw CocoaError(.fileWriteUnknown) }
            context = bitmap
            context.interpolationQuality = .high
        }

        func draw(_ image: CGImage) { context.draw(image, in: frame) }

        func image() throws -> CGImage {
            guard let image = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
            return image
        }

        func withPixels<T>(_ action: (UnsafeMutableBufferPointer<UInt8>) throws -> T) rethrows -> T {
            try withExtendedLifetime(context) {
                try action(.init(start: context.data!.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
            }
        }
    }

    // Some models return an opaque solid background. Erase only the region
    // connected to its corner so a matching color inside the drawing survives.
    private static func clearMatte(_ pixels: UnsafeMutableBufferPointer<UInt8>, width: Int) {
        guard pixels[3] >= 250 else { return }
        let red = Int(pixels[0]), green = Int(pixels[1]), blue = Int(pixels[2])
        let stride = width * 4
        var stack = [Int]()
        func visit(_ p: Int) {
            guard pixels[p + 3] >= 250,
                  abs(Int(pixels[p]) - red) + abs(Int(pixels[p + 1]) - green) + abs(Int(pixels[p + 2]) - blue) <= 36
            else { return }
            pixels[p] = 0
            pixels[p + 1] = 0
            pixels[p + 2] = 0
            pixels[p + 3] = 0
            stack.append(p)
        }
        visit(0)
        while let p = stack.popLast() {
            if p >= stride { visit(p - stride) }
            if p + stride < pixels.count { visit(p + stride) }
            if p % stride != 0 { visit(p - 4) }
            if (p + 4) % stride != 0 { visit(p + 4) }
        }
    }

    private static func validate(_ canvas: Canvas, layer: String) throws {
        let eyes = ["eyeWhites", "irises", "lashes", "closedEyes", "brows"].contains(layer)
        let mouth = layer == "mouth" || layer == "openMouth"
        var count = 0, outside = 0, left = 0, sumY = 0.0
        canvas.withPixels { pixels in
            var p = 3
            while p < pixels.count {
                let i = p / 4
                let visible = pixels[p] >= 96
                p += 4
                guard visible else { continue }
                let x = Double(i % canvas.width) / Double(canvas.width)
                let y = Double(i / canvas.width) / Double(canvas.height)
                if x < 0.5 { left += 1 }
                count += 1
                sumY += y
                if (eyes && !(0.13...0.41).contains(y)) ||
                    (mouth && (!(0.29...0.51).contains(y) || abs(x - 0.5) > 0.16)) ||
                    (layer == "body" && y < 0.32) || (layer == "frontHair" && y > 0.65) {
                    outside += 1
                }
            }
        }
        let coverage = Double(count) / Double(canvas.width * canvas.height)
        guard coverage >= 0.000013, coverage < 0.75 else {
            throw Issue([layer], "Isolate \(layer) on transparency. The layer is empty or contains the background.")
        }
        guard outside * 20 <= count,
              !eyes || (coverage <= 0.06 && min(left, count - left) * 100 >= count * 15),
              !mouth || coverage <= 0.018,
              layer != "face" || ((0.02...0.27).contains(coverage) && sumY <= Double(count) * 0.43) else {
            throw Issue([layer], "The \(layer) pixels are misplaced or oversized. Keep the approved scale and registration.",
                        preview: try png(canvas.image()))
        }
    }

    // Test all nine gaze positions including the four diagonals.
    private static func eyesAlign(_ whites: Canvas, _ irises: Canvas) -> Bool {
        let width = whites.width
        return whites.withPixels { mask in
            irises.withPixels { eyes in
                let points = (0..<(width * whites.height)).filter { eyes[$0 * 4 + 3] > 128 }
                for dy in [-5, 0, 5] {
                    for dx in [-6, 0, 6] {
                        var left = 0, right = 0
                        for i in points {
                            let x = i % width + dx, y = i / width + dy
                            guard (0..<width).contains(x), (0..<whites.height).contains(y),
                                  mask[(y * width + x) * 4 + 3] > 128 else { continue }
                            if x < width / 2 { left += 1 } else { right += 1 }
                            if min(left, right) >= 8 { break }
                        }
                        if min(left, right) < 8 { return false }
                    }
                }
                return true
            }
        }
    }

    private static func compare(_ design: Canvas, _ neutral: Canvas, preview: Data) throws {
        var area = 0, holes = 0, difference = 0, bodyArea = 0, bodyHoles = 0, bodyDifference = 0
        design.withPixels { original in
            neutral.withPixels { assembled in
                // The approved portrait uses a flat background. Count both missing
                // pixels inside its outline and extra pixels outside that outline.
                let split = original.count / 2
                var i = 0
                while i < original.count {
                    defer { i += 4 }
                    let foreground = original[i + 3] >= 128 && (original[3] < 128 ||
                        abs(Int(original[i]) - Int(original[0])) + abs(Int(original[i + 1]) - Int(original[1])) +
                        abs(Int(original[i + 2]) - Int(original[2])) > 48)
                    let visible = assembled[i + 3] >= 128
                    if !foreground && !visible { continue }
                    area += 1
                    if i >= split { bodyArea += 1 }
                    if foreground && !visible {
                        holes += 1
                        if i >= split { bodyHoles += 1 }
                    }
                    if visible {
                        let delta = abs(Int(original[i]) - Int(assembled[i])) +
                            abs(Int(original[i + 1]) - Int(assembled[i + 1])) +
                            abs(Int(original[i + 2]) - Int(assembled[i + 2]))
                        difference += delta
                        if i >= split { bodyDifference += delta }
                    }
                }
            }
        }
        // A large head can otherwise hide significant gaps below the chin.
        let incompleteBody = bodyHoles * 4 > bodyArea
        if incompleteBody || area < design.width * design.height / 13 || holes * 100 > area * 12 || difference > area * 3 * 50 {
            let body = incompleteBody || (holes * 100 > area * 12 ? bodyHoles * 2 > holes : bodyDifference * 2 > difference)
            throw Issue(body ? ["body"] : ["backHair", "face", "frontHair"],
                        "The assembled \(body ? "body" : "head") does not match the approved portrait. Check gaps, colors and alignment.",
                        preview: preview)
        }
    }
}
