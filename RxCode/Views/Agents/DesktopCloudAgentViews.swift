import AppKit
import RxCodeCore
import SwiftUI

private enum DesktopCloudAvatarMemoryCache {
    static let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 128
        return cache
    }()
}

struct DesktopCloudAgentAvatar: View {
    let contact: CloudAgentContact
    let api: CloudAgentClient
    let size: CGFloat
    @State private var image: NSImage?

    private var portraitRevision: String {
        "\(contact.id)-\(contact.avatarStatus)-\(contact.avatarUpdatedAt ?? "")"
    }

    private var cacheKey: NSString {
        "\(contact.userId ?? "default"):\(portraitRevision)" as NSString
    }

    var body: some View {
        let current = image ?? DesktopCloudAvatarMemoryCache.images.object(forKey: cacheKey)
        ZStack {
            Circle().fill(ClaudeTheme.accent.opacity(0.13))
            Text(contact.initials.isEmpty ? String(contact.name.prefix(2)).uppercased() : contact.initials)
                .font(.system(size: size * 0.32, weight: .semibold))
                .foregroundStyle(ClaudeTheme.accentText)
            if contact.avatarStatus == "ready", let current {
                Image(nsImage: current).resizable().scaledToFill()
            }
            if ["queued", "generating"].contains(contact.avatarStatus) {
                ProgressView()
                    .controlSize(.small)
                    .padding(5)
                    .background(.regularMaterial, in: .circle)
                    .accessibilityLabel("Generating portrait")
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
        .frame(width: size, height: size)
        .clipShape(.circle)
        .accessibilityHidden(true)
        .task(id: portraitRevision) {
            if let cached = DesktopCloudAvatarMemoryCache.images.object(forKey: cacheKey) {
                image = cached
                return
            }
            image = nil
            guard contact.avatarStatus == "ready" else { return }
            let account = contact.userId ?? "default"
            if let diskData = await CloudAgentCache.shared.avatarData(
                accountID: account, agentId: contact.id, revision: portraitRevision
            ), let loaded = NSImage(data: diskData), !Task.isCancelled {
                DesktopCloudAvatarMemoryCache.images.setObject(loaded, forKey: cacheKey)
                image = loaded
                return
            }
            guard let data = try? await api.avatar(for: contact),
                  let loaded = NSImage(data: data),
                  !Task.isCancelled else { return }
            DesktopCloudAvatarMemoryCache.images.setObject(loaded, forKey: cacheKey)
            image = loaded
            await CloudAgentCache.shared.saveAvatarData(
                data, accountID: account, agentId: contact.id, revision: portraitRevision
            )
        }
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

struct DesktopCloudAgentCard: View {
    let contact: CloudAgentContact
    let api: CloudAgentClient
    let onChat: () -> Void
    let onEdit: () -> Void
    let onRetryAvatar: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Button(action: onChat) {
                VStack(spacing: 10) {
                    DesktopCloudAgentAvatar(contact: contact, api: api, size: 92)
                        .padding(.top, 6)
                    VStack(spacing: 3) {
                        Text(contact.name)
                            .font(.system(size: ClaudeTheme.size(14), weight: .semibold))
                            .lineLimit(1)
                        Text(contact.bio ?? "")
                            .font(.system(size: ClaudeTheme.size(11)))
                            .foregroundStyle(.secondary)
                            .lineLimit(2, reservesSpace: true)
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Chat with \(contact.name)")
            .accessibilityIdentifier("cloud-agent-card-\(contact.name)")
            HStack(spacing: 8) {
                DesktopCloudTag()
                if contact.avatarStatus == "failed" {
                    Button("Retry", systemImage: "arrow.clockwise", action: onRetryAvatar)
                        .buttonStyle(.borderless)
                        .help(contact.avatarError ?? String(localized: "Retry portrait generation"))
                }
                Button(action: onEdit) {
                    Label("Edit \(contact.name)", systemImage: "gearshape")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help("Edit Agent")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity)
        .background(
            LinearGradient(
                colors: [ClaudeTheme.accent.opacity(0.10), ClaudeTheme.surfacePrimary],
                startPoint: .top, endPoint: .bottom
            ), in: .rect(cornerRadius: ClaudeTheme.cornerRadiusLarge)
        )
        .overlay {
            RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusLarge)
                .strokeBorder(ClaudeTheme.borderSubtle)
                .allowsHitTesting(false)
        }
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
