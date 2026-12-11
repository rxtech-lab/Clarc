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
        CloudProfileSheet(title: "Email", action: action) {
            Form {
                Section("Mailbox") {
                    if let record = mailbox?.mailbox {
                        LabeledContent("Address", value: record.address)
                        LabeledContent("Status", value: record.status.replacingOccurrences(of: "_", with: " ").capitalized)
                        if let reason = record.moderationReason { Text(reason) }
                    }
                    if mailbox != nil {
                        Button(mailbox?.mailbox == nil ? "Claim Address…" : "Edit Address…") { sheet = .claim }
                    }
                }
                Section("Inbox and Sent") {
                    if !loaded { ProgressView() }
                    if loaded && emails.isEmpty { Text("No emails yet").foregroundStyle(.secondary) }
                    ForEach(emails, id: \.id) { email in
                        Button {
                            sheet = .email(email)
                        } label: {
                            LabeledContent(email.subject.isEmpty ? "No subject" : email.subject, value: email.direction.capitalized)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .formStyle(.grouped)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem {
                    Button("Compose Email", systemImage: "square.and.pencil") { sheet = .compose }
                        .disabled(mailbox?.mailbox?.status != "active")
                }
            }
        }
        .task { await load() }
        .sheet(item: $sheet) { item in
            switch item {
            case .claim:
                if let mailbox {
                    CloudMailboxClaimSheet(agent: agent, mailbox: mailbox, api: api) {
                        await onUpdated()
                        await load()
                    }
                }
            case .compose:
                CloudMailboxComposeSheet(agentID: agent.id, api: api, onSent: load)
            case .email(let email):
                CloudMailboxEmailSheet(email: email)
            }
        }
    }

    private func load() async {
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

    let agentID: String
    let domain: String
    let api: CloudAgentClient
    let onSaved: () async -> Void

    init(agent: CloudAgentContact, mailbox: CloudMailboxInfo, api: CloudAgentClient, onSaved: @escaping () async -> Void) {
        _localPart = State(initialValue: mailbox.mailbox?.localPart ?? agent.slug)
        agentID = agent.id
        domain = mailbox.domain
        self.api = api
        self.onSaved = onSaved
    }

    var body: some View {
        CloudProfileSheet(title: "Mailbox Address", action: action) {
            Form {
                TextField("Address name", text: $localPart)
                LabeledContent("Domain", value: domain)
            }
            .formStyle(.grouped)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let localPart = cloudOptional(localPart) else { return }
                        action.perform("Saving email address…") {
                            _ = try await api.claimMailbox(agentId: agentID, localPart: localPart)
                            await onSaved()
                            dismiss()
                        }
                    }
                    .disabled(cloudOptional(localPart) == nil)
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
