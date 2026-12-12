import AgentManagementUI
import RxAgentManagement
import RxCodeChatKit
import AppKit
import RxCodeCore
import SwiftUI

@MainActor
extension CloudAgentContact {
    func editableAgent(api: CloudAgentClient, edit: @escaping () -> Void) -> CloudAgent {
        var ops = AgentOperations()
        ops.register(.editAgent) { edit() }
        return managedAgent(api: api, operations: ops)
    }
}

struct DesktopCloudAgentAvatar: View {
    let contact: CloudAgentContact
    let api: CloudAgentClient
    let size: CGFloat
    var pose = "idle"

    var body: some View {
        AgentManagementUI.AgentAvatarView(avatar: contact.managedAgent(api: api).avatar,
            activity: AvatarPose(rawValue: pose) ?? .idle, size: size, tint: ClaudeTheme.accent)
    }
}

struct DesktopCloudTag: View {
    var body: some View {
        Label("Cloud", systemImage: "cloud")
            .font(.system(size: ClaudeTheme.size(10), weight: .medium))
            .foregroundStyle(ClaudeTheme.accentText)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(ClaudeTheme.accent.opacity(0.12), in: .capsule)
            .fixedSize()
    }
}

struct DesktopLocalTag: View {
    var body: some View {
        Label("Local", systemImage: "desktopcomputer")
            .font(.system(size: ClaudeTheme.size(10), weight: .medium))
            .foregroundStyle(ClaudeTheme.textSecondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(ClaudeTheme.textSecondary.opacity(0.12), in: .capsule)
            .fixedSize()
    }
}

extension CloudConversation {
    var desktopDisplayName: String {
        title ?? members.first { $0.memberType == "agent" }?.name ?? String(localized: "Cloud Conversation")
    }
}

struct DesktopCloudGroupEditor: View {
    @Environment(\.dismiss) private var dismiss
    let contacts: [CloudAgentContact]
    let api: CloudAgentClient
    var group: CloudConversation? = nil
    let onSaved: (CloudConversation) -> Void
    @State private var title = ""
    @State private var agentIDs: Set<String> = []
    @State private var maxTurns = 6
    @State private var saving = false
    @State private var error: String?

    private var currentIDs: Set<String> {
        Set(group?.members.filter { $0.memberType == "agent" }.map(\.memberId) ?? [])
    }

    private var canSave: Bool {
        if group != nil { return agentIDs != currentIDs }
        return !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !agentIDs.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                if group == nil {
                    Section("Group") {
                        TextField("Name", text: $title)
                        Stepper("Maximum exchange turns: \(maxTurns)", value: $maxTurns, in: 1...20)
                    }
                }
                Section("Members") {
                    ForEach(contacts.filter { $0.status != "archived" || currentIDs.contains($0.id) }) { contact in
                        Toggle(isOn: Binding(
                            get: { agentIDs.contains(contact.id) },
                            set: { selected in
                                if selected { agentIDs.insert(contact.id) } else { agentIDs.remove(contact.id) }
                            }
                        )) {
                            HStack {
                                DesktopCloudAgentAvatar(contact: contact, api: api, size: 28)
                                Text(contact.name)
                            }
                        }
                        .disabled(!agentIDs.contains(contact.id) && agentIDs.count >= 20)
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(group == nil ? "New Group" : "Edit Group Members")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(group == nil ? "Create Group" : "Save") { save() }
                        .disabled(!canSave || saving)
                }
            }
            .disabled(saving)
        }
        .frame(minWidth: 500, idealWidth: 580, minHeight: 540, idealHeight: 630, maxHeight: .infinity)
        .onAppear { agentIDs = currentIDs }
        .interactiveDismissDisabled(saving)
        .overlay {
            if saving {
                PetActionStatusOverlay(message: group == nil ? String(localized: "Creating group…") : String(localized: "Saving group members…"))
            }
        }
        .alert("Couldn’t Save Group", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    private func save() {
        guard !saving, canSave else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                let result: CloudConversation
                if let group {
                    result = try await api.updateMembers(
                        conversationId: group.id,
                        addAgentIds: agentIDs.subtracting(currentIDs).sorted(),
                        removeAgentIds: currentIDs.subtracting(agentIDs).sorted()
                    )
                } else {
                    result = try await api.createGroup(
                        title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                        agentIds: agentIDs.sorted(), maxExchangeTurns: maxTurns
                    )
                }
                onSaved(result)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
