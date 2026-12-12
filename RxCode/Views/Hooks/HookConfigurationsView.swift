import RxCodeCore
import SwiftUI

/// Edits the selected project's hooks in a draft until Apply is pressed.
struct HookConfigurationsView: View {
    @Environment(AppState.self) private var appState

    let project: Project
    let closeSheet: () -> Void

    @State private var draft: [HookProfile] = []
    @State private var selectedId: UUID?
    @State private var loading = true

    private var selectedIndex: Int? {
        guard let id = selectedId else { return nil }
        return draft.firstIndex { $0.id == id }
    }

    var body: some View {
        Group {
            if loading {
                ProgressView()
                    .task {
                        await appState.ensureHookProfilesLoaded(for: project.id)
                        guard !Task.isCancelled else { return }
                        draft = appState.hookProfiles(for: project.id)
                        selectedId = draft.first?.id
                        loading = false
                    }
            } else if draft.isEmpty {
                ContentUnavailableView {
                    Label("No hooks yet", systemImage: "bolt.horizontal.circle")
                } actions: {
                    addMenu
                }
            } else {
                HSplitView {
                    hookList
                        .frame(minWidth: 220, idealWidth: 240, maxWidth: 280, maxHeight: .infinity)
                    detailPane
                        .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
                }
                .safeAreaPadding(.top)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(project.name)
        .navigationSubtitle("Project Hooks")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", action: closeSheet)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Apply") { applyAndDismiss() }
                    .disabled(loading)
            }
        }
    }

    // MARK: - Sections

    private var hookList: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("^[\(draft.count) hook](inflect: true)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                addMenu
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Add Hook")
                Button("Duplicate Hook", systemImage: "doc.on.doc") { duplicateSelected() }
                    .disabled(selectedId == nil)
                    .help("Duplicate Hook")
                Button("Delete Hook", systemImage: "trash") { deleteSelected() }
                    .disabled(selectedId == nil)
                    .help("Delete Hook")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            ClaudeThemeDivider()

            List(selection: $selectedId) {
                ForEach(HookTrigger.allCases, id: \.self) { trigger in
                    let hooks = draft.filter { $0.trigger == trigger }
                    if !hooks.isEmpty {
                        Section(trigger.displayName) {
                            ForEach(hooks) { hook in
                                hookRow(hook)
                                    .themedListRow(hook.id, selection: selectedId)
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 8)
        }
        .background(ClaudeTheme.sidebarBackground)
    }

    @ViewBuilder
    private var detailPane: some View {
        if let idx = selectedIndex {
            HookProfileDetailForm(hook: $draft[idx], project: project)
                .id(draft[idx].id)
        } else {
            ContentUnavailableView("Select or add a hook to edit", systemImage: "bolt.horizontal.circle")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func hookRow(_ hook: HookProfile) -> some View {
        HStack {
            Image(systemName: iconName(for: hook))
                .frame(width: 18)
            Text(hook.name.isEmpty ? "Untitled" : hook.name)
                .lineLimit(1)
            if !hook.enabled {
                Spacer()
                Text("Disabled")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// SF Symbol per hook — built-in actions get their own glyph; command hooks
    /// fall back to the per-type icon (matches `RunConfigurationsView`).
    private func iconName(for hook: HookProfile) -> String {
        switch hook.action {
        case .codeReview: return "checkmark.seal.fill"
        case .commitPush: return "arrow.up.circle.fill"
        case .sendMessage: return "paperplane.fill"
        case .clearThreadTemporaryFiles: return "trash"
        case .command:
            switch hook.type {
            case .xcode: return "hammer.fill"
            case .make: return "wrench.and.screwdriver.fill"
            case .bash: return "terminal"
            case .packageScript: return "shippingbox.fill"
            }
        }
    }

    private var addMenu: some View {
        Menu {
            Menu("Command") {
                ForEach(HookTrigger.allCases, id: \.self) { trigger in
                    Button {
                        addHook(action: .command, trigger: trigger)
                    } label: {
                        Label(trigger.displayName, systemImage: "bolt.horizontal.circle")
                    }
                }
            }
            Button {
                addHook(action: .codeReview, trigger: HookAction.codeReview.fixedTrigger ?? .beforeSessionStop)
            } label: {
                Label("Code Review", systemImage: "checkmark.seal.fill")
            }
            Button {
                addHook(action: .commitPush, trigger: HookAction.commitPush.fixedTrigger ?? .afterSessionStop)
            } label: {
                Label("Commit & Push", systemImage: "arrow.up.circle.fill")
            }
            Button {
                addHook(action: .sendMessage, trigger: HookAction.sendMessage.fixedTrigger ?? .afterSessionStop)
            } label: {
                Label("Send Message", systemImage: "paperplane.fill")
            }
            Button {
                addHook(action: .clearThreadTemporaryFiles, trigger: .afterSessionStop)
            } label: {
                Label(HookAction.clearThreadTemporaryFiles.displayName, systemImage: "trash")
            }
        } label: {
            Label("Add Hook", systemImage: "plus")
        }
    }

    // MARK: - Actions

    private func addHook(action: HookAction, trigger: HookTrigger) {
        let new = HookProfile(
            projectId: project.id,
            name: action == .command ? "New Hook" : action.displayName,
            trigger: action.fixedTrigger ?? trigger,
            action: action,
            codeReview: action == .codeReview ? CodeReviewConfig() : nil,
            sendMessage: action == .sendMessage ? SendMessageConfig() : nil
        )
        draft.append(new)
        selectedId = new.id
    }

    private func deleteSelected() {
        guard let idx = selectedIndex else { return }
        let removed = draft.remove(at: idx)
        if selectedId == removed.id {
            selectedId = draft.indices.contains(idx) ? draft[idx].id : draft.last?.id
        }
    }

    private func duplicateSelected() {
        guard let idx = selectedIndex else { return }
        var copy = draft[idx]
        copy.id = UUID()
        copy.name += " (copy)"
        copy.createdAt = Date()
        copy.updatedAt = Date()
        draft.insert(copy, at: idx + 1)
        selectedId = copy.id
    }

    private func applyAndDismiss() {
        let now = Date()
        let stamped = draft.map { hook -> HookProfile in
            var h = hook
            h.updatedAt = now
            return h
        }
        appState.setHookProfiles(stamped, for: project.id)
        closeSheet()
    }
}
