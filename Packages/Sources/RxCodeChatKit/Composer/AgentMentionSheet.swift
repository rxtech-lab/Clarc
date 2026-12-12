import RxCodeCore
import SwiftUI

public struct AgentMentionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var query: String
    let members: [CloudConversationMember]
    let onSelect: (CloudConversationMember) -> Void

    public init(members: [CloudConversationMember], query: String,
                onSelect: @escaping (CloudConversationMember) -> Void) {
        self.members = members
        self._query = State(initialValue: query)
        self.onSelect = onSelect
    }

    private var matches: [CloudConversationMember] {
        members.filter {
            $0.memberType == "agent" && (query.isEmpty || $0.name.localizedStandardContains(query)
                || $0.mentionHandle.localizedStandardContains(query))
        }
    }

    public var body: some View {
        NavigationStack {
            List(matches) { member in
                Button {
                    onSelect(member)
                    dismiss()
                } label: {
                    HStack {
                        Text(member.name)
                        Spacer()
                        Text("@\(member.mentionHandle)").foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(member.name)
            }
            .overlay {
                if matches.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("Mention Agent")
            .searchable(text: $query, prompt: "Name or handle")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, idealWidth: 440, minHeight: 320, idealHeight: 420, maxHeight: .infinity)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }
}
