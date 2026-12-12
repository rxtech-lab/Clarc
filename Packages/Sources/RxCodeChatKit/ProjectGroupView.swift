import RxCodeCore
import SwiftUI

public struct ProjectGroupView: View {
    let projects: [Project]
    let members: [GroupMember]
    let groups: [ProjectGroup]
    let submit: (GroupCommand) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var projectID: UUID
    @State private var path: [UUID] = []
    @State private var creating: Bool
    @State private var title = ""
    @State private var chosen: [String] = []
    @State private var defaultID = ""
    @State private var newID = UUID()
    @State private var busy = false
    @State private var error: String?
    @State private var feedback = 0

    public init(projectID: UUID, projects: [Project], members: [GroupMember], groups: [ProjectGroup],
                creating: Bool, opening groupID: UUID? = nil, submit: @escaping (GroupCommand) async throws -> Void) {
        self.projects = projects
        self.members = members
        self.groups = groups
        self.submit = submit
        _projectID = State(initialValue: projectID)
        _creating = State(initialValue: creating)
        _path = State(initialValue: groupID.map { [$0] } ?? [])
    }

    public var body: some View {
        NavigationStack(path: $path) {
            Group {
                if creating { form } else { directory }
            }
            .navigationTitle(creating ? "New Group" : "Project Groups")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if creating {
                        Button("Create", action: create).disabled(title.isEmpty || selected.isEmpty)
                    } else {
                        Button("New Group", systemImage: "plus") { creating = true }
                    }
                }
            }
            .navigationDestination(for: UUID.self) { id in
                if let group = groups.first(where: { $0.id == id }) {
                    GroupChat(group: group, submit: submit)
                        .toolbar { Button("Close") { dismiss() } }
                } else {
                    ContentUnavailableView("Group unavailable", systemImage: "person.2.slash")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .disabled(busy)
        .overlay { if busy { ProgressView("Creating group…").padding().background(.regularMaterial, in: .rect(cornerRadius: 14)) } }
        .alert("Couldn’t create group", isPresented: .init(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") {}
        } message: { Text(error ?? "") }
        .sensoryFeedback(.selection, trigger: chosen)
        .sensoryFeedback(.success, trigger: feedback)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(macOS)
        .frame(minWidth: 500, idealWidth: 580, minHeight: 560, idealHeight: 680)
        #endif
    }

    private var selected: [GroupMember] { members.filter { chosen.contains($0.id) } }

    private var projectPicker: some View {
        Picker("Project", selection: $projectID) {
            ForEach(projects) { Text($0.name).tag($0.id) }
        }
    }

    private var form: some View {
        Form {
            Section {
                projectPicker
                TextField("Group name", text: $title)
                    .accessibilityIdentifier("project-group-name")
                if !selected.isEmpty {
                    Picker("Default agent", selection: $defaultID) {
                        ForEach(selected) { Text($0.name).tag($0.id) }
                    }
                }
            }
            Section("Members") {
                ForEach(members) { member in
                    Button {
                        if chosen.contains(member.id) { chosen.removeAll { $0 == member.id } } else { chosen.append(member.id) }
                        if !chosen.contains(defaultID) { defaultID = chosen.first ?? "" }
                    } label: {
                        HStack {
                            Image(systemName: chosen.contains(member.id) ? "checkmark.circle.fill" : "circle")
                            Text(member.name)
                            Spacer()
                            Label(member.cloud ? "Flowcy" : "Local", systemImage: member.cloud ? "cloud" : "desktopcomputer")
                                .foregroundStyle(.secondary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    .accessibilityIdentifier("project-group-member-\(member.id)")
                }
                if members.isEmpty { Text("Add a named agent in Agents to get started.").foregroundStyle(.secondary) }
            }
            Section {
                Text("Members can hand off work using a structured reply. Plain messages go to the default agent.")
                if selected.contains(where: \.cloud) {
                    Label("Flowcy can access the group transcript, shared notes and any files sent to this group.", systemImage: "cloud")
                }
            }.font(.callout)
        }
        .formStyle(.grouped)
    }

    private var directory: some View {
        let visible = groups.filter { $0.projectID == projectID }
        return VStack {
            projectPicker.padding()
            if visible.isEmpty {
                ContentUnavailableView("No groups yet", systemImage: "person.2")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(visible) { group in
                    NavigationLink(value: group.id) {
                        Label(group.title, systemImage: group.cloud ? "cloud" : "person.2")
                    }
                }
            }
        }
    }

    private func create() {
        var command = GroupCommand(.create, groupID: newID, text: title, recipientID: defaultID, cloud: selected.contains(where: \.cloud))
        command.members = selected
        command.projectID = projectID
        busy = true
        Task {
            defer { busy = false }
            do {
                _ = try ProjectGroup(command)
                try await submit(command)
                creating = false
                path.append(newID)
                feedback += 1
                newID = UUID()
                title = ""
                chosen = []
                defaultID = ""
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct GroupChat: View {
    let group: ProjectGroup
    let submit: (GroupCommand) async throws -> Void
    @State private var draft = ""
    @State private var messageID = UUID()
    @State private var recipient: String?
    @State private var note = ""
    @State private var editing = false
    @State private var busy = false
    @State private var error: String?
    @State private var pending: GroupCommand?
    @State private var success = 0

    private var active: [GroupMember] { group.members.filter(\.active) }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if !group.notes.isEmpty { MarkdownContentView(text: group.notes) }
                        ForEach(group.assignments) { item in
                            task(item).id(item.id)
                        }
                    }.padding()
                }
                .onChange(of: group.assignments.count, initial: true) {
                    if let last = group.assignments.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
                .overlay {
                    if group.assignments.isEmpty && group.notes.isEmpty {
                        ContentUnavailableView("Assign a task", systemImage: "at", description: Text("Type @ to choose a member."))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            Divider()
            composer.padding()
        }
        .navigationTitle(group.title)
        .toolbar {
            Button("Shared notes", systemImage: "note.text") { note = group.notes; editing = true }
            Menu("Members", systemImage: "person.2") {
                ForEach(active) { member in
                    Button("Remove \(member.name)", role: .destructive) {
                        pending = GroupCommand(.remove, groupID: group.id, recipientID: member.id, cloud: group.cloud)
                    }
                }
            }
        }
        .sheet(isPresented: $editing) {
            NavigationStack {
                TextEditor(text: $note).padding().navigationTitle("Shared notes")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { editing = false } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save") { editing = false; send(.init(.note, groupID: group.id, text: note, cloud: group.cloud)) }
                        }
                    }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            #if os(macOS)
            .frame(minWidth: 420, minHeight: 400)
            #endif
        }
        .disabled(busy)
        .overlay { if busy { ProgressView().padding().background(.regularMaterial, in: .circle) } }
        .confirmationDialog("Confirm group change", isPresented: .init(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            presenting: pending) { command in
            Button(command.action == .remove ? "Remove member" : command.action == .resolve ? "End attempt" : "Retry with a new attempt",
                   role: .destructive) { send(command) }
        } message: { command in
            Text(command.action == .remove ? "The member will lose access to this group." : "Earlier work may have started. Check for side effects before retrying.")
        }
        .alert("Group update failed", isPresented: .init(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") {}
        } message: { Text(error ?? "") }
        .sensoryFeedback(.success, trigger: success)
        .sensoryFeedback(.selection, trigger: recipient)
    }

    private func task(_ item: GroupAssignment) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(item.sender) → \(item.recipient) · \(item.phase.label)").font(.caption.bold()).foregroundStyle(.secondary)
            MarkdownContentView(text: item.text)
            if let reply = item.reply {
                Text(item.recipient).font(.headline)
                MarkdownContentView(text: reply)
            }
            if let approval = item.approval, item.phase == .awaitingApproval {
                Text("Handoff to \(group.member(approval.handoff.recipientID)?.name ?? "Unavailable")").font(.headline)
                MarkdownContentView(text: approval.handoff.text)
                HStack {
                    Button("Approve") { change(.approve, item) }
                    Button("Decline", role: .destructive) { change(.deny, item) }
                }
            } else if item.phase == .reassignmentRequired {
                Menu("Reassign") {
                    ForEach(active) { member in Button(member.name) { change(.reassign, item, member.id) } }
                }
            } else if item.phase == .unconfirmedStart || item.phase == .failed {
                HStack {
                    Button("Retry") { change(.retry, item) }
                    if item.phase == .unconfirmedStart { Button("End attempt") { change(.resolve, item) } }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func change(_ action: GroupCommand.Action, _ task: GroupAssignment, _ target: String? = nil) {
        var command = GroupCommand(action, groupID: group.id, recipientID: target, cloud: group.cloud)
        command.attemptID = task.attemptID
        command.approvalID = task.approval?.id
        if [.reassign, .approve, .deny].contains(action) { send(command) } else { pending = command }
    }

    private var composer: some View {
        VStack(alignment: .leading) {
            if let range = ProjectGroup.mention(in: draft) {
                let query = String(draft[range].dropFirst())
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(active.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }) { member in
                            Button("@\(member.name)") { recipient = member.id; draft.removeSubrange(range) }
                        }
                    }
                }.fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text("To \(group.member(recipient ?? group.defaultID)?.name ?? "Unavailable")").font(.caption.bold())
                if recipient != nil { Button("Use default", systemImage: "xmark.circle") { recipient = nil }.labelStyle(.iconOnly) }
            }
            HStack {
                TextField("Assign work with @", text: $draft, axis: .vertical).lineLimit(1...6)
                Button("Send", systemImage: "arrow.up.circle.fill") {
                    var command = GroupCommand(.send, groupID: group.id, text: draft, recipientID: recipient ?? group.defaultID, cloud: group.cloud)
                    command.id = messageID
                    send(command)
                }.labelStyle(.iconOnly).disabled(draft.isEmpty || group.member(recipient ?? group.defaultID) == nil)
            }
        }
    }

    private func send(_ command: GroupCommand) {
        busy = true
        Task {
            defer { busy = false }
            do {
                try await submit(command)
                if command.action == .send { draft = ""; recipient = nil; messageID = UUID() }
                success += 1
            } catch { self.error = error.localizedDescription }
        }
    }
}
