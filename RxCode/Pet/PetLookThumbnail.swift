import AppKit
import ImageIO
import RxCodeSync
import SwiftUI

extension Notification.Name {
    static let agentArtworkChanged = Notification.Name("RxCode.agentArtworkChanged")
}

/// Compact artwork for paired phones. Decode the source sheet once per look revision.
enum PetLookThumbnail {
    nonisolated static func frames(_ character: PetCharacter, animated: Bool) -> [CGImage]? {
        guard let url = character.spriteSheetURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let sheet = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let width = sheet.width / character.frameColumns
        let height = sheet.height / character.frameRows
        let manifest = character.animationManifestURL.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(PetAnimationManifest.self, from: $0) }
        var frames: [CGImage] = []
        for index in 0..<(animated ? character.frameRows * 3 : 1) {
            let row = index / 3
            let column = (index % 3) * character.frameColumns / 3
            var rect = CGRect(x: column * width, y: row * height, width: width, height: height)
            let sourceIndex = row * character.frameColumns + column
            if let manifest, manifest.frames.indices.contains(sourceIndex) {
                let spec = manifest.frames[sourceIndex]
                rect = CGRect(x: spec.x, y: spec.y, width: spec.width, height: spec.height)
            }
            guard let frame = sheet.cropping(to: rect) else { return nil }
            frames.append(frame)
        }
        return frames
    }

    static func spritePNG(frames: [CGImage], character: PetCharacter) -> Data? {
        guard frames.count == character.frameRows * 3 else { return nil }
        for size: CGFloat in [32, 20, 16, 14] where size * CGFloat(character.frameRows) <= 256 {
            let sprite = VStack(spacing: 0) {
                ForEach(0..<character.frameRows, id: \.self) { row in
                    HStack(spacing: 0) {
                        ForEach(0..<3) { column in
                            Image(decorative: frames[row * 3 + column], scale: 1)
                                .resizable().scaledToFit().frame(width: size, height: size)
                                .petLookAppearance(character, size: size)
                                .clipped()
                        }
                    }
                }
            }
            if let image = ImageRenderer(content: sprite).cgImage,
               let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
               data.count <= AgentHubAgent.maximumAvatarBytes { return data }
        }
        return nil
    }

    static func png(frame: CGImage, character: PetCharacter) -> Data? {
        let sprite = Image(decorative: frame, scale: 1)
            .interpolation(.none).resizable().scaledToFit()
            .frame(width: 104, height: 104)
            .shadow(color: .black.opacity(0.28), radius: 8, y: 4)
            .petLookAppearance(character, size: 104)
        guard let image = ImageRenderer(content: sprite).cgImage,
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
              data.count <= AgentHubAgent.maximumAvatarBytes else { return nil }
        return data
    }
}
