import SwiftUI
import RxCodeCore

private enum OpenJSONUIDialogKey: EnvironmentKey {
    static var defaultValue: ((JSONUITool.Payload) -> Void)? { nil }
}

private enum OpenJSONUIMiniAppKey: EnvironmentKey {
    static var defaultValue: ((String?, JSONUISpec) -> Void)? { nil }
}

extension EnvironmentValues {
    var openJSONUIMiniApp: ((String?, JSONUISpec) -> Void)? {
        get { self[OpenJSONUIMiniAppKey.self] }
        set { self[OpenJSONUIMiniAppKey.self] = newValue }
    }

    /// Opens a `show_ui` view that asked for `presentation: "dialog"`. Hosts that present
    /// dialogs set it; without it, the chat draws those views inline.
    public var openJSONUIDialog: ((JSONUITool.Payload) -> Void)? {
        get { self[OpenJSONUIDialogKey.self] }
        set { self[OpenJSONUIDialogKey.self] = newValue }
    }
}

struct JSONUIMiniAppCard: View {
    let title: String?
    let summary: String?
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                Image(systemName: "rectangle.inset.filled.and.person.filled")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(ClaudeTheme.accent)
                    .frame(width: 40, height: 40)
                    .background(ClaudeTheme.accent.opacity(0.12), in: .rect(cornerRadius: 11))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title ?? String(localized: "Mini App", bundle: .module))
                        .font(.headline)
                        .foregroundStyle(ClaudeTheme.textPrimary)
                    if let summary {
                        MarkdownContentView(text: summary)
                            .font(.callout)
                            .foregroundStyle(ClaudeTheme.textSecondary)
                            .allowsHitTesting(false)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .accessibilityHidden(true)
            }
            .padding(12)
            .background(ClaudeTheme.surfacePrimary, in: .rect(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(ClaudeTheme.border, lineWidth: BubbleStyle.borderWidth)
            }
            .contentShape(.rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("Opens a mini app", bundle: .module))
    }
}

public extension View {
    /// Presents mini apps above the transcript so the originating row can be recycled.
    func jsonUIMiniAppPresentation() -> some View {
        modifier(JSONUIMiniAppPresenter())
    }
}

private struct JSONUIMiniAppPresenter: ViewModifier {
    private struct MiniApp: Identifiable {
        let id = UUID()
        let title: String?
        let spec: JSONUISpec
    }

    @State private var app: MiniApp?

    func body(content: Content) -> some View {
        let host = content.environment(\.openJSONUIMiniApp) { title, spec in
            app = MiniApp(title: title, spec: spec)
        }
        #if os(iOS)
        host.fullScreenCover(item: $app, content: surface)
            .sensoryFeedback(.selection, trigger: app?.id) { _, id in id != nil }
        #else
        host.sheet(item: $app, content: surface)
        #endif
    }

    private func surface(_ app: MiniApp) -> some View {
        NavigationStack {
            ScrollView {
                JSONUIRenderer(spec: app.spec)
                    .frame(maxWidth: 720, alignment: .leading)
                    .padding(20)
                    .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(app.title ?? String(localized: "Mini App", bundle: .module))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        self.app = nil
                    } label: {
                        Text("Done", bundle: .module)
                    }
                    .keyboardShortcut(.cancelAction)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 560, idealWidth: 720, maxWidth: .infinity,
               minHeight: 480, idealHeight: 640, maxHeight: .infinity)
        #endif
    }
}

/// The body of a dialog `show_ui` card: a short note and a button reopening the view, in
/// place of the view itself.
struct JSONUIDialogOpenRow: View {
    let payload: JSONUITool.Payload
    let open: (JSONUITool.Payload) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text("Shown in a dialog.", bundle: .module)
                .font(.callout)
                .foregroundStyle(ClaudeTheme.textSecondary)
            Spacer(minLength: 8)
            Button {
                open(payload)
            } label: {
                Label {
                    Text("Open", bundle: .module)
                } icon: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
            }
            .controlSize(.small)
        }
    }
}
