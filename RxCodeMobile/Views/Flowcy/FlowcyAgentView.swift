import RxCodeCore
import RxCodeChatKit
import SwiftUI

struct FlowcyAgentView: View {
    private enum Destination: Hashable {
        case conversation(String)
        case earlier(UUID)
    }

    private enum Creation: String, Identifiable {
        case agent, group
        var id: Self { self }
    }

    @Environment(FlowcyAgentState.self) private var agent
    @Environment(\.scenePhase) private var scenePhase
    @State private var destination: Destination?
    @State private var creation: Creation?
    @State private var createdGroup: String?
    @State private var action = FlowcyCloudAction()

    private var needsAvatarRefresh: Bool {
        scenePhase == .active && agent.cloudContacts.contains { ["queued", "generating"].contains($0.avatarStatus) }
    }

    var body: some View {
        Group {
            if agent.cloudContacts.isEmpty && agent.cloudGroups.isEmpty && agent.earlierChats.isEmpty {
                emptyDirectory
            } else {
                directory
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Cloud Agents")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("New Agent", systemImage: "person.badge.plus") { startCreation(.agent) }
                    Button("New Group", systemImage: "person.2.badge.plus") { startCreation(.group) }
                        .disabled(agent.cloudContacts.isEmpty)
                } label: {
                    Label("Create", systemImage: "plus")
                }
            }
        }
        .sheet(item: $creation, onDismiss: {
            if let createdGroup {
                self.createdGroup = nil
                destination = .conversation(createdGroup)
            }
        }) { creation in
            switch creation {
            case .agent:
                FlowcyNewCloudAgentSheet()
                    .mobileSheetPresentation([.large])
            case .group:
                FlowcyNewCloudGroupSheet { createdGroup = $0.id }
                    .mobileSheetPresentation([.large])
            }
        }
        .navigationDestination(item: $destination) { destination in
            switch destination {
            case .conversation(let id):
                if let conversation = (agent.cloudGroups + agent.cloudDirectConversations).first(where: { $0.id == id }) {
                    FlowcyCloudChatView(conversation: conversation)
                        .id(id)
                }
            case .earlier(let id):
                if let conversation = agent.earlierChat(id: id) {
                    FlowcyEarlierChatView(conversation: conversation)
                        .id(id)
                }
            }
        }
        .task(id: agent.activeAccountID) {
            await agent.loadCloudDirectory()
        }
        .task(id: needsAvatarRefresh) {
            guard needsAvatarRefresh else { return }
            while !Task.isCancelled && needsAvatarRefresh {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                await agent.loadCloudDirectory()
            }
        }
        .onChange(of: agent.activeAccountID) {
            destination = nil
            creation = nil
            createdGroup = nil
            action = FlowcyCloudAction()
        }
        .flowcyCloudFeedback(action)
    }

    @ViewBuilder
    private var emptyDirectory: some View {
        if agent.cloudDirectoryLoading {
            ProgressView("Loading cloud agents…")
        } else if let error = agent.cloudDirectoryError {
            ContentUnavailableView {
                Label("Could Not Load Cloud Agents", systemImage: "cloud.slash")
            } description: {
                Text(error)
            } actions: {
                Button("Retry", action: reload)
            }
        } else {
            ContentUnavailableView {
                Label("No Cloud Agents", systemImage: "person.crop.circle.badge.plus")
            } description: {
                Text("Create an agent to start a cloud conversation.")
            } actions: {
                Button("New Agent") { startCreation(.agent) }
            }
        }
    }

    private var directory: some View {
        List {
            if let error = agent.cloudDirectoryError {
                Section {
                    Button(action: reload) {
                        Label("Retry Loading Cloud Agents", systemImage: "arrow.clockwise")
                    }
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("Contacts") {
                if agent.cloudContacts.isEmpty {
                    Text("No cloud contacts").foregroundStyle(.secondary)
                }
                ForEach(agent.cloudContacts) { contact in
                    HStack {
                        Button {
                            action.run("Opening chat…") {
                                let conversation = try await agent.openCloudContact(contact)
                                destination = .conversation(conversation.id)
                            }
                        } label: {
                            FlowcyCloudContactRow(contact: contact)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if contact.avatarStatus == "failed" {
                            Button("Retry", systemImage: "arrow.clockwise") {
                                action.run("Queuing portrait…") { try await agent.retryCloudAvatar(for: contact) }
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Retry portrait for \(contact.name)")
                        }
                    }
                }
            }
            Section("Groups") {
                if agent.cloudGroups.isEmpty {
                    Text("No group chats").foregroundStyle(.secondary)
                }
                ForEach(agent.cloudGroups) { group in
                    Button {
                        MobileHaptics.buttonTap()
                        destination = .conversation(group.id)
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(group.mobileTitle)
                                Text(group.agentMembers.map(\.name).joined(separator: ", "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        } icon: {
                            Image(systemName: "person.2")
                        }
                        .foregroundStyle(.primary)
                    }
                    .accessibilityIdentifier("flowcy-cloud-group-\(group.id)")
                }
            }
            if !agent.earlierChats.isEmpty {
                Section("Earlier chats") {
                    ForEach(agent.earlierChats) { conversation in
                        Button {
                            MobileHaptics.buttonTap()
                            destination = .earlier(conversation.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(conversation.displayTitle).foregroundStyle(.primary)
                                Text(conversation.updatedAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .accessibilityIdentifier("flowcy-earlier-chats")
            }
        }
        .listStyle(.insetGrouped)
        .refreshable { await agent.loadCloudDirectory() }
    }

    private func reload() {
        MobileHaptics.buttonTap()
        Task { await agent.loadCloudDirectory() }
    }

    private func startCreation(_ type: Creation) {
        MobileHaptics.buttonTap()
        creation = type
    }
}

struct FlowcyCloudContactRow: View {
    @Environment(FlowcyAgentState.self) private var agent
    let contact: CloudAgentContact
    @State private var avatar: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let avatar {
                    Image(uiImage: avatar)
                        .resizable()
                        .scaledToFill()
                } else {
                    Text(contact.initials)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.tint)
                }
            }
            .frame(width: 44, height: 44)
            .background(.tint.opacity(0.12), in: Circle())
            .clipShape(Circle())
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(contact.name).font(.headline)
                    Text("Cloud")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.tint.opacity(0.12), in: Capsule())
                        .foregroundStyle(.tint)
                }
                if let mailbox = contact.mailbox {
                    Text(mailbox.address)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if mailbox.status != "active" {
                        Text(mailbox.status.replacingOccurrences(of: "_", with: " ").capitalized)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Email unavailable")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task(id: avatarKey) {
            avatar = nil
            guard contact.avatarStatus == "ready" else { return }
            if let bytes = try? await agent.cloudAvatar(for: contact), !Task.isCancelled {
                avatar = UIImage(data: bytes)
            }
        }
    }

    private var avatarKey: String {
        [contact.id, contact.avatarStatus, contact.avatarUrl ?? "", contact.avatarUpdatedAt ?? ""].joined(separator: ":")
    }
}

@MainActor @Observable
final class FlowcyCloudAction {
    private(set) var status: LocalizedStringKey?
    var error: String?

    func run(_ status: LocalizedStringKey, operation: @escaping () async throws -> Void) {
        guard self.status == nil else { return }
        MobileHaptics.buttonTap()
        self.status = status
        Task {
            defer { self.status = nil }
            do {
                try await operation()
                MobileHaptics.connected()
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
                MobileHaptics.connectionError()
            }
        }
    }
}

extension View {
    func flowcyCloudFeedback(_ action: FlowcyCloudAction) -> some View {
        disabled(action.status != nil)
            .overlay {
                if let status = action.status {
                    ProgressView(status)
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .alert("Could Not Complete Action", isPresented: Binding(
                get: { action.error != nil }, set: { if !$0 { action.error = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(action.error ?? "")
            }
    }
}

extension CloudConversation {
    var agentMembers: [CloudConversationMember] {
        members.filter { $0.memberType == "agent" }
    }

    var mobileTitle: String {
        title ?? agentMembers.first?.name ?? String(localized: "Cloud Chat")
    }
}
