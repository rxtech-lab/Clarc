import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct CloudAgentMailboxView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var action = CloudProfileAction()
    @State private var mailbox: CloudMailboxInfo?
    @State private var emails: [CloudAgentEmailRecord] = []
    @State private var sheet: Editor?
    @State private var loaded = false

    let agent: CloudAgentContact
    let api: CloudAgentClient
    let onUpdated: () async -> Void

    private enum Editor: Identifiable {
        case claim
        case compose
        case email(CloudAgentEmailRecord)

        var id: String {
            switch self {
            case .claim: "claim"
            case .compose: "compose"
            case .email(let email): email.id
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let mailbox, mailbox.mailbox == nil, emails.isEmpty {
                CloudMailboxClaimSheet(agent: agent, mailbox: mailbox, api: api, onSaved: addressSaved)
            } else {
                CloudProfileSheet(title: "Email", action: action) {
                    Group {
                        if let mailbox {
                            mailboxContent(mailbox)
                        } else if loaded {
                            ContentUnavailableView {
                                Label("Mailbox unavailable", systemImage: "icloud.slash")
                            } actions: {
                                Button("Retry") { Task { await load() } }
                            }
                        } else {
                            ProgressView("Loading mailbox…")
                        }
                    }
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                    }
                }
            }
        }
        .task { await load() }
        .sheet(item: $sheet) { item in
            switch item {
            case .claim:
                if let mailbox {
                    CloudMailboxClaimSheet(agent: agent, mailbox: mailbox, api: api, onSaved: addressSaved)
                }
            case .compose:
                CloudMailboxComposeSheet(agentID: agent.id, api: api, onSent: load)
            case .email(let email):
                CloudMailboxEmailSheet(email: email)
            }
        }
    }

    private func mailboxContent(_ info: CloudMailboxInfo) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            CloudAgentSettingsHeader(agent: agent, api: api, subtitle: "Manage this agent’s address and messages.")
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Image(systemName: "envelope").font(.title2).foregroundStyle(ClaudeTheme.accentText)
                    VStack(alignment: .leading, spacing: 5) {
                        if let record = info.mailbox {
                            Text(record.address).font(.headline).textSelection(.enabled)
                            Text(record.status.replacingOccurrences(of: "_", with: " ").capitalized)
                                .font(.callout.weight(.medium))
                                .foregroundStyle(record.status == "active" ? ClaudeTheme.statusSuccess : ClaudeTheme.statusWarning)
                        } else {
                            Text("No email address").font(.headline)
                        }
                    }
                    Spacer()
                    Button(info.mailbox == nil ? "Claim Address…" : "Edit Address…") { sheet = .claim }
                }
                if let reason = info.mailbox?.moderationReason {
                    Text(reason).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .cloudSettingsCard()
            HStack {
                Text("Inbox and Sent").font(.title3.weight(.semibold))
                Spacer()
                Button("Compose Email", systemImage: "square.and.pencil") { sheet = .compose }
                    .buttonStyle(ClaudeAccentButtonStyle())
                    .disabled(info.mailbox?.status != "active")
                    .opacity(info.mailbox?.status == "active" ? 1 : 0.45)
            }
            if emails.isEmpty {
                ContentUnavailableView("No emails yet", systemImage: "tray",
                                       description: Text("Incoming and sent messages will appear here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(emails) { email in messageRow(email) }
                    }
                }
            }
        }
        .padding(22)
    }

    private func messageRow(_ email: CloudAgentEmailRecord) -> some View {
        let sent = email.direction == "outbound"
        return Button {
            sheet = .email(email)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: sent ? "paperplane" : "tray")
                    .font(.title3).foregroundStyle(.secondary).frame(width: 28)
                VStack(alignment: .leading, spacing: 5) {
                    Text(email.subject.isEmpty ? "No subject" : email.subject)
                        .font(.headline).lineLimit(2)
                    Text(sent ? "To \(email.toAddresses.joined(separator: ", "))" : "From \(email.fromAddress)")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Text(email.status.capitalized)
                    .font(.callout)
                    .foregroundStyle(email.errorMessage == nil ? Color.secondary : ClaudeTheme.statusError)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
            .cloudSettingsCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func addressSaved() async {
        await onUpdated()
        mailbox = nil
        sheet = nil
        await load()
    }

    private func load() async {
        loaded = false
        do {
            async let mailbox = api.mailbox(agentId: agent.id)
            async let emails = api.emails(agentId: agent.id)
            (self.mailbox, self.emails) = try await (mailbox, emails)
        } catch {
            if !Task.isCancelled { action.error = error.localizedDescription }
        }
        loaded = true
    }
}

private struct CloudMailboxClaimSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var action = CloudProfileAction()
    @State private var localPart: String

    let agent: CloudAgentContact
    let mailbox: CloudMailboxInfo
    let api: CloudAgentClient
    let onSaved: () async -> Void

    init(agent: CloudAgentContact, mailbox: CloudMailboxInfo, api: CloudAgentClient, onSaved: @escaping () async -> Void) {
        _localPart = State(initialValue: mailbox.mailbox?.localPart ?? agent.slug)
        self.agent = agent
        self.mailbox = mailbox
        self.api = api
        self.onSaved = onSaved
    }

    private var isNew: Bool { mailbox.mailbox == nil }

    var body: some View {
        CloudProfileSheet(title: isNew ? "Email Address" : "Edit Email Address", action: action) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    CloudAgentSettingsHeader(agent: agent, api: api,
                                             subtitle: "Choose how people and services can reach this agent.")
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Address name").font(.headline)
                        HStack(spacing: 8) {
                            TextField("Address name", text: $localPart)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.large)
                            Text("@\(mailbox.domain)")
                                .font(.body.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        Text("Enter only the part before the @ sign. The domain is fixed.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .cloudSettingsCard()
                    HStack(spacing: 14) {
                        Image(systemName: "envelope")
                            .font(.title2)
                            .foregroundStyle(ClaudeTheme.accentText)
                            .frame(width: 42, height: 42)
                            .background(ClaudeTheme.accentSubtle, in: RoundedRectangle(cornerRadius: 12))
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Address preview").font(.callout).foregroundStyle(.secondary)
                            if localPart.contains("@") {
                                Text("Remove the @ sign and domain.").foregroundStyle(ClaudeTheme.statusWarning)
                            } else if let name = cloudOptional(localPart) {
                                Text("\(name)@\(mailbox.domain)").font(.headline).textSelection(.enabled)
                            } else {
                                Text("Enter an address name").foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                    }
                    .cloudSettingsCard(highlighted: true)
                }
                .padding(22)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? "Claim Address" : "Save") {
                        guard let localPart = cloudOptional(localPart) else { return }
                        action.perform("Saving email address…") {
                            _ = try await api.claimMailbox(agentId: agent.id, localPart: localPart)
                            await onSaved()
                        }
                    }
                    .disabled(cloudOptional(localPart) == nil || localPart.contains("@"))
                }
            }
        }
    }
}

private struct CloudMailboxComposeSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var action = CloudProfileAction()
    @State private var recipient = ""
    @State private var subject = ""
    @State private var message = ""
    @State private var confirmsSend = false

    let agentID: String
    let api: CloudAgentClient
    let onSent: () async -> Void

    var body: some View {
        CloudProfileSheet(title: "Compose Email", action: action) {
            Form {
                TextField("To", text: $recipient)
                TextField("Subject", text: $subject)
                TextField("Message", text: $message, axis: .vertical)
                    .lineLimit(5...14)
            }
            .formStyle(.grouped)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") { confirmsSend = true }
                        .disabled(cloudOptional(recipient) == nil || cloudOptional(subject) == nil || cloudOptional(message) == nil)
                }
            }
        }
        .confirmationDialog("Send email to \(recipient)?", isPresented: $confirmsSend) {
            Button("Send Email") {
                action.perform("Sending email…") {
                    _ = try await api.sendEmail(
                        agentId: agentID, to: recipient.trimmingCharacters(in: .whitespacesAndNewlines),
                        subject: subject, text: message
                    )
                    await onSent()
                    dismiss()
                }
            }
        }
    }
}

private struct CloudMailboxEmailSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var action = CloudProfileAction()

    let email: CloudAgentEmailRecord

    var body: some View {
        CloudProfileSheet(title: email.subject.isEmpty ? "No subject" : email.subject, action: action) {
            Form {
                LabeledContent("From", value: email.fromAddress)
                LabeledContent("To", value: email.toAddresses.joined(separator: ", "))
                LabeledContent("Status", value: email.status.capitalized)
                if let error = email.errorMessage { Text(error).foregroundStyle(.secondary) }
                if let body = email.textBody {
                    MarkdownContentView(text: body, style: .rxCodeCompact)
                }
            }
            .formStyle(.grouped)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
