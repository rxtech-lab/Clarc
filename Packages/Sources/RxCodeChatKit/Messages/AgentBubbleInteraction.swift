import AgentMarkdownUI
import RxCodeCore
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct AgentTextBubble: View {
    @Environment(\.agentMessageSelection) private var selection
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
        .modifier(AgentSwipeToReply(isEnabled: actions != nil && selection?.selected == nil) { actions?.reply(text) })
        .frame(maxWidth: AgentBubbleMetrics.maxWidth, alignment: isOutgoing ? .trailing : .leading)
        #if os(iOS)
        .accessibilityIdentifier(isOutgoing ? "agent-bubble-outgoing" : "agent-bubble-incoming")
        #endif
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
    @Environment(\.agentMessageSelection) private var selection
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
        guard let deletion, let selection, !selection.isDeleting else { return nil }
        return { selection.requestDeletion(deletion) }
    }

    private var select: (() -> Void)? {
        guard let deletion, let selection, !selection.isDeleting else { return nil }
        return { selection.toggle(deletion) }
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

        if let deletion, let selection, selection.selected != nil {
            AgentSelectionRow(selection: selection, deletion: deletion) { decoratedBubble }
                .accessibilityIdentifier(isImage ? "agent-bubble-image" : ownMessageID == nil ? "agent-bubble-incoming" : "agent-bubble-outgoing")
        } else {
            normalBubble(decoratedBubble)
        }
    }

    @ViewBuilder private func normalBubble(_ decoratedBubble: some View) -> some View {
        let accessibleBubble = interactiveBubble(decoratedBubble)
            .accessibilityElement(children: .combine)
            .accessibilityValue(Text(reactions.accessibilityDescription))
            .accessibilityActions { accessibilityButtons }

        #if os(macOS)
        if isImage {
            accessibleBubble
        } else {
            let bubble = accessibleBubble
                .accessibilityIdentifier(ownMessageID == nil ? "agent-bubble-incoming" : "agent-bubble-outgoing")
            if let react = actions?.react {
                bubble.modifier(DesktopTapback(
                    isOutgoing: ownMessageID != nil,
                    selected: reactions.user,
                    react: { react($0, text, ownMessageID) },
                    makeMenu: { NSHostingMenu(rootView: menu) }
                ))
            } else {
                bubble
            }
        }
        #else
        accessibleBubble
        #endif
    }

    @ViewBuilder private func interactiveBubble(_ decoratedBubble: some View) -> some View {
        #if os(iOS)
        if let actions, actions.react != nil, let presentPicker {
            decoratedBubble
                .contentShape(Rectangle())
                .highPriorityGesture(LongPressGesture(minimumDuration: 0.35).onEnded { _ in
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    presentPicker(AgentTapbackSelection(text: text, preview: AnyView(decoratedBubble), isImage: isImage, ownMessageID: ownMessageID, reactions: reactions, actions: actions, select: select, delete: delete))
                })
        } else {
            decoratedBubble.contextMenu { menu }
        }
        #else
        decoratedBubble.contextMenu { menu }
        #endif
    }

    @ViewBuilder private var accessibilityButtons: some View {
        if let select { Button("Select Messages", action: select) }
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
        if let select { Button("Select Messages", systemImage: "checkmark.circle", action: select) }
        if let delete { Button("Delete", systemImage: "trash", role: .destructive, action: delete) }
    }
}

#if os(macOS)
private struct DesktopTapback: ViewModifier {
    let isOutgoing: Bool
    let selected: AgentTapback?
    let react: (AgentTapback?) -> Void
    let makeMenu: () -> NSMenu
    @State private var hovering = false
    @State private var showingPicker = false
    @State private var hoveredReaction: AgentTapback?
    @State private var escapeMonitor: Any?

    func body(content: Content) -> some View {
        let edge: Edge.Set = isOutgoing ? .leading : .trailing
        let width: CGFloat = 38
        content
            .contentShape(.rect)
            .background {
                BubbleClicks(makeMenu: makeMenu) { showingPicker = true }
            }
            // Use the row's opposite inset for a continuous hover target without reflowing the text.
            .padding(edge, width)
            .overlay(alignment: isOutgoing ? .leading : .trailing) {
                Button {
                    showingPicker.toggle()
                } label: {
                    Image(systemName: "face.smiling")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(showingPicker ? AgentBubblePalette.outgoing : ClaudeTheme.textSecondary)
                        .frame(width: 30, height: 30)
                        .background(ClaudeTheme.surfaceSecondary, in: Circle())
                        .frame(width: width, height: width)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help("Tapback")
                .accessibilityLabel("Tapback")
                .accessibilityIdentifier("agent-tapback-button")
                .opacity(hovering || showingPicker ? 1 : 0)
                .popover(isPresented: $showingPicker, arrowEdge: .bottom) {
                    picker
                }
            }
            .contentShape(.rect)
            .onHover { hovering = $0 }
            .padding(edge, -width)
    }

    private var picker: some View {
        HStack(spacing: 2) {
            ForEach(AgentTapback.allCases) { tapback in
                let isSelected = selected == tapback
                Button {
                    showingPicker = false
                    react(isSelected ? nil : tapback)
                } label: {
                    Text(tapback.emoji)
                        .font(.system(size: 22))
                        .frame(width: 38, height: 38)
                        .background {
                            if isSelected {
                                Circle().fill(AgentBubblePalette.outgoing)
                            } else if hoveredReaction == tapback {
                                Circle().fill(.primary.opacity(0.09))
                            }
                        }
                        .contentShape(.rect)
                }
                .help(Text(tapback.accessibilityName))
                .accessibilityLabel(Text(tapback.accessibilityName))
                .accessibilityIdentifier("agent-tapback-\(tapback.rawValue)")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .onHover { inside in
                    if inside { hoveredReaction = tapback }
                    else if hoveredReaction == tapback { hoveredReaction = nil }
                }
            }
        }
        .buttonStyle(.plain)
        .padding(6)
        .onAppear {
            // The composer can keep keyboard focus while the popover is open.
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.keyCode == 53 else { return event }
                showingPicker = false
                return nil
            }
        }
        .onDisappear {
            if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
            escapeMonitor = nil
            hoveredReaction = nil
        }
    }
}

/// Selectable Markdown handles mouse events before a parent SwiftUI gesture.
/// Use the visible bubble bounds even when a fast click arrives before hover.
private struct BubbleClicks: NSViewRepresentable {
    let makeMenu: () -> NSMenu
    let open: () -> Void

    func makeNSView(context: Context) -> Observer { Observer() }

    func updateNSView(_ view: Observer, context: Context) {
        view.clicks = self
    }

    static func dismantleNSView(_ view: Observer, coordinator: ()) {
        if let monitor = view.monitor { NSEvent.removeMonitor(monitor) }
    }

    final class Observer: NSView {
        var clicks: BubbleClicks?
        var monitor: Any?

        override init(frame: NSRect) {
            super.init(frame: frame)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                let contextual = event.type == .rightMouseDown || event.modifierFlags.contains(.control)
                guard contextual || event.clickCount == 2,
                      let self, let clicks, let window, event.window === window, !isHiddenOrHasHiddenAncestor,
                      visibleRect.contains(convert(event.locationInWindow, from: nil)) else { return event }
                if contextual {
                    NSMenu.popUpContextMenu(clicks.makeMenu(), with: event, for: self)
                } else {
                    clicks.open()
                }
                return nil
            }
        }

        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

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
    let select: (() -> Void)?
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
                    if let select = selection.select {
                        if !selection.isImage { Divider() }
                        menuButton("Select Messages", icon: "checkmark.circle", action: select)
                    }
                    if let delete = selection.delete {
                        Divider()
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
