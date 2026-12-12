import RxCodeCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

extension EnvironmentValues {
    @Entry var agentMessageSelection: AgentMessageSelection? = nil
}

/// Shared by the transcript and its recycled cells. A cloud delete targets
/// every bubble of a server message, while a local delete can target one piece.
@Observable
final class AgentMessageSelection {
    let wholeMessages: Bool
    private(set) var selected: Set<AgentMessageDeletion>?
    private(set) var isDeleting = false
    var confirmation: Set<AgentMessageDeletion>?
    var error: String?

    init(wholeMessages: Bool = false) {
        self.wholeMessages = wholeMessages
    }

    private func target(_ item: AgentMessageDeletion) -> AgentMessageDeletion {
        wholeMessages ? AgentMessageDeletion(messageID: item.messageID) : item
    }

    func contains(_ item: AgentMessageDeletion) -> Bool {
        selected?.contains(target(item)) == true
    }

    func toggle(_ item: AgentMessageDeletion) {
        guard !isDeleting else { return }
        let key = target(item)
        if selected == nil {
            selected = [key]
        } else if selected?.remove(key) == nil {
            selected?.insert(key)
        }
        #if os(iOS)
        UISelectionFeedbackGenerator().selectionChanged()
        #endif
    }

    func cancel() {
        selected = nil
        confirmation = nil
    }

    func requestDeletion(_ item: AgentMessageDeletion) {
        confirmation = [target(item)]
    }

    // Keep the single-message transport compatible with older paired Macs.
    // On failure only the outstanding items remain selected for retry.
    func delete(_ items: Set<AgentMessageDeletion>, perform: (AgentMessageDeletion) async throws -> Void) async {
        guard !isDeleting else { return }
        isDeleting = true
        error = nil
        defer { isDeleting = false }
        do {
            for item in items {
                try await perform(item)
                selected?.remove(item)
            }
            cancel()
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            #endif
        } catch {
            if let remaining = selected?.count, remaining < items.count {
                self.error = String(localized: "Some messages were deleted. The remaining messages are still selected.") + "\n\n" + error.localizedDescription
            } else {
                self.error = error.localizedDescription
            }
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            #endif
        }
    }
}

extension View {
    /// Present one confirmation at the transcript host, outside reusable cells.
    public func agentMessageDeletion(
        conversationID: String? = nil,
        wholeMessages: Bool = false,
        enabled: Bool = true,
        perform: @escaping (AgentMessageDeletion) async throws -> Void
    ) -> some View {
        modifier(AgentMessageDeletionPresentation(conversationID: conversationID, wholeMessages: wholeMessages,
                                                  enabled: enabled, perform: perform))
    }
}

private struct AgentMessageDeletionPresentation: ViewModifier {
    let conversationID: String?
    let wholeMessages: Bool
    let enabled: Bool
    let perform: (AgentMessageDeletion) async throws -> Void
    @State private var selection: AgentMessageSelection

    init(conversationID: String?, wholeMessages: Bool, enabled: Bool,
         perform: @escaping (AgentMessageDeletion) async throws -> Void) {
        self.conversationID = conversationID
        self.wholeMessages = wholeMessages
        self.enabled = enabled
        self.perform = perform
        _selection = State(initialValue: AgentMessageSelection(wholeMessages: wholeMessages))
    }

    func body(content: Content) -> some View {
        let count = selection.confirmation?.count ?? 0
        let title: LocalizedStringKey = count > 1 ? "Delete \(count) Messages?" : "Delete Message?"
        content
            .environment(\.agentMessageSelection, enabled ? selection : nil)
            .onChange(of: conversationID) { selection = AgentMessageSelection(wholeMessages: wholeMessages) }
            .onChange(of: enabled) { selection = AgentMessageSelection(wholeMessages: wholeMessages) }
            .safeAreaInset(edge: .top, spacing: 0) {
                if enabled, let selected = selection.selected {
                    selectionBar(selected)
                }
            }
            .alert(title, isPresented: Binding(
                get: { selection.confirmation != nil },
                set: { if !$0 { selection.confirmation = nil } }
            ), presenting: selection.confirmation) { items in
                Button("Delete", role: .destructive) {
                    Task { [selection] in await selection.delete(items, perform: perform) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { items in
                if items.count == 1 {
                    Text("This message will be removed from the conversation.")
                } else {
                    Text("These messages will be removed from the conversation.")
                }
            }
            .overlay(alignment: .top) {
                if selection.isDeleting {
                    ProgressView(selection.selected == nil ? "Deleting Message…" : "Deleting Messages…")
                        .padding(12)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                        .padding(.top, 8)
                }
            }
            .alert("Couldn’t Delete Message", isPresented: Binding(
                get: { selection.error != nil },
                set: { if !$0 { selection.error = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(selection.error ?? "")
            }
    }

    private func selectionBar(_ items: Set<AgentMessageDeletion>) -> some View {
        HStack {
            Button("Cancel") { selection.cancel() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("agent-selection-cancel")
            Spacer()
            Text("\(items.count) Selected")
                .font(.headline.monospacedDigit())
            Spacer()
            Button("Delete", systemImage: "trash", role: .destructive) {
                selection.confirmation = items
            }
            .disabled(items.isEmpty)
            .accessibilityIdentifier("agent-selection-delete")
        }
        .disabled(selection.isDeleting)
        .padding(.horizontal, 16)
        .frame(minHeight: 44)
        .background(.regularMaterial)
    }
}

struct AgentSelectionRow<Content: View>: View {
    let selection: AgentMessageSelection
    let deletion: AgentMessageDeletion
    @ViewBuilder var content: () -> Content

    var body: some View {
        let selected = selection.contains(deletion)
        HStack(spacing: 8) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.title2)
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                .accessibilityHidden(true)
            content().allowsHitTesting(false)
        }
        .contentShape(.rect)
        .onTapGesture { selection.toggle(deletion) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { selection.toggle(deletion) }
    }
}

struct AgentMessageDeleteMenu: ViewModifier {
    @Environment(\.agentMessageSelection) private var selection
    let deletion: AgentMessageDeletion?

    @ViewBuilder func body(content: Content) -> some View {
        if let deletion, let selection, selection.selected != nil {
            AgentSelectionRow(selection: selection, deletion: deletion) { content }
        } else if let deletion, let selection, !selection.isDeleting {
            content
                .contextMenu {
                    Button("Select Messages", systemImage: "checkmark.circle") { selection.toggle(deletion) }
                    Button("Delete", systemImage: "trash", role: .destructive) { selection.requestDeletion(deletion) }
                }
                .accessibilityAction(named: Text("Select Messages")) { selection.toggle(deletion) }
                .accessibilityAction(named: Text("Delete")) { selection.requestDeletion(deletion) }
        } else {
            content
        }
    }
}
