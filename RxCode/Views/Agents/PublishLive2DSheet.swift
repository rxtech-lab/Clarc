import AgentManagementUI
import RxAgentManagement
import RxAuthSwift
import RxCodeChatKit
import RxCodeCore
import SwiftUI

extension Notification.Name {
    static let live2DAvatarPublished = Notification.Name("RxCode.live2DAvatarPublished")
}

struct LocalAvatarPublishDestination: View {
    @Environment(AppState.self) private var state
    let look: PetLook

    var body: some View {
        let account = state.isSignedIn ? state.rxUser?.id : nil
        PublishLive2DSheet(look: look, api: account.map(state.makeCloudAPI(accountID:)))
            .id(account)
    }
}

/// A local draft is independent of the cloud destination and remains usable if a transfer fails.
struct PublishLive2DSheet: View {
    let look: PetLook
    let api: CloudAgentClient?
    @Environment(\.dismiss) private var dismiss
    @State private var contacts: [CloudAgentContact]?
    @State private var selectedID: String?
    @State private var confirming = false
    @State private var uploading: Int?
    @State private var operation: Task<Void, Never>?
    @State private var error: String?
    @State private var published: String?
    @State private var reload = 0
    @State private var preview: Live2DPreview?

    private var selected: CloudAgentContact? { contacts?.first { $0.id == selectedID } }
    private var busy: Bool { uploading != nil }

    var body: some View {
        NavigationStack {
            Group {
                if let api {
                    if let contacts {
                        if contacts.isEmpty {
                            ContentUnavailableView("No Cloud Agents", systemImage: "person.crop.circle.badge.plus",
                                                   description: Text("Create a Flowcy agent before publishing a look."))
                        } else {
                            destination(contacts, api: api)
                        }
                    } else {
                        ProgressView("Loading cloud agents…")
                    }
                } else {
                    ContentUnavailableView("Sign In to Flowcy", systemImage: "icloud",
                                           description: Text("Sign in to your Flowcy account in RxCode to publish this model."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .disabled(busy)
            .navigationTitle("Publish to Flowcy")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Publish…") { confirming = true }
                        .disabled(selected == nil || preview == nil || busy || published != nil)
                        .accessibilityIdentifier("avatar-confirm-publish")
                }
            }
            .overlay { uploadProgress }
        }
        .frame(minWidth: 540, idealWidth: 620, maxWidth: .infinity, minHeight: 500, idealHeight: 620, maxHeight: .infinity)
        .interactiveDismissDisabled(busy)
        .task(id: reload) { await load() }
        .onDisappear { operation?.cancel() }
        .confirmationDialog("Replace the cloud agent’s avatar?", isPresented: $confirming, presenting: selected) { agent in
            Button("Publish to \(agent.name)") { publish(to: agent) }
            Button("Cancel", role: .cancel) {}
        } message: { agent in
            Text("The finished Live2D model will become the avatar for @\(agent.slug) on all devices. The local look will stay on this Mac.")
        }
        .alert("Unable to Publish", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            if contacts == nil {
                Button("Retry") { reload += 1 }
                Button("Close", role: .cancel) { dismiss() }
            } else {
                Button("OK") {}
            }
        } message: { Text(error ?? "") }
        .alert("Published to Flowcy", isPresented: Binding(get: { published != nil }, set: { if !$0 { published = nil } })) {
            Button("Done") { dismiss() }
        } message: { Text("\(published ?? "") is now using this Live2D avatar.") }
    }

    private func destination(_ contacts: [CloudAgentContact], api: CloudAgentClient) -> some View {
        VStack(spacing: 20) {
            HStack(spacing: 18) {
                VStack(spacing: 10) {
                    Group {
                        if let agent = selected {
                            DesktopCloudAgentAvatar(contact: agent, api: api, size: 90)
                        } else {
                            Image(systemName: "person.crop.circle.dashed")
                                .font(.system(size: 58)).foregroundStyle(.tertiary)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Text("Current avatar").font(.callout).foregroundStyle(.secondary)
                }
                Image(systemName: "arrow.right").font(.title2).foregroundStyle(.secondary)
                VStack(spacing: 10) {
                    Group {
                        if let preview {
                            Live2DPreviewView(rig: preview, playing: true, frame: 0)
                        } else { ProgressView() }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Text("New Live2D avatar").font(.callout.weight(.medium))
                }
            }
            .frame(height: 152)
            .padding(16)
            .background(LinearGradient(colors: [.mint.opacity(0.12), .indigo.opacity(0.12)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing), in: .rect(cornerRadius: 16))
            VStack(alignment: .leading, spacing: 8) {
                Text("Choose a cloud agent").font(.headline)
                List(contacts, selection: $selectedID) { agent in
                    HStack(spacing: 12) {
                        DesktopCloudAgentAvatar(contact: agent, api: api, size: 34)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(agent.name).fontWeight(.medium).lineLimit(1)
                            Text("@\(agent.slug)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if selectedID == agent.id { Image(systemName: "checkmark.circle.fill") }
                    }
                    .padding(.vertical, 4)
                }
                .listStyle(.inset)
                .clipShape(.rect(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).stroke(.separator) }
                Text("Publishes the model, 11 textures and 8 motions. Reference images and your design conversation stay out of the upload.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(24)
    }

    @ViewBuilder private var uploadProgress: some View {
        if let count = uploading {
            let total = Live2DAvatar.files.count
            VStack(spacing: 12) {
                if count == total {
                    ProgressView("Verifying and publishing the model…")
                } else {
                    ProgressView("Uploading \(count) of \(total) files…", value: Double(count), total: Double(total))
                        .frame(width: 240)
                    Button("Cancel Upload") { operation?.cancel() }
                }
            }
            .padding(24)
            .background(.regularMaterial, in: .rect(cornerRadius: 14))
            .shadow(radius: 8)
            .accessibilityAddTraits(.updatesFrequently)
        }
    }

    private func load() async {
        guard let api, let folder = look.live2DFolder else { return }
        do {
            let rig = try await Task.detached { try PetLookStore.previewModel(at: folder, pose: "idle") }.value
            let agents = try await api.contacts().contacts.filter { agent in
                agent.status != "archived" && agent.allows(.editAgent)
                    && (agent.userId == nil || api.accountID == nil || agent.userId == api.accountID)
            }
            try Task.checkCancellation()
            preview = rig
            contacts = agents
            if agents.count == 1 { selectedID = agents.first?.id }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func publish(to agent: CloudAgentContact) {
        guard !busy, let api, let folder = look.live2DFolder else { return }
        uploading = 0
        operation = Task {
            defer { uploading = nil; operation = nil }
            do {
                let files = try await Task.detached { try PetLookStore.readModel(at: folder) }.value
                try Task.checkCancellation()
                let updated = try await api.publishLive2D(agentId: agent.id, files: files) { uploading = $0 }
                NotificationCenter.default.post(name: .live2DAvatarPublished, object: api.accountID)
                published = updated.name
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}
