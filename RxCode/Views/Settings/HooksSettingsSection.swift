import RxCodeCore
import SwiftUI

struct HooksSettingsSection: View {
    @State private var showingHooks = false

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Hooks")
                    .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                Text("Run commands or built-in actions when a session starts or stops. Hooks are configured per project.")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Manage Hooks…") { showingHooks = true }
                .accessibilityIdentifier("manage-hooks")
        }
        .sheet(isPresented: $showingHooks) {
            ProjectHooksSheet()
        }
    }
}

private struct ProjectHooksSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var projectID: UUID?
    @State private var hoveredID: UUID?

    private var projects: [Project] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return appState.projects.filter {
            query.isEmpty || $0.name.localizedStandardContains(query) || $0.path.localizedStandardContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Project Hooks").font(.headline)
                        Text("Select a Project").font(.subheadline).foregroundStyle(ClaudeTheme.textSecondary)
                    }
                    Spacer()
                    if !appState.projects.isEmpty {
                        TextField("Search", text: $search)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 220)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                ClaudeThemeDivider()
                projectList.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .navigationDestination(item: $projectID) { id in
                if let project = appState.projects.first(where: { $0.id == id }) {
                    HookConfigurationsView(project: project) { dismiss() }
                        .id(id)
                } else {
                    ContentUnavailableView("Project Unavailable", systemImage: "folder.badge.questionmark")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(minWidth: 760, idealWidth: 820, maxWidth: .infinity,
               minHeight: 560, idealHeight: 620, maxHeight: .infinity)
        .foregroundStyle(ClaudeTheme.textPrimary, ClaudeTheme.textSecondary, ClaudeTheme.textTertiary)
    }

    @ViewBuilder private var projectList: some View {
        if appState.projects.isEmpty {
            ContentUnavailableView("No Projects", systemImage: "folder",
                                   description: Text("Add a project to configure hooks."))
        } else {
            let matches = projects
            if matches.isEmpty {
                ContentUnavailableView.search(text: search)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(matches) { project in
                            projectRow(project)
                        }
                    }
                    .padding(10)
                }
            }
        }
    }

    private func projectRow(_ project: Project) -> some View {
        Button { projectID = project.id } label: {
            HStack(spacing: 12) {
                Image(systemName: "folder")
                    .font(.title2)
                    .foregroundStyle(ClaudeTheme.accentText)
                VStack(alignment: .leading, spacing: 3) {
                    Text(project.name).fontWeight(.medium)
                    Text((project.path as NSString).abbreviatingWithTildeInPath)
                        .font(.caption)
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                .lineLimit(1)
                .truncationMode(.middle)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.bold())
                    .foregroundStyle(ClaudeTheme.textTertiary)
            }
            .padding(10)
            .background(hoveredID == project.id ? ClaudeTheme.sidebarItemHover : .clear,
                        in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hoveredID = $0 ? project.id : nil }
        .accessibilityIdentifier("hook-project-\(project.id)")
    }
}
