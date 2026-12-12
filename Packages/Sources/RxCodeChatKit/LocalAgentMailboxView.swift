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

    public init(id: UUID, name: String, api: CloudAgentClient?) {
        self.id = id
        self.name = name
        self.api = api
    }

    public var body: some View {
        Group {
            if api == nil {
                ContentUnavailableView("Sign in to Flowcy to manage email", systemImage: "person.crop.circle")
            } else if loading {
                ProgressView("Loading mailbox…")
            } else if let info {
                List {
                    Section(name) {
                        if let record = info.mailbox {
                            Text(record.address).font(.headline).textSelection(.enabled)
                            Text(record.status.replacingOccurrences(of: "_", with: " ").capitalized)
                            if let reason = record.moderationReason { Text(reason).foregroundStyle(.secondary) }
                        }
                        Button(info.mailbox == nil ? "Assign Email Address…" : "Edit Email Address…") {
                            localPart = info.mailbox?.localPart ?? ""
                            editing = true
                        }
                    }
                    if info.mailbox != nil {
                        Section("Inbox") {
                            if emails.isEmpty { Text("No emails yet").foregroundStyle(.secondary) }
                            ForEach(emails) { email in
                                NavigationLink {
                                    ScrollView {
                                        Text(email.textBody ?? "").textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading).padding()
                                    }
                                    .navigationTitle(email.subject)
                                } label: {
                                    VStack(alignment: .leading) {
                                        Text(email.subject.isEmpty ? "No subject" : email.subject)
                                        Text(email.fromAddress).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                .toolbar {
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } }
                }
            } else {
                ContentUnavailableView {
                    Label("Mailbox unavailable", systemImage: "icloud.slash")
                } actions: {
                    Button("Retry") { Task { await load() } }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
