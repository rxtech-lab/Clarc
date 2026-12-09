import AppKit
import RxCodeCore
import SwiftUI

extension View {
    func themedListRow<Tag: Hashable>(_ tag: Tag, selection: Tag?) -> some View {
        themedListRow(tag, selected: selection == tag)
    }

    func themedListRow<Tag: Hashable>(_ tag: Tag, selection: Set<Tag>) -> some View {
        themedListRow(tag, selected: selection.contains(tag))
    }

    /// Keeps the List's native selection and keyboard handling while drawing the theme's selection color.
    func themedListRow<Tag: Hashable>(_ tag: Tag, selected: Bool, usesAccent: Bool = true) -> some View {
        modifier(ThemedListRow(selected: selected, usesAccent: usesAccent)).tag(tag)
    }
}

private struct ThemedListRow: ViewModifier {
    let selected: Bool
    let usesAccent: Bool
    @Environment(\.isFocused) private var isFocused
    @Environment(\.appearsActive) private var appearsActive

    func body(content: Content) -> some View {
        let emphasized = usesAccent && selected && isFocused && appearsActive
        let accent = ClaudeTheme.accent
        let shape = RoundedRectangle(cornerRadius: 6)
        // Concrete inks whose value changes with emphasis. Text caches environment-resolved theme colors,
        // so a row that was once emphasized would otherwise keep its on-accent ink after deselection.
        let palette = ThemeStore.shared.colors
        let ink = ClaudeTheme.foreground(on: accent)
        let selectionFill = usesAccent
            ? (emphasized ? accent : ClaudeTheme.sidebarItemSelected)
            : palette.textPrimary.opacity(0.13)
        return content
            .foregroundStyle(
                emphasized ? ink : palette.textPrimary,
                emphasized ? ink.opacity(0.8) : palette.textSecondary,
                emphasized ? ink.opacity(0.6) : palette.textTertiary
            )
            .environment(\.themeSelectionBackground, emphasized ? accent : nil)
            .environment(\.backgroundProminence, .standard)
            .background {
                if selected { NativeRowHighlight().allowsHitTesting(false).accessibilityHidden(true) }
            }
            .listItemTint(.fixed(usesAccent ? (emphasized ? ink : accent) : palette.textPrimary))
            .listRowBackground(
                selected ? shape.fill(selectionFill)
                    .background(ClaudeTheme.sidebarBackground, in: shape) : nil
            )
    }
}

/// AppKit draws its opaque selection over a SwiftUI list row background.
/// Suppress that drawing only for the lifetime of this row's themed highlight.
private struct NativeRowHighlight: NSViewRepresentable {
    final class Anchor: NSView {
        private weak var row: NSTableRowView?
        private var originalStyle: NSTableView.SelectionHighlightStyle = .regular

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateRow()
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            updateRow()
        }

        func updateRow() {
            var ancestor = superview
            while ancestor != nil && !(ancestor is NSTableRowView) { ancestor = ancestor?.superview }
            let current = ancestor as? NSTableRowView
            if current !== row {
                restore()
                row = current
                originalStyle = current?.selectionHighlightStyle ?? .regular
            }
            if let row, row.selectionHighlightStyle != .none { row.selectionHighlightStyle = .none }
        }

        func restore() {
            if let row, row.selectionHighlightStyle == .none { row.selectionHighlightStyle = originalStyle }
            row = nil
        }
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) { view.updateRow() }
    static func dismantleNSView(_ view: Anchor, coordinator: ()) { view.restore() }
}
