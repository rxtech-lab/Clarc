#if os(macOS)
import SwiftUI
import RxCodeCore

/// A still preview of one mock screen. Give it an identity per design version so it redraws when a new one is published.
public struct DesignScreenThumbnail: View {
    private let size = DesignDevice.iPhone.size
    private let height: CGFloat
    @State private var runtime: DesignRuntime

    public init(mock: DesignMock, screenID: String, height: CGFloat) {
        self.height = height
        let runtime = DesignRuntime(mock)
        runtime.show(screenID)
        _runtime = State(initialValue: runtime)
    }

    public var body: some View {
        let scale = height / size.height
        DesignRenderer(runtime: runtime)
            .font(.system(size: 17))
            .padding(.top, 14)
            .frame(width: size.width, height: size.height)
            .background(.background)
            .clipShape(.rect(cornerRadius: 30))
            .overlay { RoundedRectangle(cornerRadius: 30).strokeBorder(.secondary.opacity(0.45), lineWidth: 3) }
            .environment(\.designDevice, .iPhone)
            .foregroundStyle(.primary)
            .scaleEffect(scale, anchor: .topLeading)
            .frame(width: size.width * scale, height: height, alignment: .topLeading)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
#endif
