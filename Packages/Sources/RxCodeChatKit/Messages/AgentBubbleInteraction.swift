import AgentMarkdownUI
import RxCodeCore
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct AgentTextBubble: View {
    let text: String
    let isOutgoing: Bool
    let isError: Bool
    let hasTail: Bool
    let ownMessageID: UUID?
    var reactions: AgentBubbleReactions
    var actions: AgentConversationActions?
    var deletion: AgentMessageDeletion?

    var body: some View {
        AgentBubbleInteraction(text: text, isImage: false, ownMessageID: ownMessageID, reactions: reactions, actions: actions, deletion: deletion) {
            bubble
        }
        .modifier(AgentSwipeToReply(isEnabled: actions != nil) { actions?.reply(text) })
        .frame(maxWidth: AgentBubbleMetrics.maxWidth, alignment: isOutgoing ? .trailing : .leading)
        .accessibilityIdentifier(isOutgoing ? "agent-bubble-outgoing" : "agent-bubble-incoming")
    }

    private var bubble: some View {
        HStack(alignment: .center, spacing: 6) {
            if isError {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(ClaudeTheme.statusError)
            }
            MarkdownContentView(text: text, style: AgentBubblePalette.markdown(outgoing: isOutgoing), expandsHorizontally: false)
                .asConversationText(!isOutgoing && !isError)
        }
        .padding(.vertical, AgentBubbleMetrics.verticalPadding)
        .padding(.leading, AgentBubbleMetrics.horizontalPadding + (isOutgoing ? 0 : AgentBubbleMetrics.tailWidth))
        .padding(.trailing, AgentBubbleMetrics.horizontalPadding + (isOutgoing ? AgentBubbleMetrics.tailWidth : 0))
        .background {
            AgentBubbleShape(isOutgoing: isOutgoing, hasTail: hasTail)
                .fill(isError ? AgentBubblePalette.error : isOutgoing ? AgentBubblePalette.outgoing : AgentBubblePalette.incoming)
        }
    }
}

struct AgentBubbleInteraction<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.requestAgentMessageDeletion) private var requestDeletion
    #if os(iOS)
    @Environment(\.presentTapbackPicker) private var presentPicker
    #endif
    let text: String
    let isImage: Bool
    let ownMessageID: UUID?
    let reactions: AgentBubbleReactions
    let actions: AgentConversationActions?
    var deletion: AgentMessageDeletion? = nil

    private var delete: (() -> Void)? {
        guard let deletion, let requestDeletion else { return nil }
        return { requestDeletion(deletion) }
    }

    @ViewBuilder let content: () -> Content

    var body: some View {
        let decoratedBubble = content()
            .padding(.top, reactions.isEmpty ? 0 : AgentTapbackBadge.diameter / 2)
            .padding(.trailing, reactions.isEmpty ? 0 : AgentTapbackBadge.diameter / 2)
            .overlay(alignment: .topTrailing) {
                HStack(spacing: -3) {
                    if let agent = reactions.agent {
                        AgentTapbackBadge(tapback: agent, background: AgentBubblePalette.incoming)
                    }
                    if let user = reactions.user {
                        AgentTapbackBadge(tapback: user, background: AgentBubblePalette.outgoing)
                    }
                }
                .fixedSize()
            }
            .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.32, bounce: 0.25), value: reactions)

        interactiveBubble(decoratedBubble)
            .accessibilityElement(children: .combine)
            .accessibilityValue(Text(reactions.accessibilityDescription))
            .accessibilityActions { accessibilityButtons }
    }

    @ViewBuilder private func interactiveBubble(_ decoratedBubble: some View) -> some View {
        #if os(iOS)
        if let actions, actions.react != nil, let presentPicker {
            decoratedBubble
                .contentShape(Rectangle())
                .highPriorityGesture(LongPressGesture(minimumDuration: 0.35).onEnded { _ in
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    presentPicker(AgentTapbackSelection(text: text, preview: AnyView(decoratedBubble), isImage: isImage, ownMessageID: ownMessageID, reactions: reactions, actions: actions, delete: delete))
                })
        } else {
            decoratedBubble.contextMenu { menu }
        }
        #else
        decoratedBubble.contextMenu { menu }
        #endif
    }

    @ViewBuilder private var accessibilityButtons: some View {
        if let delete { Button("Delete", role: .destructive, action: delete) }
        if let actions {
            if !isImage { Button("Reply") { actions.reply(text) } }
            if let react = actions.react {
                ForEach(AgentTapback.allCases) { tapback in
                    Button(String(localized: tapback.accessibilityName)) { react(tapback == reactions.user ? nil : tapback, text, ownMessageID) }
                }
            }
        }
    }

    /// Long press (right click on the Mac): tapbacks across the top, like
    /// Messages, then Reply and Copy.
    @ViewBuilder
    private var menu: some View {
        if let react = actions?.react {
            ControlGroup {
                ForEach(AgentTapback.allCases) { tapback in
                    Button {
                        react(tapback == reactions.user ? nil : tapback, text, ownMessageID)
                    } label: {
                        #if os(macOS)
                        Label {
                            Text(tapback.accessibilityName)
                        } icon: {
                            Image(nsImage: tapback.menuImage).renderingMode(.original)
                        }
                        #else
                        Text(tapback.emoji)
                        #endif
                    }
                    .accessibilityLabel(Text(tapback.accessibilityName))
                }
            }
            .controlGroupStyle(.palette)
        }
        if !isImage {
            if let actions {
                Button("Reply", systemImage: "arrowshape.turn.up.left") { actions.reply(text) }
            }
            Button("Copy", systemImage: "doc.on.doc") { copyToPasteboard(text) }
        }
        if let delete { Button("Delete", systemImage: "trash", role: .destructive, action: delete) }
    }
}

#if os(macOS)
private extension AgentTapback {
    /// A native menu palette uses the button's image for its icon.
    var menuImage: NSImage {
        let glyph = NSAttributedString(string: emoji, attributes: [.font: NSFont.systemFont(ofSize: 18)])
        return NSImage(size: NSSize(width: 24, height: 24), flipped: false) { bounds in
            let size = glyph.size()
            glyph.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
            return true
        }
    }
}
#endif

/// The reaction badge pinned to a bubble's top corner.
private struct AgentTapbackBadge: View {
    static let diameter: CGFloat = 30
    let tapback: AgentTapback
    let background: Color

    var body: some View {
        Text(tapback.emoji)
            .font(.system(size: 14))
            .frame(width: Self.diameter, height: Self.diameter)
            .background(Circle().fill(background))
            .overlay(Circle().strokeBorder(ClaudeTheme.background, lineWidth: 2))
            .accessibilityHidden(true)
    }
}

#if os(iOS)
struct AgentTapbackSelection {
    let text: String
    let preview: AnyView
    let isImage: Bool
    let ownMessageID: UUID?
    let reactions: AgentBubbleReactions
    let actions: AgentConversationActions
    let delete: (() -> Void)?
}

extension EnvironmentValues {
    @Entry var presentTapbackPicker: ((AgentTapbackSelection) -> Void)? = nil
}

struct AgentTapbackPicker: View {
    let selection: AgentTapbackSelection
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    var body: some View {
        ZStack {
            Rectangle().fill(.regularMaterial)
                .onTapGesture(perform: dismiss)
                .accessibilityHidden(true)
            ViewThatFits(in: .vertical) {
                controls
                ScrollView { controls }
            }
            .padding(12)
        }
        .accessibilityAction(.escape, dismiss)
        .onAppear { appeared = true }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 0) {
                ForEach(Array(AgentTapback.allCases.enumerated()), id: \.element) { index, tapback in
                    Button {
                        dismiss()
                        selection.actions.react?(tapback == selection.reactions.user ? nil : tapback, selection.text, selection.ownMessageID)
                    } label: {
                        Text(tapback.emoji)
                            .font(.system(size: 25))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background {
                                if tapback == selection.reactions.user {
                                    Circle().fill(AgentBubblePalette.outgoing)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(Text(tapback.accessibilityName))
                    .accessibilityAddTraits(tapback == selection.reactions.user ? .isSelected : [])
                    .scaleEffect(appeared || reduceMotion ? 1 : 0.45)
                    .animation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.28).delay(Double(index) * 0.025), value: appeared)
                }
            }
            .buttonStyle(.plain)
            .padding(5)
            .glassEffect(.regular, in: Capsule())
            .frame(maxWidth: 352)
            .scaleEffect(appeared || reduceMotion ? 1 : 0.82, anchor: .bottomLeading)
            .offset(y: appeared || reduceMotion ? 0 : 12)
            .opacity(appeared ? 1 : 0)
            .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.32, bounce: 0.18), value: appeared)

            selection.preview
                .allowsHitTesting(false)
                .frame(maxWidth: .infinity, alignment: selection.ownMessageID == nil ? .leading : .trailing)

            if !selection.isImage || selection.delete != nil {
                VStack(alignment: .leading, spacing: 0) {
                    if !selection.isImage {
                        menuButton("Reply", icon: "arrowshape.turn.up.left") { selection.actions.reply(selection.text) }
                        Divider()
                        menuButton("Copy", icon: "doc.on.doc") { copyToPasteboard(selection.text) }
                    }
                    if let delete = selection.delete {
                        if !selection.isImage { Divider() }
                        menuButton("Delete", icon: "trash", role: .destructive, action: delete)
                    }
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
                .frame(maxWidth: 220)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
                .scaleEffect(appeared || reduceMotion ? 1 : 0.9, anchor: .topLeading)
                .offset(y: appeared || reduceMotion ? 0 : -10)
                .opacity(appeared ? 1 : 0)
                .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.3, bounce: 0.1).delay(0.04), value: appeared)
            }
        }
        .frame(maxWidth: AgentBubbleMetrics.maxWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func menuButton(_ title: LocalizedStringKey, icon: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role) {
            dismiss()
            action()
        } label: {
            Label(title, systemImage: icon)
                .foregroundStyle(role == .destructive ? Color.red : Color.primary)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(.rect)
        }
    }
}
#endif

// MARK: - Helpers

@MainActor
private func copyToPasteboard(_ text: String) {
    #if os(macOS)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    #else
    UIPasteboard.general.string = text
    #endif
}
