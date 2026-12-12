import AppKit
import RxCodeCore
import SwiftUI

/// Plays a Flowcy atlas without drawing adjacent cells or loading a new image per frame.
struct CloudStickerView<Fallback: View>: View {
    let contact: CloudAgentContact
    let api: CloudAgentClient
    let sprite: CloudStickerSprite
    let size: CGFloat
    var playing = true
    var frame = 0
    @ViewBuilder let fallback: () -> Fallback
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sheet: CGImage?

    var body: some View {
        Group {
            if let sheet {
                let interval = Double(max(40, sprite.frameDurationMs)) / 1000
                if playing && !reduceMotion {
                    TimelineView(.periodic(from: .now, by: interval)) { time in
                        cell(sheet, index: Int(time.date.timeIntervalSinceReferenceDate / interval))
                    }
                } else {
                    cell(sheet, index: frame)
                }
            } else {
                fallback()
            }
        }
        .task(id: contact.avatarRevision(sprite: sprite)) {
            sheet = nil
            guard (1...64).contains(sprite.columns), (1...64).contains(sprite.rows),
                  let image = try? await contact.avatarImage(using: api, sprite: sprite),
                  !Task.isCancelled else { return }
            sheet = image
        }
    }

    private func cell(_ image: CGImage, index: Int) -> some View {
        let cell = sprite.coordinates(frame: index)
        return Image(decorative: image, scale: 1).resizable()
            .frame(width: size * CGFloat(sprite.columns), height: size * CGFloat(sprite.rows))
            .offset(x: -size * CGFloat(cell.column), y: -size * CGFloat(cell.row))
            .frame(width: size, height: size, alignment: .topLeading)
            .clipped()
    }
}
