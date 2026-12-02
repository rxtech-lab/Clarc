import RxCodeCore
import RxCodeSync
import SwiftUI

/// Create or edit a task. Saving sends the whole task to the desktop, which
/// dispatches it to its agent if it lands in a chat column.
struct MobileTaskFormView: View {
    @Environment(MobileCloudState.self) private var cloud
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    @State private var task: ProjectTask
    let isNew: Bool

    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var showingPlanSetup = false
    @State private var showsParentTasks = false
    @State private var parentSearch = ""

    init(task: ProjectTask, isNew: Bool) {
        _task = State(initialValue: task)
        self.isNew = isNew
    }

    private var board: TaskBoard { state.taskBoard(for: task.projectId) }
    private var isStatusLocked: Bool { !isNew && board.isStatusLocked(task) }

    private var canSave: Bool {
        !task.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!task.agent.planMode || task.agent.hasPlanParticipants)
            && !isSaving && (!state.usesCloudTasks || task.parentTaskIds.count <= 1)
    }

    var body: some View {
        Form {

            Section {
                TextField("Title", text: $task.title)
                    .accessibilityIdentifier("task-form-title")
                MobileTaskVoiceField(text: $task.details, placeholder: "Description")
            }

            Section {
                Picker("Status", selection: $task.status) {
                    ForEach(board.effectiveColumns) { column in
                        Label(column.name, systemImage: column.systemImage).tag(column.id)
                    }
                }
                .disabled(isStatusLocked)
                Picker("Story", selection: $task.storyId) {
                    Text("None").tag(UUID?.none)
                    ForEach(board.stories) { story in
                        Text(story.title.isEmpty ? String(localized: "Untitled Story") : story.title)
                            .tag(Optional(story.id))
                    }
                }
                Button { showsParentTasks = true } label: {
                    LabeledContent("Starts after") {
                        Text(task.parentTaskIds.isEmpty ? String(localized: "None") : "\(task.parentTaskIds.count) tasks")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .accessibilityIdentifier("task-parent-search")
            } footer: {
                if isStatusLocked {
                    Text("The agent is working on this task; it moves on when the turn finishes.")
                } else if state.usesCloudTasks && task.parentTaskIds.count > 1 {
                    Text("Flowcy currently syncs one Starts after task per cloud task. Select one to save this task.")
                } else if !state.usesCloudTasks, board.column(for: task.status).triggersChat, task.agent.isAssigned {
                    Text("Saving in this column runs the assigned agent on your Mac.")
                }
            }

            Section {
                CardAssigneePicker(ids: $task.assigneeIds, profiles: $task.assigneeProfiles,
                                   members: state.cardAssigneeMembers(projectID: task.projectId))
                    .disabled(!isNew && !state.canEditCard(task))
            }

            MobileTaskClassificationSection(
                board: board,
                priority: $task.priority,
                typeId: $task.typeId,
                version: $task.version,
                milestone: $task.milestone,
                tags: $task.tags
            )

            MobileTaskScheduleSection(
                deadline: $task.deadline,
                size: $task.size,
                delays: $task.delays,
                reviewer: task.reviewer,
                actor: state.cardActor(projectID: task.projectId)
            )

            if state.usesCloudTasks {
                Section("Assigned Mac") {
                    Picker("Laptop", selection: $task.assignedDeviceId) {
                        Text("Unassigned").tag(String?.none)
                        ForEach(cloud.devices) { Text($0.name).tag(Optional($0.id)) }
                        if let id = task.assignedDeviceId, !cloud.devices.contains(where: { $0.id == id }) {
                            Text("Previously assigned Mac").tag(Optional(id))
                        }
                    }
                    .accessibilityIdentifier("task-assigned-mac")
                    if let error = cloud.deviceError { Text(error).foregroundStyle(.red) }
                }
            } else {
                agentSection
            }
        }
        .task {
            if !state.usesCloudTasks, state.autopilotAccount == nil, state.isPaired {
                _ = try? await state.loadAutopilotAccount()
            }
            if isNew, task.assigneeIds.isEmpty, let id = state.defaultCardAssigneeID(projectID: task.projectId) {
                task.assigneeIds = [id]
                task.assigneeProfiles = state.cardAssigneeMembers(projectID: task.projectId).filter { $0.id == id }
            }
        }
        .navigationTitle(isNew ? "New Task" : "Edit Task")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                if isSaving {
                    ProgressView()
                } else {
                    Button(isNew ? "Add" : "Save") { save() }
                        .disabled(!canSave)
                        .accessibilityIdentifier("task-form-save")
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
        .mobileTaskErrorAlert($errorMessage)
        .sheet(isPresented: $showingPlanSetup) {
            MobileDebateSetup(projectID: task.projectId, agent: task.agent, action: .configure {
                task.agent.configurePlan($0)
            })
            .mobileSheetPresentation([.large])
        }
        .sheet(isPresented: $showsParentTasks) {
            NavigationStack {
                List {
                    Button {
                        task.parentTaskIds = []
                    } label: {
                        Label("Clear all", systemImage: task.parentTaskIds.isEmpty ? "checkmark" : "minus")
                    }
                    ForEach(Array(board.parentTaskGroups(for: task.id, matching: parentSearch).enumerated()), id: \.offset) { entry in
                        let group = entry.element
                        Section(group.story.map { $0.title.isEmpty ? String(localized: "Untitled Story") : $0.title }
                                ?? String(localized: "No Story")) {
                            ForEach(group.tasks) { candidate in
                                Button {
                                    if state.usesCloudTasks {
                                        task.parentTaskIds = task.parentTaskIds == [candidate.id] ? [] : [candidate.id]
                                    } else if task.parentTaskIds.contains(candidate.id) {
                                        task.parentTaskIds.removeAll { $0 == candidate.id }
                                    } else {
                                        task.parentTaskIds.append(candidate.id)
                                    }
                                } label: {
                                    HStack {
                                        Text(candidate.title)
                                        Spacer()
                                        if task.parentTaskIds.contains(candidate.id) {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .searchable(text: $parentSearch, prompt: Text("Search tasks"))
                .navigationTitle("Starts after")
                .safeAreaInset(edge: .bottom) {
                    if state.usesCloudTasks {
                        Text("Flowcy currently syncs one Starts after task per cloud task.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding()
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { showsParentTasks = false }
                    }
                }
            }
            .onDisappear { parentSearch = "" }
        }
    }

    private var agentSection: some View {
        Section {
            if !task.agent.planMode {
                Menu {
                    Button {
                        task.agent.provider = nil
                        task.agent.model = nil
                        task.agent.effort = nil
                        rememberAgent()
                        MobileHaptics.buttonTap()
                    } label: {
                        if !task.agent.isAssigned {
                            Label("Unassigned", systemImage: "checkmark")
                        } else {
                            Text("Unassigned")
                        }
                    }
                    ForEach(state.taskModelSections) { section in
                        Section(section.title) {
                            ForEach(section.models, id: \.key) { model in
                                Button {
                                    if task.agent.provider != model.provider || task.agent.model != model.id {
                                        let levels = state.desktopSettings?.reasoningLevels(for: model.provider, model: model.id) ?? []
                                        task.agent.effort = levels.first { $0.id == task.agent.effort }?.id
                                    }
                                    task.agent.provider = model.provider
                                    task.agent.model = model.id
                                    rememberAgent()
                                    MobileHaptics.buttonTap()
                                } label: {
                                    if task.agent.provider == model.provider && task.agent.model == model.id {
                                        Label(model.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(model.displayName)
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    LabeledContent("Model") {
                        Text(state.taskAgentLabel(task.agent))
                            .foregroundStyle(task.agent.isAssigned ? .primary : .secondary)
                    }
                }
                MobileTaskThinkingLevelRow(provider: task.agent.provider, model: task.agent.model,
                                           effort: task.agent.effort) { effort in
                    task.agent.effort = effort
                    rememberAgent()
                }
            }
            Toggle("Plan mode", isOn: Binding(get: { task.agent.planMode }, set: { enabled in
                MobileHaptics.buttonTap()
                if enabled { showingPlanSetup = true } else { task.agent.planMode = false }
            }))
            if task.agent.planMode {
                Button("Configure Planner and Reviewers…") {
                    MobileHaptics.buttonTap()
                    showingPlanSetup = true
                }
            }
        } header: {
            Text("Agent")
        } footer: {
            Text("Moving this task into a chat column runs the assigned agent in a new thread on your Mac.")
        }
    }

    private func rememberAgent() {
        MobileModelPreferences.remember(provider: task.agent.provider, model: task.agent.model, effort: task.agent.effort)
    }

    private func save() {
        guard canSave else { return }
        isSaving = true
        var toSave = task
        toSave.title = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { isSaving = false }
            do {
                try await state.saveTask(toSave)
                if isNew {
                    AnalyticsService.shared.log(.projectTaskCreated, parameters: ["method": "form"])
                }
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Task creation and the Run on Mac sheet use the catalog from the selected Mac.
struct MobileTaskThinkingLevelRow: View {
    @EnvironmentObject private var state: MobileAppState
    @State private var showsPicker = false
    let provider: AgentProvider?
    let model: String?
    let effort: String?
    let onSelect: (String?) -> Void

    var body: some View {
        let levels = state.desktopSettings?.reasoningLevels(for: provider, model: model) ?? []
        if !levels.isEmpty {
            let defaultTitle = state.desktopSettings?.defaultEffortTitle(for: provider, model: model)
                ?? String(localized: "Agent default")
            Button {
                MobileHaptics.buttonTap()
                showsPicker = true
            } label: {
                LabeledContent("Thinking Level", value: levels.first { $0.id == effort }?.displayName ?? defaultTitle)
            }
            .accessibilityIdentifier("task-thinking-level-picker")
            .sheet(isPresented: $showsPicker) {
                MobileThinkingLevelSheet(levels: levels, selected: effort, defaultTitle: defaultTitle, onSelect: onSelect)
            }
        }
    }
}

/// Create or edit a story.
struct MobileStoryFormView: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    @State private var story: ProjectStory
    let isNew: Bool

    @State private var isSaving = false
    @State private var errorMessage: String?

    init(story: ProjectStory, isNew: Bool) {
        _story = State(initialValue: story)
        self.isNew = isNew
    }

    private var board: TaskBoard { state.taskBoard(for: story.projectId) }

    private var canSave: Bool {
        !story.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSaving
    }

    var body: some View {
        Form {

            Section {
                TextField("Title", text: $story.title)
                    .accessibilityIdentifier("story-form-title")
                TextField("Description", text: $story.details, axis: .vertical)
                    .lineLimit(3...10)
            }

            Section {
                CardAssigneePicker(ids: $story.assigneeIds, profiles: $story.assigneeProfiles,
                                   members: state.cardAssigneeMembers(projectID: story.projectId))
                    .disabled(!isNew && !state.canEditCard(story))
            }

            MobileTaskClassificationSection(
                board: board,
                priority: $story.priority,
                typeId: $story.typeId,
                version: $story.version,
                milestone: $story.milestone,
                tags: $story.tags
            )

            MobileTaskScheduleSection(
                deadline: $story.deadline,
                size: $story.size,
                delays: $story.delays,
                actor: state.cardActor(projectID: story.projectId)
            )
        }
        .task {
            if !state.usesCloudTasks, state.autopilotAccount == nil, state.isPaired {
                _ = try? await state.loadAutopilotAccount()
            }
            if isNew, story.assigneeIds.isEmpty, let id = state.defaultCardAssigneeID(projectID: story.projectId) {
                story.assigneeIds = [id]
                story.assigneeProfiles = state.cardAssigneeMembers(projectID: story.projectId).filter { $0.id == id }
            }
        }
        .navigationTitle(isNew ? "New Story" : "Edit Story")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                if isSaving {
                    ProgressView()
                } else {
                    Button(isNew ? "Add" : "Save") { save() }
                        .disabled(!canSave)
                        .accessibilityIdentifier("story-form-save")
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
        .mobileTaskErrorAlert($errorMessage)
    }

    private func save() {
        guard canSave else { return }
        isSaving = true
        var toSave = story
        toSave.title = story.title.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { isSaving = false }
            do {
                try await state.saveStory(toSave)
                if isNew {
                    AnalyticsService.shared.log(.projectStoryCreated, parameters: ["method": "form"])
                }
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Create a task from a line of free text. The desktop's default agent writes
/// the title and fills in the classification in the background.
struct MobileQuickAddTaskView: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    let projectID: UUID
    @State var storyID: UUID?

    @State private var text = ""
    @State private var isSaving = false
    @State private var errorMessage: String?
    @FocusState private var isFocused: Bool

    private var board: TaskBoard { state.taskBoard(for: projectID) }

    private var canSave: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSaving
    }

    var body: some View {
        Form {
            Section {
                MobileTaskVoiceField(text: $text, placeholder: "What needs to be done?")
                    .focused($isFocused)
                    .accessibilityIdentifier("task-quick-add-text")
            } footer: {
                Text("Your Mac titles and classifies the task in the background.")
            }
            if !board.stories.isEmpty {
                Section {
                    Picker("Story", selection: $storyID) {
                        Text("None").tag(UUID?.none)
                        ForEach(board.stories) { story in
                            Text(story.title.isEmpty ? String(localized: "Untitled Story") : story.title)
                                .tag(Optional(story.id))
                        }
                    }
                }
            }
        }
        .navigationTitle("Quick Add Task")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { isFocused = true }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                if isSaving {
                    ProgressView()
                } else {
                    Button("Add") { save() }
                        .disabled(!canSave)
                        .accessibilityIdentifier("task-quick-add-save")
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
        .mobileTaskErrorAlert($errorMessage)
    }

    private func save() {
        guard canSave else { return }
        isSaving = true
        let text = text
        Task {
            defer { isSaving = false }
            do {
                try await state.quickAddTask(text: text, projectID: projectID, storyID: storyID)
                AnalyticsService.shared.log(.projectTaskCreated, parameters: ["method": "quick_add"])
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Classification fields

/// Priority, type, version, milestone and tags — the fields tasks and stories
/// share.
struct MobileTaskClassificationSection: View {
    let board: TaskBoard
    @Binding var priority: TaskPriority?
    @Binding var typeId: UUID?
    @Binding var version: String?
    @Binding var milestone: String?
    @Binding var tags: [String]

    @State private var newTag = ""

    var body: some View {
        Section("Details") {
            Picker("Priority", selection: $priority) {
                Text("None").tag(TaskPriority?.none)
                ForEach(TaskPriority.allCases, id: \.self) { priority in
                    Label(priority.displayNameText, systemImage: priority.systemImage)
                        .tag(Optional(priority))
                }
            }
            Picker("Type", selection: $typeId) {
                Text("None").tag(UUID?.none)
                ForEach(board.effectiveTypes) { type in
                    Text(type.name).tag(Optional(type.id))
                }
            }
            suggestedTextField("Version", text: $version, suggestions: board.allVersions)
            suggestedTextField("Milestone", text: $milestone, suggestions: board.allMilestones)
        }

        Section("Tags") {
            let options = Array(Set(board.allTags + tags)).sorted {
                $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
            }
            ForEach(options, id: \.self) { tag in
                Button {
                    if let index = tags.firstIndex(of: tag) {
                        tags.remove(at: index)
                    } else {
                        tags.append(tag)
                    }
                } label: {
                    HStack {
                        Image(systemName: "circle.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(board.labelTint(for: tag))
                        Text(tag)
                            .foregroundStyle(.primary)
                        Spacer()
                        if tags.contains(tag) {
                            Image(systemName: "checkmark")
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                }
            }
            HStack {
                TextField("New tag", text: $newTag)
                    .textInputAutocapitalization(.never)
                    .onSubmit(addTag)
                Button("Add", action: addTag)
                    .disabled(newTag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func addTag() {
        let tag = newTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty else { return }
        if !tags.contains(tag) { tags.append(tag) }
        newTag = ""
    }

    /// A free-text field backed by an optional string, with a menu of the
    /// values already used on this board.
    private func suggestedTextField(
        _ title: LocalizedStringKey,
        text: Binding<String?>,
        suggestions: [String]
    ) -> some View {
        HStack {
            TextField(title, text: Binding(
                get: { text.wrappedValue ?? "" },
                set: {
                    let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    text.wrappedValue = trimmed.isEmpty ? nil : $0
                }
            ))
            .textInputAutocapitalization(.never)
            if !suggestions.isEmpty {
                Menu {
                    ForEach(suggestions, id: \.self) { value in
                        Button(value) { text.wrappedValue = value }
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Follow-up

/// Sends a follow-up message into a task's existing chat, which moves the task
/// back into progress.
struct MobileTaskFollowUpView: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    let task: ProjectTask

    @State private var text = ""
    @State private var isSending = false
    @State private var errorMessage: String?
    @FocusState private var isFocused: Bool

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSending
    }

    var body: some View {
        Form {
            Section {
                TextField("Ask the agent to change something…", text: $text, axis: .vertical)
                    .lineLimit(3...12)
                    .focused($isFocused)
                    .accessibilityIdentifier("task-follow-up-text")
            } header: {
                Text(task.title)
            } footer: {
                Text("Continues the task's existing chat and moves it back into progress.")
            }
        }
        .navigationTitle("Follow-up")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { isFocused = true }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                if isSending {
                    ProgressView()
                } else {
                    Button("Send") { send() }
                        .disabled(!canSend)
                        .accessibilityIdentifier("task-follow-up-send")
                }
            }
        }
        .interactiveDismissDisabled(isSending)
        .mobileTaskErrorAlert($errorMessage)
    }

    private func send() {
        guard canSend else { return }
        isSending = true
        let text = text
        Task {
            defer { isSending = false }
            do {
                try await state.sendTaskFollowUp(task, text: text)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
