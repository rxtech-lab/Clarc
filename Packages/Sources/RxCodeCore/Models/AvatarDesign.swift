import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct AvatarDesign: Codable, Sendable, Identifiable {
    public let id: String
    public let image: Data
    public let prompt: String
    public let poses: [String]
    public let format: String?

    public init(id: String, image: Data, prompt: String, poses: [String], format: String? = nil) {
        self.id = id
        self.image = image
        self.prompt = prompt
        self.poses = poses
        self.format = format
    }

    public static let presets = ["idle", "working", "thinking", "wave", "happy", "surprised", "walking", "resting"]

    public static func title(_ pose: String) -> String {
        String(pose.dropFirst(pose.hasPrefix("custom-") ? 7 : 0)).replacingOccurrences(of: "-", with: " ").capitalized
    }

    public static func customID(_ name: String) -> String? {
        let slug = name.lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "-" }).joined(separator: "-")
        guard (1...32).contains(slug.count), slug.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
              !presets.contains(slug), !["waiting", "failure"].contains(slug) else { return nil }
        return "custom-" + slug
    }

    public static func validExtras(_ ids: [String]) -> Bool {
        ids.count <= 8 && Set(ids).count == ids.count && ids.allSatisfy { customID(title($0)) == $0 }
    }

    // Downsample before decoding large camera images and omit source metadata.
    public static func thumbnail(_ data: Data, pixels: Int = 1024) throws -> Data {
        try jpeg(decode(data, pixels: pixels))
    }

    /// Keep all artwork visible if a local image provider only supports a fixed aspect ratio.
    /// The preview and the rigging request are derived from this same neutral canvas.
    public static func frontView(_ data: Data) throws -> Data {
        let image = try decode(data, pixels: 2048)
        guard let canvas = CGContext(data: nil, width: 1536, height: 2048, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw CocoaError(.fileWriteUnknown) }
        let frame = CGRect(x: 0, y: 0, width: 1536, height: 2048)
        let scale = min(frame.width / CGFloat(image.width), frame.height / CGFloat(image.height))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        let gray: CGFloat = 238.0 / 255.0
        canvas.setFillColor(red: gray, green: gray, blue: gray, alpha: 1)
        canvas.fill(frame)
        canvas.interpolationQuality = .high
        canvas.draw(image, in: CGRect(x: (frame.width - size.width) / 2,
                                      y: (frame.height - size.height) / 2, width: size.width, height: size.height))
        guard let normalized = canvas.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        return try jpeg(normalized)
    }

    private static func decode(_ data: Data, pixels: Int) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: pixels
              ] as CFDictionary) else { throw CocoaError(.fileReadCorruptFile) }
        return image
    }

    private static func jpeg(_ image: CGImage) throws -> Data {
        let result = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(result, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
        guard CGImageDestinationFinalize(destination), result.length <= 2 * 1024 * 1024 else {
            throw CocoaError(.fileReadTooLarge)
        }
        return result as Data
    }
}
