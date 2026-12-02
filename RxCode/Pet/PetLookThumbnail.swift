import AppKit
import ImageIO
import RxCodeSync
import SwiftUI

extension Notification.Name {
    static let agentArtworkChanged = Notification.Name("RxCode.agentArtworkChanged")
}

/// Only the first idle frame is needed on the phone. Avoid decoding the full animation.
enum PetLookThumbnail {
    nonisolated static func idleFrame(_ character: PetCharacter) -> CGImage? {
        guard let url = character.spriteSheetURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let sheet = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let width = sheet.width / character.frameColumns
        let height = sheet.height / character.frameRows
        let row = PetMotion.idle.rowIndex
        var rect = CGRect(x: 0, y: row * height, width: width, height: height)
        if let manifestURL = character.animationManifestURL,
           let data = try? Data(contentsOf: manifestURL),
           let manifest = try? JSONDecoder().decode(PetAnimationManifest.self, from: data),
           manifest.frames.indices.contains(row * character.frameColumns) {
            let spec = manifest.frames[row * character.frameColumns]
            rect = CGRect(x: spec.x, y: spec.y, width: spec.width, height: spec.height)
        }
        return sheet.cropping(to: rect)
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
