#if os(macOS)
import AppKit
import RxCodeCore
import SwiftUI

// MARK: - Image Preview Sheet

/// Sheet identifier wrapper: the path doubles as the identity so SwiftUI's
/// `sheet(item:)` re-presents whenever the user taps a different thumbnail.
struct ImagePreviewItem: Identifiable, Equatable {
    let path: String
    var id: String { path }
}

struct MessageImagePreviewSheet: View {
    let path: String
    let onDismiss: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                if let nsImage = NSImage(contentsOfFile: path) {
                    Image(nsImage: nsImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "photo")
                            .font(.system(size: 48))
                            .foregroundStyle(ClaudeTheme.textTertiary)
                        Text("Image not available", bundle: .module)
                            .font(.system(size: ClaudeTheme.messageSize(13)))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .padding(16)
            .navigationTitle(URL(fileURLWithPath: path).lastPathComponent)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Close", bundle: .module), action: onDismiss)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .frame(minWidth: 480, idealWidth: 720, minHeight: 360, idealHeight: 540)
        .background(ClaudeTheme.surfacePrimary)
    }
}
#endif
