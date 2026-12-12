import RxCodeCore
import SwiftUI

/// A local agent's address belongs to the current Flowcy account.
public struct LocalAgentMailboxView: View {
    let id: UUID
    let name: String
    let api: CloudAgentClient?
    @State private var info: CloudMailboxInfo?
    @State private var emails: [CloudAgentEmailRecord] = []
    @State private var localPart = ""
    @State private var loading = true
    @State private var editing = false
    @State private var saving = false
    @State private var error: String?
    #if os(macOS)
    @State private var copied = false
    #endif

    public init(id: UUID, name: String, api: CloudAgentClient?) {
        self.id = id
        self.name = name
        self.api = api
    }

    public var body: some View {
        Group {
            if api == nil {
                ContentUnavailableView("Sign in to Flowcy to manage email", systemImage: "person.crop.circle")
            } else if loading && info == nil {
                ProgressView("Loading mailbox…")
            } else if let info {
                #if os(macOS)
                desktopMailbox(info)
                #else
                List {
                    Section(name) {
                        if let record = info.mailbox {
                            Text(record.address).font(.headline).textSelection(.enabled)
                            Text(record.status.replacingOccurrences(of: "_", with: " ").capitalized)
                            if let reason = record.moderationReason { Text(reason).foregroundStyle(.secondary) }
                        }
                        Button(info.mailbox == nil ? "Assign Email Address…" : "Edit Email Address…", action: editAddress)
                    }
                    if info.mailbox != nil {
                        Section("Inbox") {
                            if emails.isEmpty { Text("No emails yet").foregroundStyle(.secondary) }
                            ForEach(emails, content: messageLink)
                        }
                    }
                }
                .toolbar {
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } }
                }
                #endif
            } else {
                ContentUnavailableView {
                    Label("Mailbox unavailable", systemImage: "icloud.slash")
                } actions: {
                    Button("Retry") { Task { await load() } }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(loading && info != nil)
        .overlay {
            if loading && info != nil {
                ProgressView("Loading mailbox…").padding().background(.regularMaterial, in: .rect(cornerRadius: 12))
            }
        }
        .navigationTitle("Email")
        .task { await load() }
        .alert("Mailbox", isPresented: Binding(get: { !editing && error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
        .sheet(isPresented: $editing) {
            NavigationStack {
                Form {
                    Section(name) {
                        TextField("Email name", text: $localPart)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.asciiCapable)
                            #endif
                        Text("\(localPart)@\(info?.domain ?? "")").foregroundStyle(.secondary)
                    }
                }
                .formStyle(.grouped)
                .navigationTitle("Flowcy Email Address")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { editing = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { Task { await save() } }
                            .disabled(localPart.isEmpty || localPart.contains("@") || localPart == info?.mailbox?.localPart)
                    }
                }
                .disabled(saving)
                .overlay {
                    if saving {
                        ProgressView("Saving address…").padding().background(.regularMaterial, in: .rect(cornerRadius: 12))
                    }
                }
                .alert("Couldn’t Save Address", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                    Button("OK", role: .cancel) {}
                } message: { Text(error ?? "") }
            }
            .interactiveDismissDisabled(saving)
            #if os(macOS)
            .frame(minWidth: 440, minHeight: 280, maxHeight: .infinity)
            #endif
        }
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: editing)
        .sensoryFeedback(.success, trigger: info?.mailbox?.address) { old, new in old != new && !loading }
        #endif
    }

    private func editAddress() {
        localPart = info?.mailbox?.localPart ?? ""
        editing = true
    }

    private func messageLink(_ email: CloudAgentEmailRecord) -> some View {
        let subject = email.subject.isEmpty ? String(localized: "No subject") : email.subject
        return NavigationLink {
            ScrollView {
                Text(verbatim: email.textBody ?? "").textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding()
            }
            .navigationTitle(subject)
        } label: {
            #if os(macOS)
            HStack(spacing: 12) {
                Image(systemName: "envelope").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: subject).font(.headline).lineLimit(2)
                    Text(verbatim: email.fromAddress).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if let date = try? Date(email.createdAt, strategy: .iso8601) {
                    Text(date, style: .date).font(.caption).foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 6)
            #else
            VStack(alignment: .leading) {
                Text(verbatim: subject)
                Text(verbatim: email.fromAddress).foregroundStyle(.secondary)
            }
            #endif
        }
    }

    #if os(macOS)
    @ViewBuilder
    private func desktopMailbox(_ info: CloudMailboxInfo) -> some View {
        if let record = info.mailbox {
            VStack(spacing: 0) {
                addressCard(record)
                HStack {
                    Text("Inbox").font(.title3.weight(.semibold))
                    Spacer()
                    refreshButton
                }
                .padding(.top, 20)
                .padding(.bottom, 10)
                Divider()
                if emails.isEmpty {
                    ContentUnavailableView("No emails yet", systemImage: "tray",
                                           description: Text("Incoming messages for \(name) will appear here."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(emails, rowContent: messageLink)
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                }
            }
            .padding([.horizontal, .top], 20)
        } else {
            ContentUnavailableView {
                Label("No email address", systemImage: "envelope")
            } description: {
                Text("Assign an address to receive email for \(name).")
            } actions: {
                Button("Assign Email Address…", action: editAddress)
                    .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar { refreshButton }
        }
    }

    private var refreshButton: some View {
        Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } }
            .buttonStyle(.borderless)
            .disabled(loading)
    }

    private func addressCard(_ record: CloudAgentMailboxRecord) -> some View {
        let tint = record.status == "active" ? ClaudeTheme.statusSuccess : ClaudeTheme.statusWarning
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "envelope.fill")
                    .font(.title2)
                    .foregroundStyle(ClaudeTheme.accentText)
                    .frame(width: 44, height: 44)
                    .background(ClaudeTheme.accent.opacity(0.12), in: .rect(cornerRadius: 12))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(verbatim: name).font(.title3.weight(.semibold)).lineLimit(1)
                            .help(name)
                        Text(record.status.replacingOccurrences(of: "_", with: " ").capitalized)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(tint)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(tint.opacity(0.12), in: Capsule())
                    }
                    HStack(spacing: 6) {
                        Text(verbatim: record.address).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Copy Email Address", systemImage: copied ? "checkmark" : "doc.on.doc") {
                            copyToClipboard(record.address, feedback: $copied)
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .foregroundStyle(copied ? ClaudeTheme.statusSuccess : Color.secondary)
                        .help(copied ? "Copied" : "Copy Email Address")
                    }
                }
                Spacer(minLength: 0)
                Button("Edit…", systemImage: "pencil", action: editAddress)
                    .fixedSize()
                    .accessibilityLabel("Edit Email Address")
            }
            if let reason = record.moderationReason, !reason.isEmpty {
                Text(verbatim: reason).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .padding(16)
        .background(.primary.opacity(0.045), in: .rect(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.secondary.opacity(0.25), lineWidth: 0.5) }
    }
    #endif

    private func load() async {
        guard let api else { return }
        loading = true
        defer { loading = false }
        do {
            let result = try await api.localMailbox(agentID: id)
            info = result
            if let record = result.mailbox {
                emails = try await api.emails(agentId: record.agentId).filter { $0.direction == "inbound" }
            } else { emails = [] }
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }

    private func save() async {
        guard let api, !saving else { return }
        saving = true
        defer { saving = false }
        do {
            let record = try await api.claimLocalMailbox(agentID: id, localPart: localPart)
            info = CloudMailboxInfo(domain: record.domain, mailbox: record)
            editing = false
        } catch { self.error = error.localizedDescription }
    }
}

/// The address is managed separately from the editable profile.
public struct AgentProfileEmail: View {
    let address: String?

    public init(address: String?) {
        self.address = address
    }

    public var body: some View {
        if let address, !address.isEmpty {
            LabeledContent("Email") {
                Text(verbatim: address).textSelection(.enabled)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Email")
            .accessibilityValue(address)
            .accessibilityIdentifier("agent-editor-email")
        }
    }
}
