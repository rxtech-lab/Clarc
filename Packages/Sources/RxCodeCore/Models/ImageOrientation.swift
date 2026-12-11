import CoreGraphics
import Foundation
import ImageIO

/// Whether a photo is drawn as a horizontal or a vertical card. Chat photos
/// take one of two fixed frames, so a list knows a photo's height before the
/// photo loads.
public nonisolated enum ImageOrientation: String, Codable, Sendable, Equatable {
    case landscape
    case portrait

    /// Square images count as landscape.
    public init(width: some BinaryInteger, height: some BinaryInteger) {
        self = height > width ? .portrait : .landscape
    }

    public init(pixels: CGSize) {
        self = pixels.height > pixels.width ? .portrait : .landscape
    }
}

public nonisolated enum ImagePixelSize {
    /// Reads only the image header. EXIF orientations 5 through 8 are rotated a
    /// quarter turn, so the size is the upright one.
    public static func read(at url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0, height > 0 else { return nil }
        let isRotated = ((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) >= 5
        return isRotated ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }
}
