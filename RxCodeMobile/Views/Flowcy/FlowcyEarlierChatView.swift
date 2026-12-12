import RxCodeCore
import RxCodeChatKit
import SwiftUI

struct FlowcyEarlierChatView: View {
    @Environment(FlowcyAgentState.self) private var agent
    let conversation: FlowcyConversation
    let onCloudChatChange: (CloudConversation?) -> Void
    @State private var choosesContact = false
    @State private var selectedConversation: CloudConversation?
    @State private var newConversation: CloudConversation?
    @State private var action = FlowcyCloudAction()

    var body: some View {
        FlowcyCloudTranscript(items: transcriptItems) { _ in EmptyView() }
            .navigationTitle(conversation.displayTitle)
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaBar(edge: .bottom) {
                HStack(spacing: 12) {
                    Label("Read-only", systemImage: "lock").foregroundStyle(.secondary)
                    Spacer()
                    Button("Start a Cloud Chat") {
                        MobileHaptics.buttonTap()
                        choosesContact = true
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
            }
            .sheet(isPresented: $choosesContact, onDismiss: {
                newConversation = selectedConversation
                selectedConversation = nil
            }) {
                NavigationStack {
                    Group {
                        if agent.cloudContacts.isEmpty {
                            ContentUnavailableView("No Cloud Agents", systemImage: "person.crop.circle",
                                                   description: Text("Create a cloud agent in the Agent tab."))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            List(agent.cloudContacts) { contact in
                                Button {
                                    action.run("Opening chat…") {
                                        selectedConversation = try await agent.openCloudContact(contact)
                                        choosesContact = false
                                    }
                                } label: {
                                    FlowcyCloudContactRow(contact: contact)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .navigationTitle("Choose a Cloud Agent")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel", role: .cancel) { MobileHaptics.buttonTap(); choosesContact = false }
                        }
                    }
                }
                .mobileSheetPresentation([.large])
                .interactiveDismissDisabled(action.status != nil)
                .flowcyCloudFeedback(action)
            }
            .navigationDestination(item: $newConversation) {
                FlowcyCloudChatView(conversation: $0)
            }
            .onChange(of: newConversation) { _, chat in onCloudChatChange(chat) }
    }

    private var transcriptItems: [ChatTranscriptListItem] {
        ChatTranscriptListItem.items(for: conversation.messages.filter(\.isTranscriptVisible).map { message in
            var blocks: [MessageBlock] = message.text.isEmpty ? [] : [.text(message.text, id: message.id.uuidString + "-text")]
            blocks += (message.toolCalls ?? []).map(MessageBlock.toolCall)
            return ChatMessage(id: message.id, role: message.role == "user" ? .user : .assistant, blocks: blocks)
        }, agentConversation: true)
    }
}
