#if os(macOS)
import RxCodeCore
import SwiftUI

public struct ComposerPillButtonStyle: ButtonStyle {
    private let isActive: Bool
    @State private var hovered = false

    public init(isActive: Bool = false) {
        self.isActive = isActive
    }

    public func makeBody(configuration: Configuration) -> some View {
        let highlighted = hovered || isActive || configuration.isPressed
        configuration.label
            .font(.system(size: ClaudeTheme.size(13), weight: .medium))
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(minHeight: 28)
            .background(.primary.opacity(highlighted ? 0.12 : 0.06), in: Capsule())
            .contentShape(Capsule())
            .onHover { hovered = $0 }
            .pointerCursorOnHover()
    }
}
#endif
