import SwiftUI
import RxCodeCore

/// Where transcript text the user selected should be asked about.
public enum ChatSelectionDestination: Sendable {
    /// The composer of the chat the text was selected in.
    case chat
    /// A side chat beside the main thread in the inspector.
    case sideChat
}

#if os(macOS)

/// Assistant Markdown that offers "Ask in Chat" and "Ask in Side Chat" for
/// selected text, both in a toolbar floating above the selection and in the
/// right-click menu.
struct SelectionAskableMarkdown: View {
    @Environment(ChatBridge.self) private var chatBridge
    let enabled: Bool
    let markdown: MarkdownContentView
    @State private var selection: MarkdownTextSelection?

    var body: some View {
        if enabled, let handler = chatBridge.askAboutSelectionHandler {
            markdown
                .selectionMenu(menuItems(handler))
                .onTextSelection { selection = $0 }
                // The transcript clips each row, so the toolbar floats in a
                // child window that can sit above the message's first line.
                .background {
                    SelectionToolbarAnchor(selectionBounds: selection?.bounds) {
                        ChatSelectionToolbar(showsSideChat: chatBridge.supportsSideChat) { destination in
                            guard let selection else { return }
                            handler(selection.text, destination)
                            selection.clear()
                            self.selection = nil
                        }
                    }
                }
        } else {
            markdown
        }
    }

    private func menuItems(_ handler: @escaping (String, ChatSelectionDestination) -> Void) -> [MarkdownSelectionMenuItem] {
        var items = [
            MarkdownSelectionMenuItem(title: String(localized: "Ask in Chat", bundle: .module),
                                      systemImage: "bubble.left", identifier: "chat-selection-ask") {
                handler($0, .chat)
            }
        ]
        if chatBridge.supportsSideChat {
            items.append(MarkdownSelectionMenuItem(title: String(localized: "Ask in Side Chat", bundle: .module),
                                                   systemImage: "sidebar.right", identifier: "chat-selection-ask-side-chat") {
                handler($0, .sideChat)
            })
        }
        return items
    }
}

/// The floating actions shown above selected transcript text.
struct ChatSelectionToolbar: View {
    let showsSideChat: Bool
    let ask: (ChatSelectionDestination) -> Void

    var body: some View {
        HStack(spacing: 0) {
            button("Ask in Chat", systemImage: "bubble.left", destination: .chat,
                   identifier: "chat-selection-toolbar-ask")
            if showsSideChat {
                Divider().frame(height: 16)
                button("Ask in Side Chat", systemImage: "sidebar.right", destination: .sideChat,
                       identifier: "chat-selection-toolbar-ask-side-chat")
            }
        }
        .padding(.horizontal, 2)
        .background(.regularMaterial, in: Capsule())
        .overlay { Capsule().strokeBorder(ClaudeTheme.border.opacity(0.6), lineWidth: 0.5) }
        .shadow(color: ClaudeTheme.shadowColor, radius: 8, y: 2)
        .accessibilityElement(children: .contain)
    }

    private func button(_ title: LocalizedStringKey, systemImage: String, destination: ChatSelectionDestination,
                        identifier: String) -> some View {
        Button { ask(destination) } label: {
            Label(title, systemImage: systemImage)
                .labelStyle(.titleAndIcon)
                .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                .foregroundStyle(ClaudeTheme.textPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityIdentifier(identifier)
    }
}

#endif

#if os(macOS)

/// Transcript selections attached to the composer, shown as quoted cards.
struct ComposerSelectionStrip: View {
    let selections: [Attachment]
    let remove: (UUID) -> Void

    var body: some View {
        if !selections.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(selections) { selection in
                        ComposerSelectionCard(text: selection.textContent ?? "") { remove(selection.id) }
                    }
                }
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
    }
}

private struct ComposerSelectionCard: View {
    let text: String
    let remove: () -> Void
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(text)
                .font(.system(size: ClaudeTheme.size(12)))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(10)
            Label("Selection", systemImage: "text.bubble")
                .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                .foregroundStyle(ClaudeTheme.textPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ClaudeTheme.surfaceTertiary.opacity(0.5))
        }
        .frame(width: 180)
        .background(ClaudeTheme.surfaceSecondary, in: .rect(cornerRadius: 10))
        .clipShape(.rect(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(ClaudeTheme.borderSubtle, lineWidth: 0.5) }
        .overlay(alignment: .topTrailing) {
            if isHovered {
                Button(action: remove) {
                    Image(systemName: "xmark.circle.fill")
                        .symbolRenderingMode(.hierarchical)
                        .font(.system(size: ClaudeTheme.size(14)))
                }
                .buttonStyle(.plain)
                .padding(4)
                .help("Remove Selection")
                .accessibilityLabel("Remove Selection")
            }
        }
        .onHover { isHovered = $0 }
        .help(text)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Selection: \(text)")
        .accessibilityAction(named: "Remove Selection", remove)
        .accessibilityIdentifier("composer-selection")
    }
}

#endif
